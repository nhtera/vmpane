import AppKit
import VMPaneControl
import VMPaneCore
import VMPaneHost
import VMPaneQEMU
import VMPaneSpice
import os

/// Seamless mode (spike S15, Windows VMs; `VMPANE_SEAMLESS=1`): the guest's app windows as Mac windows of their own
/// instead of the VM window. The guest display is sized to the main screen's pixels at its backing scale, so one guest
/// pixel is one Retina pixel and text reads at Mac size.
private let seamlessLog = Logger(subsystem: "app.vmpane.mac.vm", category: "seamless")

extension HelperDelegate {
    /// A Windows VM set to seamless mode (`ui.mode`), or any QEMU VM under VMPANE_SEAMLESS=1 (development).
    static func wantsSeamless(_ config: VMConfigV1) -> Bool {
        ProcessInfo.processInfo.environment["VMPANE_SEAMLESS"] == "1"
            || config.ui.fields.showMode == .seamless && config.os == .windows
    }

    /// Follows a mode changed in Settings after this helper started. Seamless mode turned on starts with the VM's
    /// next run (its display size and GPU apply from the start after). Turned off, this helper cannot show the desktop
    /// again: it quits once the VM is down, and the next start gets a helper that does.
    @MainActor func followSeamlessMode(_ controller: HelperController, display: SpiceDisplay, state: VMRunState) async {
        switch state {
        case .running where !display.isSeamless:
            if Self.wantsSeamless(await controller.currentConfig) { startSeamless(controller, display: display) }
        case .stopped where display.isSeamless:
            if !Self.wantsSeamless(await controller.currentConfig) { Task { await controller.shutdown() } }
        default:
            break
        }
    }

    @MainActor func startSeamless(_ controller: HelperController, display: SpiceDisplay) {
        guard let wanted = seamlessDisplayWanted() else { return }
        Task { _ = await controller.seamlessPrepareConfig(widthPx: Int(wanted.widthPx), heightPx: Int(wanted.heightPx)) }
        // Guest apps are apps the person switches to: the helper is a regular app (Dock, ⌘-Tab) while they show.
        NSApp.setActivationPolicy(.regular)
        let crops = display.beginSeamless()
        seamlessDock = SeamlessDock { id in Task { await controller.seamlessActivate(id) } }
        seamlessApp = SeamlessAppIdentity(
            vmIcon: { [weak self] in self?.vmDockIcon },
            close: { id in Task { await controller.seamlessClose(id) } },
            minimize: { id in Task { await controller.seamlessMinimize(id) } },
            quit: { pid in Task { await controller.seamlessQuit(pid: pid) } })
        Self.wire(crops, to: controller)
        if SeamlessAppHosts.enabled, let hosts = SeamlessAppHosts() {
            // Each Windows app is a Mac app of its own: the helper leaves the Dock and ⌘-Tab to them.
            appHosts = hosts
            hosts.crops = crops
            crops.cropsHidden = true
            NSApp.setActivationPolicy(.accessory)
            crops.shareFrames(onSurfaces: { surfaces, _ in hosts.surfaces(surfaces) }, onFrame: { hosts.frame($0) })
            crops.onCursor = { hosts.cursor($0) }
        }
        followDisplays(controller)
        seamlessNotifier = SeamlessNotifier(controller: controller) { [weak self] in
            self?.showSeamlessDesktop(display, because: .asked)
        }
        followTray(controller)
        seamlessLog.notice("seamless mode: asking for \(wanted.widthPx)x\(wanted.heightPx) at \(wanted.scale)x")
        Task {
            await controller.runSeamless(
                display: wanted,
                update: { model, _ in
                    let pcKeys = Set((await controller.currentConfig.ui.fields.pcKeysApps ?? []).map { $0.lowercased() })
                    await MainActor.run {
                        guard let guestSize = display.guestDisplaySize, let span = self.seamlessSpan else { return }
                        let geometry = SeamlessGeometry.forGuest(guestSize, span: span, mainScreen: self.seamlessMainScreen)
                        self.showSeamless(model, in: crops, geometry: geometry, pcKeys: pcKeys, controller)
                    }
                },
                needsYou: { needed in
                    await MainActor.run { self.followNeedsYou(needed, display: display) }
                })
        }
    }

    /// The guest's windows as the crops (minimized ones too: their Mac windows wait in the Dock), the Dock menu and
    /// the app in front.
    @MainActor private func showSeamless(
        _ model: SeamlessModel, in crops: SeamlessCrops, geometry: SeamlessGeometry, pcKeys: Set<String>, _ controller: HelperController
    ) {
        let shown = model.shown.compactMap { Self.seamlessWindow($0, on: geometry) }
        let minimized = model.appWindows.filter { $0.state == .minimized }.map(Self.minimizedWindow)
        crops.pcKeysApps = pcKeys
        crops.show(shown + minimized, foreground: model.foreground, geometry: geometry)
        if let appHosts {
            // Each window under its app: its AppUserModelID (one ApplicationFrameHost serves many Store apps), else
            // its program.
            let keyed = SeamlessAppHosts.keyed(shown + minimized, model: model)
            appHosts.show(keyed, foreground: model.foreground, geometry: geometry) { id in
                guard let stub = await controller.seamlessAppStub(forWindow: id) else { return nil }
                return SeamlessAppHosts.AppIdentity(name: stub.name, icon: stub.icon, bundle: stub.url)
            }
        }
        seamlessDock?.windows = SeamlessDock.windows(of: model)
        followFrontApp(model, controller)
        let size = geometry.guestSize
        seamlessLog.debug("seamless update \(model.seq ?? 0): \(shown.count) windows, guest \(Int(size.width))x\(Int(size.height))")
    }

