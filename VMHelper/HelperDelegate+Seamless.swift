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
        guard let screen = NSScreen.main else { return }
        let scale = screen.backingScaleFactor
        let pixels = CGSize(width: screen.frame.width * scale, height: screen.frame.height * scale)
        // Maximized guest windows fill the part of the screen Mac windows may use: below the menu bar, beside the Dock.
        let workArea = SeamlessGeometry(guestSize: pixels, screen: screen.frame, backingScale: scale)
            .guestRect(for: screen.visibleFrame).integral
        let wanted = HelperController.SeamlessDisplay(
            widthPx: UInt32(pixels.width), heightPx: UInt32(pixels.height), scale: Double(scale), workArea: workArea)
        let screenFrame = screen.frame
        Task { _ = await controller.seamlessPrepareConfig(widthPx: Int(pixels.width), heightPx: Int(pixels.height)) }
        // Guest apps are apps the person switches to: the helper is a regular app (Dock, ⌘-Tab) while they show.
        NSApp.setActivationPolicy(.regular)
        let crops = display.beginSeamless()
        seamlessDock = SeamlessDock { id in Task { await controller.seamlessActivate(id) } }
        crops.onActivate = { id in Task { await controller.seamlessActivate(id) } }
        crops.onClose = { id in Task { await controller.seamlessClose(id) } }
        crops.onMinimize = { id in Task { await controller.seamlessMinimize(id) } }
        // Clipboard sharing runs while a guest window is key, as it does while the VM window is.
        crops.onFocus = { focused in Task { await controller.windowFocusChanged(focused) } }
        crops.isTitleBar = { id, point in await controller.seamlessIsTitleBar(id, x: Int(point.x), y: Int(point.y)) }
        crops.onMove = { id, rect in Task { await controller.seamlessMove(id, to: rect) } }
        // In order: each piece of text after the one before.
        let typing = AsyncStream.makeStream(of: (text: String, erase: Int, done: @MainActor () -> Void).self)
        crops.onType = { typing.continuation.yield(($0, $1, $2)) }
        Task {
            for await piece in typing.stream {
                await controller.seamlessType(piece.text, erasing: piece.erase)
                await piece.done()
            }
        }
        seamlessLog.notice("seamless mode: asking for \(wanted.widthPx)x\(wanted.heightPx) at \(scale)x")
        Task {
            await controller.runSeamless(display: wanted) { model, _ in
                let pcKeys = Set((await controller.currentConfig.ui.fields.pcKeysApps ?? []).map { $0.lowercased() })
                await MainActor.run {
                    guard let guestSize = display.guestDisplaySize else { return }
                    let geometry = SeamlessGeometry(guestSize: guestSize, screen: screenFrame, backingScale: scale)
                    let shown = model.shown.compactMap { Self.seamlessWindow($0, on: geometry) }
                    // Minimized ones too: their Mac windows wait in the Dock.
                    let minimized = model.appWindows.filter { $0.state == .minimized }.map(Self.minimizedWindow)
                    crops.pcKeysApps = pcKeys
                    crops.show(shown + minimized, foreground: model.foreground, geometry: geometry)
                    self.seamlessDock?.windows = SeamlessDock.windows(of: model)
                    seamlessLog.debug(
                        "seamless update \(model.seq ?? 0): \(shown.count) windows, guest \(Int(guestSize.width))x\(Int(guestSize.height))")
                }
            }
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
