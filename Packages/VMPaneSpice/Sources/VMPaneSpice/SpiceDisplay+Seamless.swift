import AppKit
@preconcurrency import CocoaSpice
@preconcurrency import CocoaSpiceRenderer
import MetalKit
import VMPaneQEMU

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
        /// The parts of it (guest pixels) other guest windows are on top of in the guest: its Mac window keeps showing
        /// what it showed there last (`hold`).
        var covers: [CGRect] = []
    }

    private unowned let owner: SpiceDisplay
    var crops: [UInt64: Crop] = [:]
    /// Top to bottom, as last shown.
    var order: [UInt64] = []
    var foreground: UInt64?
    /// Covers a window gets once the guest has drawn what they no longer hide (`hold`).
    var pendingCovers: [UInt64: [CGRect]] = [:]
    var geometry: SeamlessGeometry?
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
        for crop in crops.values { display.addRenderer(crop.renderer) }
        followCursor(display.cursor)
    }

    func detach() {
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
        let newOrder = windows.filter { !$0.minimized }.map(\.id)
        let raised = foreground != self.foreground ? foreground : nil
        self.foreground = foreground
        stack(newOrder, added: added, raised: raised)
        order = newOrder
        hold(windows)
    }

    /// Where guest windows overlap, the lower one's Mac window keeps showing its own last picture of the part the upper
    /// one covers in the guest, never the upper one's pixels: a window raised on the Mac (a click) is on top here
    /// before it is in the guest, and a window on another Space can lie under the ones shown in the guest. Uncovered
    /// parts show the guest again a moment after the guest says so, once it drew them.
    private func hold(_ windows: [SeamlessWindow]) {
        var above: [CGRect] = []
        for window in windows where !window.minimized {
            defer { if let part = geometry?.visiblePart(of: window.rect) { above.append(part) } }
            guard let crop = crops[window.id] else { continue }
            let covers = above.filter { $0.intersects(window.rect) }
            let wanted = pendingCovers[window.id] ?? crop.covers
            guard covers != wanted else { continue }
            let before = SeamlessGeometry.uncovered(window.rect, by: crop.covers)
            let revealed = SeamlessGeometry.uncovered(window.rect, by: covers).contains {
                !SeamlessGeometry.uncovered($0, by: before).isEmpty
            }
            guard revealed else {
                pendingCovers[window.id] = nil
                cover(window.id, with: covers)
                continue
            }
            let waiting = pendingCovers[window.id] != nil
            pendingCovers[window.id] = covers
            guard !waiting else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealDelay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let covers = self.pendingCovers.removeValue(forKey: window.id) else { return }
                    self.cover(window.id, with: covers)
                }
            }
        }
    }

    /// How long a part a guest window no longer covers keeps its last picture: the guest's pixels of a raised window
    /// come a frame or two after its new order.
    static let revealDelay: TimeInterval = 0.15

    private func cover(_ id: UInt64, with covers: [CGRect]) {
        guard var crop = crops[id] else { return }
        crop.covers = covers
        crops[id] = crop
        keep(crop)
    }

    /// Tells the renderer which parts of the window to draw: those no other guest window covers.
    func keep(_ crop: Crop) {
        guard let geometry else { return }
        let rect = crop.shown.rect
        let backing = crop.window.backingScaleFactor
        let shown = SeamlessGeometry.uncovered(geometry.visiblePart(of: rect) ?? rect, by: crop.covers)
        crop.renderer.drawRects = shown.map {
            NSValue(rect: geometry.drawableRect(of: $0, showing: rect, backing: backing))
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
        // The renderer keeps the last picture of the parts another guest window covers (`hold`), and copies it to the
        // drawable.
        view.framebufferOnly = false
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
        keep(crop)
    }

    /// Stacks the windows as the guest does: each below the one above it in the guest; new and raised ones come to the
    /// front (above other apps too: the guest opened or raised them).
    private func stack(_ ids: [UInt64], added: Set<UInt64>, raised: UInt64?) {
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
        pendingCovers[id] = nil
        crop.view.input = nil
        crop.window.orderOut(nil)
        crop.window.contentView = nil
        crops[id] = nil
    }
}