    /// The crops' requests to the guest: activation, close, minimize, focus for the clipboard, title-bar moves and
    /// typed text (each piece in order, after the one before).
    @MainActor private static func wire(_ crops: SeamlessCrops, to controller: HelperController) {
        crops.onActivate = { id in Task { await controller.seamlessActivate(id) } }
        crops.onClose = { id in Task { await controller.seamlessClose(id) } }
        crops.onMinimize = { id in Task { await controller.seamlessMinimize(id) } }
        crops.onLower = { id in Task { await controller.seamlessLower(id) } }
        // Clipboard sharing runs while a guest window is key, as it does while the VM window is.
        crops.onFocus = { focused in Task { await controller.windowFocusChanged(focused) } }
        crops.isTitleBar = { id, point in await controller.seamlessIsTitleBar(id, x: Int(point.x), y: Int(point.y)) }
        crops.onMove = { id, rect in Task { await controller.seamlessMove(id, to: rect) } }
        let typing = AsyncStream.makeStream(of: (text: String, erase: Int, done: @MainActor () -> Void).self)
        crops.onType = { typing.continuation.yield(($0, $1, $2)) }
        Task {
            for await piece in typing.stream {
                await controller.seamlessType(piece.text, erasing: piece.erase)
                await piece.done()
            }
        }
    }

    /// The guest display seamless mode wants: every Mac display's area (`SeamlessGeometry.span`), or the main
    /// display's, at the main display's backing scale (one guest pixel per Retina pixel, text at Mac size). Maximized
    /// guest windows fill the part of the main display Mac windows may use: below the menu bar, beside the Dock.
    @MainActor private func seamlessDisplayWanted() -> HelperController.SeamlessDisplay? {
        guard let main = NSScreen.screens.first else { return nil }
        let scale = main.backingScaleFactor
        guard let span = SeamlessGeometry.span(screens: NSScreen.screens.map(\.frame), backingScale: scale) else { return nil }
        seamlessSpan = span
        seamlessMainScreen = main.frame
        let workArea = SeamlessGeometry(guestSize: span.pixels, screen: span.area, backingScale: scale)
            .guestRect(for: main.visibleFrame).integral
        return HelperController.SeamlessDisplay(
            widthPx: UInt32(span.pixels.width), heightPx: UInt32(span.pixels.height), scale: Double(scale), workArea: workArea)
    }

