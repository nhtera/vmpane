import AppKit
@preconcurrency import CocoaSpice
@preconcurrency import CocoaSpiceRenderer
import IOSurface
import MetalKit
import VMPaneQEMU
import os

private let raiseLog = Logger(subsystem: "app.vmpane.mac.vm", category: "seamless")

/// Seamless mode's Mac windows (spike S15): each guest app window in a borderless window of its own, drawn by a
/// CocoaSpice renderer of its own that shows only that window's part of the one guest display texture, its pointer
/// mapped back into guest pixels. Every renderer shares the VM window's command queue, so each draws after the texture
/// copy before it (patch 0006). The guest's windows lie where the Mac shows them (`SeamlessGeometry`): what covers a
/// window in the guest covers it on the Mac too, as long as the stacking order is the same.
@MainActor
public final class SeamlessCrops {
    struct Crop {
        let window: SeamlessCropWindow
        let view: SpiceView
        let renderer: CSMetalRenderer
        var shown: SeamlessWindow
        /// Moved to another Mac display: how far (Mac points) from where the guest has it (`SeamlessGeometry.placement`).
        var offset: CGPoint?
    }

    private unowned let owner: SpiceDisplay
    var crops: [UInt64: Crop] = [:]
    /// Top to bottom, as last shown.
    var order: [UInt64] = []
    var foreground: UInt64?
    /// Windows another guest window covers part of in the guest (their pictures there show that window).
    var covered: Set<UInt64> = []
    /// Windows clicked while covered, waiting for the guest to raise them before they come forward on the Mac.
    var raiseWaiting: Set<UInt64> = []
    var geometry: SeamlessGeometry?
    /// The frames shared with other processes (one Mac process per Windows app), once asked for.
    var frameShare: SeamlessFrameShare?
    /// Whether another process shows the windows (`cropsHidden`).
    var hidesCrops = false
    /// The guest's pointer shape changed (for the processes that show the windows).
    public var onCursor: ((NSCursor?) -> Void)?

    /// Shares every frame of the guest display with other processes from now on: `onSurfaces` names the surfaces
    /// (IOSurface ids, the display's size), `onFrame` the one holding the newest frame.
    public func shareFrames(onSurfaces: @escaping ([IOSurfaceRef], CGSize) -> Void, onFrame: @escaping (Int) -> Void) {
        let share = frameShare ?? SeamlessFrameShare(device: owner.renderer.device, commandQueue: owner.renderer.commandQueue)
        share.onSurfaces = onSurfaces
        share.onFrame = onFrame
        if frameShare == nil {
            frameShare = share
            display?.addRenderer(share)
        }
    }
    var display: CSDisplay?
    var observers: [NSObjectProtocol] = []
    /// The guest's pointer shape, shown as the Mac pointer over every crop (the guest's own drawing of it is off).
    var cursor: NSCursor?
    var cursorShape: NSKeyValueObservation?
    /// Whether a guest window was key at the last report.
    var focused = false
    var input: CSInput? {
        didSet { for crop in crops.values { crop.view.input = input } }
    }
    /// A Mac window of a guest window became key (a click, ⌘-`): the guest should give that window the keyboard.
    public var onActivate: ((UInt64) -> Void)?
    /// ⌘W in a guest window's Mac window: the guest should close that window, as its close button does.
    public var onClose: ((UInt64) -> Void)?
    /// A guest window's Mac window is on a Space not shown now: the guest should put it below the others, so it
    /// covers nothing in the pictures of the windows shown (they share one guest display).
    public var onLower: ((UInt64) -> Void)?
    /// ⌘M in a guest window's Mac window: the guest should minimize that window (its Mac window then goes to the Dock).
    public var onMinimize: ((UInt64) -> Void)?
    /// Programs (`notepad.exe`, lowercase) whose windows take ⌘ as the Windows key and every ⌘-shortcut as it comes
    /// (a remote desktop client, a game): the per-app exception to Mac shortcuts.
    public var pcKeysApps: Set<String> = [] {
        didSet {
            guard pcKeysApps != oldValue else { return }
            for crop in crops.values { setShortcuts(crop) }
        }
    }
    /// Text a Mac input method composed in a guest window's Mac window: the guest should type it there.
    /// Calls `done` once the guest typed it (keys pressed meanwhile wait for it).
    public var onType: ((_ text: String, _ erase: Int, _ done: @escaping @MainActor () -> Void) -> Void)?
    /// Whether a guest pixel is window `id`'s title bar (a press there moves the Mac window).
    public var isTitleBar: ((UInt64, CGPoint) async -> Bool)?
    /// A guest window's Mac window was moved by its title bar: the guest should put the window at this rectangle.
    public var onMove: ((UInt64, CGRect) -> Void)?
    /// Whether one of the guest windows is the key window (clipboard sharing runs only then), on each change.
    public var onFocus: ((Bool) -> Void)?