    /// A display plugged in, unplugged or rearranged: the guest display follows (now, and from the next start).
    @MainActor private func followDisplays(_ controller: HelperController) {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let before = self?.seamlessSpan
                guard let self, let wanted = self.seamlessDisplayWanted(), self.seamlessSpan != before else { return }
                seamlessLog.notice("seamless mode: the displays changed: asking for \(wanted.widthPx)x\(wanted.heightPx)")
                Task { await controller.seamlessWant(wanted) }
            }
        }
    }

    @MainActor private static var lastBounce = Date.distantPast

    /// Windows waits for the person (or no longer does): the desktop shows, or goes once it showed for that.
    @MainActor private func followNeedsYou(_ needed: Bool, display: SpiceDisplay) {
        if needed {
            showSeamlessDesktop(display, because: .needsYou)
        } else if seamlessDesktopReason == .needsYou {
            seamlessDesktopReason = nil
            display.showDesktop(false, title: "")
            desktopHidden()
        }
    }

    /// Shows the whole Windows display in the VM window: asked for, or because Windows waits for the person (its lock
    /// screen, a UAC prompt), which also bounces the Dock icon. Put away when the person closes it, or once Windows no
    /// longer waits (unless they asked for it).
    @MainActor func showSeamlessDesktop(_ display: SpiceDisplay, because reason: SeamlessDesktopReason) {
        let name = windowModel?.name ?? display.window.title
        if seamlessDesktopReason != .asked { seamlessDesktopReason = reason }
        // With each app a Mac app of its own the helper has no Dock tile: it gets one while the desktop shows.
        if appHosts != nil { NSApp.setActivationPolicy(.regular) }
        display.showDesktop(true, title: reason == .needsYou ? "Windows needs you — \(name)" : "\(name) — Windows desktop")
        // Once a minute at most: the guest says when it waits, and could say it again and again.
        if reason == .needsYou, Date().timeIntervalSince(Self.lastBounce) > 60 {
            Self.lastBounce = Date()
            NSApp.requestUserAttention(.criticalRequest)
        }
    }

    /// The desktop window went away: with each app a Mac app of its own, the helper leaves the Dock again.
    @MainActor func desktopHidden() {
        if appHosts != nil { NSApp.setActivationPolicy(.accessory) }
    }

    /// The Windows app in front as the helper's icon and app menu (`SeamlessAppIdentity`), once its Mac app is known.
    @MainActor private func followFrontApp(_ model: SeamlessModel, _ controller: HelperController) {
        guard let identity = seamlessApp else { return }
        guard let id = model.foreground, let window = model.windows[id], window.kind != .menu, window.kind != .tooltip else {
            if model.foreground == nil { identity.show(nil) }
            return
        }
        if let app = identity.app, app.window == id || app.pid == window.pid && app.pid != 0 { return }
        Task {
            let stub = await controller.seamlessAppStub(forWindow: id)
            let icon = stub?.icon.flatMap { NSImage(contentsOf: $0) }
            identity.show(stub.map { .init(name: $0.name, icon: icon, window: id, pid: window.pid) })
        }
    }

    /// The Mac side of a guest window: its part on the guest display (none: not shown), its kind.
    nonisolated static func seamlessWindow(_ window: AgentGuestWindow, on geometry: SeamlessGeometry) -> SeamlessWindow? {
        guard let frame = window.frame.flatMap(geometry.visiblePart) else { return nil }
        return SeamlessWindow(
            id: window.id, pid: window.pid, app: window.app, rect: frame, title: window.title, kind: kind(window.kind),
            owner: window.owner)
    }

    /// A window minimized in the guest (its rectangle is far off the display).
    nonisolated static func minimizedWindow(_ window: AgentGuestWindow) -> SeamlessWindow {
        SeamlessWindow(
            id: window.id, pid: window.pid, app: window.app, rect: .zero, title: window.title, kind: kind(window.kind),
            owner: window.owner, minimized: true)
    }

    nonisolated private static func kind(_ kind: AgentGuestWindow.Kind) -> SeamlessWindow.Kind {
        switch kind {
        case .normal, .unknown: .normal
        case .dialog: .dialog
        case .popup, .menu, .tooltip: .popup
        }
    }
}

/// Seamless mode's Dock menu: the guest's app windows by title. With the taskbar hidden, it is the way back to a
/// window minimized in Windows (choosing it restores and raises it).
@MainActor
final class SeamlessDock {
    struct Window: Equatable {
        let id: UInt64
        let title: String
        let minimized: Bool
    }

    var windows: [Window] = []
    let activate: (UInt64) -> Void

    init(activate: @escaping (UInt64) -> Void) {
        self.activate = activate
    }

    nonisolated static func windows(of model: SeamlessModel) -> [Window] {
        model.appWindows.map { Window(id: $0.id, title: $0.title, minimized: $0.state == .minimized) }
    }
}

/// Seamless mode's one ⌘-Tab entry per VM, made to say which Windows app is in front: the helper's Dock and ⌘-Tab icon
/// becomes that app's (its Mac app's icon), and a menu named after it follows the app menu, with its window's Close
/// and Minimize and the app's Quit (the keys work without it: the guest window's view takes them first).
@MainActor
final class SeamlessAppIdentity {
    struct App: Equatable {
        let name: String
        let icon: NSImage?
        /// The guest window in front and its process.
        let window: UInt64
        let pid: UInt32
    }

    private(set) var app: App?
    private var item: NSMenuItem?
    private let vmIcon: () -> NSImage?
    private let close: (UInt64) -> Void
    private let minimize: (UInt64) -> Void
    private let quit: (UInt32) -> Void

    init(
        vmIcon: @escaping () -> NSImage?, close: @escaping (UInt64) -> Void, minimize: @escaping (UInt64) -> Void,
        quit: @escaping (UInt32) -> Void
    ) {
        self.vmIcon = vmIcon
        self.close = close
        self.minimize = minimize
        self.quit = quit
    }

    /// Shows `app` (nil: no Windows app in front: the VM's own icon, no app menu).
    func show(_ app: App?) {
        guard app != self.app else { return }
        self.app = app
        NSApp.applicationIconImage = app?.icon ?? vmIcon()
        guard let main = NSApp.mainMenu else { return }
        if let item, main.items.contains(item) { main.removeItem(item) }
        item = nil
        guard let app else { return }
        let menu = NSMenu(title: app.name)
        menu.addItem(DockMenuItem(title: "Close Window") { [weak self] in self?.close(app.window) })
        menu.addItem(DockMenuItem(title: "Minimize") { [weak self] in self?.minimize(app.window) })
        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: "Quit \(app.name)") { [weak self] in self?.quit(app.pid) })
        let holder = NSMenuItem(title: app.name, action: nil, keyEquivalent: "")
        holder.submenu = menu
        main.insertItem(holder, at: min(1, main.items.count))
        item = holder
    }
}

/// Why seamless mode shows the Windows desktop.
enum SeamlessDesktopReason {
    /// The person asked (Show Windows Desktop).
    case asked
    /// Windows waits for the person where no app window shows it: its lock or sign-in screen, a UAC prompt.
    case needsYou
}