    init(owner: SpiceDisplay) {
        self.owner = owner
        // A display unplugged: windows moved there come back to where the guest has them.
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.bringBackStranded() }
            })
        // Another Space: the windows not on it go below in the guest.
        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.lowerOffSpace() }
            })
    }

    private func lowerOffSpace() {
        for id in order.reversed() {
            guard let crop = crops[id], crop.window.isVisible, !crop.window.isOnActiveSpace, !crop.shown.minimized else { continue }
            onLower?(id)
        }
    }

    private func bringBackStranded() {
        let screens = NSScreen.screens.map(\.frame)
        for (id, var crop) in crops where crop.offset != nil && !screens.contains(where: { $0.intersects(crop.window.frame) }) {
            crop.offset = nil
            crops[id] = crop
            place(crop)
        }
    }

    /// The SPICE display (re)appeared: every window draws from it.
    func attach(_ display: CSDisplay) {
        self.display = display
        if let frameShare { display.addRenderer(frameShare) }
        for crop in crops.values { display.addRenderer(crop.renderer) }
        followCursor(display.cursor)
    }

    func detach() {
        if let frameShare { display?.removeRenderer(frameShare) }
        for crop in crops.values { display?.removeRenderer(crop.renderer) }
        display?.cursor?.isInhibited = false
        cursorShape = nil
        display = nil
    }

    /// Shows `windows` (top to bottom) and nothing else, `foreground` with the keyboard when VMPane is the active app.
    public func show(_ windows: [SeamlessWindow], foreground: UInt64?, geometry: SeamlessGeometry) {
        self.geometry = geometry
        let ids = Set(windows.map(\.id))
        for (id, crop) in crops where !ids.contains(id) { remove(crop, id: id) }
        var added: Set<UInt64> = []
        for window in windows {
            if var crop = crops[window.id] {
                guard crop.shown != window else { continue }
                if window.minimized {
                    // Keeps the rectangle it had: a minimized window's is far off the display.
                    crop.shown.minimized = true
                    crop.shown.title = window.title
                    crop.window.title = window.title
                    crops[window.id] = crop
                    if !crop.window.isMiniaturized { crop.window.miniaturize(nil) }
                    continue
                }
                crop.shown = window
                crops[window.id] = crop
                if crop.window.isMiniaturized { crop.window.deminiaturize(nil) }
                place(crop)
            } else if !window.minimized {
                // A window first seen minimized has no picture to put in the Dock: it shows once restored.
                crops[window.id] = make(window)
                added.insert(window.id)
            }
        }
        adopt(windows)
        covered = Self.covered(windows)
        let newOrder = windows.filter { !$0.minimized }.map(\.id)
        let raised = foreground != self.foreground ? foreground : nil
        self.foreground = foreground
        stack(newOrder, added: added, raised: raised)
        order = newOrder
    }

    /// The windows (`windows` top to bottom) that a window above them overlaps.
    public static func covered(_ windows: [SeamlessWindow]) -> Set<UInt64> {
        var above: [CGRect] = []
        var covered: Set<UInt64> = []
        for window in windows where !window.minimized {
            if above.contains(where: { $0.intersects(window.rect) }) { covered.insert(window.id) }
            above.append(window.rect)
        }
        return covered
    }

    /// How long a raised window that was covered waits for the guest to repaint it before it comes forward, and how
    /// long a clicked one waits for the guest to raise it at all.
    static let repaintWait: TimeInterval = 0.08
    static let raiseTimeout: TimeInterval = 0.5

    /// A covered window was clicked: it comes forward once the guest raised it (`stack`), or after `raiseTimeout`.
    func waitForRaise(_ id: UInt64) {
        guard raiseWaiting.insert(id).inserted else { return }
        raiseLog.debug("window \(id): clicked while covered, waiting for the guest to raise it")
        onActivate?(id)  // a press on the title bar may stay the Mac's (a move): the guest raises the window anyway
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.raiseTimeout) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.raiseWaiting.remove(id) != nil else { return }
                self.bringForward(id)
            }
        }
    }

    /// Orders window `id` front and gives it the keyboard when VMPane is active.
    func bringForward(_ id: UInt64) {
        guard let crop = crops[id] else { return }
        raiseLog.debug("window \(id): brought forward")
        if crop.window.takesKeyboard, NSApp.isActive {
            crop.window.makeKeyAndOrderFront(nil)
            crop.window.makeFirstResponder(crop.view)
        } else {
            crop.window.orderFrontRegardless()
        }
    }

    /// Closes every window.
    public func stop() {
        for (id, crop) in crops { remove(crop, id: id) }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        order = []
    }

    private func make(_ shown: SeamlessWindow) -> Crop {
        // A Metal view (or its window) that starts at zero size never shows a frame, even once it is resized: both
        // start at the window's size.
        let frame = geometry?.windowFrame(for: shown.rect) ?? NSRect(x: 0, y: 0, width: 100, height: 100)
        let view = SpiceView(frame: NSRect(origin: .zero, size: frame.size), device: owner.renderer.device)
        let renderer = CSMetalRenderer(metalKitView: view, commandQueue: owner.renderer.commandQueue)
        let id = shown.id
        view.delegate = renderer
        // Drawn when the picture changes (patch 0007), not on every display refresh: a crop at rest costs nothing.
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.input = input
        view.hostCursor = cursor
        view.guestPointMapper = { [weak self, weak view] point in
            guard let self, let view, let geometry = self.geometry, let rect = self.crops[id]?.shown.rect else { return nil }
            let guest = geometry.guestPoint(point, inViewOfHeight: view.bounds.height, showing: rect)
            // Beyond the window (a drag of its title bar) the pointer goes on, but never off the guest display.
            return CGPoint(
                x: min(max(guest.x, 0), geometry.guestSize.width - 1), y: min(max(guest.y, 0), geometry.guestSize.height - 1))
        }
        // Miniaturizable, still without a frame: ⌘M and the guest's minimize put it in the Dock.
        let window = SeamlessCropWindow(contentRect: frame, styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
        window.takesKeyboard = shown.kind != .popup
        window.level = shown.kind == .popup ? .popUpMenu : .normal
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.initialFirstResponder = view
        window.collectionBehavior = shown.kind == .popup ? [.transient, .ignoresCycle] : [.managed, .participatesInCycle]
        window.title = shown.title
        let crop = Crop(window: window, view: view, renderer: renderer, shown: shown)
        setShortcuts(crop)
        hide(crop)
        place(crop)
        display?.addRenderer(renderer)
        wire(view, window, shown)
        return crop
    }

    /// Puts the window where the guest has it (or as far from there as it was moved to another display), its renderer
    /// on its part of the display.
    func place(_ crop: Crop) {
        guard let geometry else { return }
        let rect = crop.shown.rect
        crop.window.title = crop.shown.title
        let offset = crop.offset ?? .zero
        crop.window.setFrame(geometry.windowFrame(for: rect).offsetBy(dx: offset.x, dy: offset.y), display: false)
        // The renderer learns the drawable's size from this callback only; it read the size before the view was in a
        // window (no backing scale yet).
        crop.renderer.mtkView(crop.view, drawableSizeWillChange: crop.view.drawableSize)
        let backing = crop.window.backingScaleFactor
        crop.renderer.viewportScale = geometry.viewportScale(backing: backing)
        crop.renderer.viewportOrigin = geometry.viewportOrigin(for: rect, backing: backing)
    }

    /// Stacks the windows as the guest does: each below the one above it in the guest; new and raised ones come to the
    /// front (above other apps too: the guest opened or raised them).
    private func stack(_ ids: [UInt64], added: Set<UInt64>, raised: UInt64?) {
        // A window clicked while covered comes forward (and the others go below it) a moment after the guest raised
        // it, once it repainted; until then the Mac windows stay as they are.
        if let raised, raiseWaiting.remove(raised) != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.repaintWait) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.foreground == raised else { return }
                    self.stack(self.order, added: [], raised: raised)
                    self.bringForward(raised)
                }
            }
            for id in added { crops[id]?.window.orderFrontRegardless() }
            return
        }
        let fronted = ids.filter { added.contains($0) || $0 == raised }
        for id in fronted.reversed() { crops[id]?.window.orderFrontRegardless() }
        var above: SeamlessCropWindow?
        for id in ids {
            // A child window stays above its owner on its own.
            guard let crop = crops[id], crop.window.level == .normal, crop.window.parent == nil else { continue }
            if let above, !fronted.contains(id) {
                crop.window.order(.below, relativeTo: above.windowNumber)
            } else if !crop.window.isVisible {
                crop.window.orderFrontRegardless()
            }
            above = crop.window
        }
        if let raised, let crop = crops[raised], crop.window.takesKeyboard, NSApp.isActive, !crop.window.isKeyWindow {
            crop.window.makeKeyAndOrderFront(nil)
            crop.window.makeFirstResponder(crop.view)
        }
    }

    private func remove(_ crop: Crop, id: UInt64) {
        // Its dialogs stay (ordering out a parent hides its children).
        for child in crop.window.childWindows ?? [] { crop.window.removeChildWindow(child) }
        crop.window.parent?.removeChildWindow(crop.window)
        display?.removeRenderer(crop.renderer)
        crop.view.input = nil
        crop.window.orderOut(nil)
        crop.window.contentView = nil
        crops[id] = nil
    }
}
