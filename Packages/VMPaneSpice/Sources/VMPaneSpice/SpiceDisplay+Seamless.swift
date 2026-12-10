import AppKit
@preconcurrency import CocoaSpice
@preconcurrency import CocoaSpiceRenderer
import MetalKit
import VMPaneQEMU

/// A guest window as seamless mode shows it.
public struct SeamlessWindow: Equatable, Sendable {
    public enum Kind: Sendable { case normal, dialog, popup }

    public var id: UInt64
    /// The guest process it belongs to (⌘Q closes its windows).
    public var pid: UInt32
    /// In guest pixels, origin top left.
    public var rect: CGRect
    public var title: String
    public var kind: Kind

    public init(id: UInt64, pid: UInt32 = 0, rect: CGRect, title: String, kind: Kind) {
        self.id = id
        self.pid = pid
        self.rect = rect
        self.title = title
        self.kind = kind
    }
}

/// A window showing one guest window: no frame of its own (the guest draws its title bar), but key and main like any
/// app window. Pop-ups (menus, drop-downs, tooltips) never take the keyboard: the guest would close them.
final class SeamlessCropWindow: NSWindow {
    var takesKeyboard = true
    override var canBecomeKey: Bool { takesKeyboard }
    override var canBecomeMain: Bool { takesKeyboard }

    /// Where the guest has the window, even under the menu bar: AppKit would push it down, off its picture.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// A click on a guest window brings VMPane forward with it, as a click on any app's window does: the keys typed
    /// next are the guest's.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, takesKeyboard, !NSApp.isActive {
            NSApp.activate()
            makeKeyAndOrderFront(nil)
        }
        super.sendEvent(event)
    }
}

/// Seamless mode's Mac windows (spike S15): each guest app window in a borderless window of its own, drawn by a
/// CocoaSpice renderer of its own that shows only that window's part of the one guest display texture, its pointer
/// mapped back into guest pixels. Every renderer shares the VM window's command queue, so each draws after the texture
/// copy before it (patch 0006). The guest's windows lie where the Mac shows them (`SeamlessGeometry`): what covers a
/// window in the guest covers it on the Mac too, as long as the stacking order is the same.
@MainActor
public final class SeamlessCrops {
    private struct Crop {
        let window: SeamlessCropWindow
        let view: SpiceView
        let renderer: CSMetalRenderer
        var shown: SeamlessWindow
        /// Moved to another Mac display: how far (Mac points) from where the guest has it (`SeamlessGeometry.placement`).
        var offset: CGPoint?
    }

    private unowned let owner: SpiceDisplay
    private var crops: [UInt64: Crop] = [:]
    /// Top to bottom, as last shown.
    private var order: [UInt64] = []
    private var foreground: UInt64?
    private var geometry: SeamlessGeometry?
    private var display: CSDisplay?
    private var observers: [NSObjectProtocol] = []
    /// The guest's pointer shape, shown as the Mac pointer over every crop (the guest's own drawing of it is off).
    private var cursor: NSCursor?
    private var cursorShape: NSKeyValueObservation?
    /// Whether a guest window was key at the last report.
    private var focused = false
    var input: CSInput? {
        didSet { for crop in crops.values { crop.view.input = input } }
    }
    /// A Mac window of a guest window became key (a click, ⌘-`): the guest should give that window the keyboard.
    public var onActivate: ((UInt64) -> Void)?
    /// ⌘W in a guest window's Mac window: the guest should close that window, as its close button does.
    public var onClose: ((UInt64) -> Void)?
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

    /// The guest pointer becomes the Mac's: not drawn into the picture (one pointer on screen, not two, and none left
    /// in a window the pointer left), its shape set as each crop's cursor (patch 0008).
    private func followCursor(_ guestCursor: CSCursor?) {
        guard let guestCursor else { return }
        guestCursor.isInhibited = true
        cursorShape = guestCursor.observe(\.shapePixels, options: [.initial]) { [weak self] source, _ in
            nonisolated(unsafe) let source = source
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.setCursor(SeamlessCrops.cursor(source)) }
            }
        }
    }

    private func setCursor(_ cursor: NSCursor?) {
        self.cursor = cursor
        for crop in crops.values { crop.view.hostCursor = cursor }
    }

    /// An NSCursor of the guest's shape, one guest pixel to one Mac pixel.
    nonisolated static func cursor(_ source: CSCursor) -> NSCursor? {
        let size = source.cursorSize
        let width = Int(size.width), height = Int(size.height)
        guard let pixels = source.shapePixels, width > 0, height > 0, width <= 512, height <= 512,
            pixels.count == width * height * 4, let provider = CGDataProvider(data: pixels as CFData),
            let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.first.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let points = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        let hotspot = source.shapeHotspot
        return NSCursor(image: NSImage(cgImage: image, size: points), hotSpot: NSPoint(x: hotspot.x / scale, y: hotspot.y / scale))
    }

    /// Shows `windows` (top to bottom) and nothing else, `foreground` with the keyboard when VMPane is the active app.
    public func show(_ windows: [SeamlessWindow], foreground: UInt64?, geometry: SeamlessGeometry) {
        self.geometry = geometry
        let ids = Set(windows.map(\.id))
        for (id, crop) in crops where !ids.contains(id) { remove(crop, id: id) }
        var added: Set<UInt64> = []
        for window in windows {
            if var crop = crops[window.id] {
                if crop.shown != window {
                    crop.shown = window
                    crops[window.id] = crop
                    place(crop)
                }
            } else {
                crops[window.id] = make(window)
                added.insert(window.id)
            }
        }
        let newOrder = windows.map(\.id)
        let raised = foreground != self.foreground ? foreground : nil
        self.foreground = foreground
        stack(newOrder, added: added, raised: raised)
        order = newOrder
    }

    /// Closes every window.
    public func stop() {
        for (id, crop) in crops { remove(crop, id: id) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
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
        let window = SeamlessCropWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.takesKeyboard = shown.kind != .popup
        window.level = shown.kind == .popup ? .popUpMenu : .normal
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.initialFirstResponder = view
        window.collectionBehavior = shown.kind == .popup ? [.transient, .ignoresCycle] : [.managed, .participatesInCycle]
        window.title = shown.title
        let crop = Crop(window: window, view: view, renderer: renderer, shown: shown)
        place(crop)
        display?.addRenderer(renderer)
        wire(view, window, shown)
        return crop
    }

    /// The keyboard, title-bar moves, ⌘W/⌘Q and activation of the Mac window showing `shown`.
    private func wire(_ view: SpiceView, _ window: SeamlessCropWindow, _ shown: SeamlessWindow) {
        let id = shown.id
        let center = NotificationCenter.default
        view.typeText = { [weak self] text, erase, done in
            if let onType = self?.onType { onType(text, erase, done) } else { done() }
        }
        if shown.kind != .popup {
            view.isTitleBar = { [weak self] point in await self?.isTitleBar?(id, point) ?? false }
            view.windowMoved = { [weak self, weak window] in
                guard let self, let window, let geometry = self.geometry, var crop = self.crops[id] else { return }
                let placed = geometry.placement(of: window.frame, showing: crop.shown.rect)
                crop.offset = placed.offset
                self.crops[id] = crop
                if let guest = placed.guest { self.onMove?(id, guest) } else { self.place(crop) }
            }
        }
        view.windowShortcut = { [weak self] key in
            guard let self, let shown = self.crops[id]?.shown else { return false }
            // ⌘W: this window; ⌘Q: every window of its app, as quitting it on the Mac would.
            let ids = key == "w" ? [id] : self.order.filter { self.crops[$0]?.shown.pid == shown.pid && shown.pid != 0 }
            for target in ids.isEmpty ? [id] : ids { self.onClose?(target) }
            return true
        }
        observers.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    // The keyboard follows the key window: Caps Lock in step, nothing held from before.
                    view?.focusGained()
                    self?.focusMoved()
                    guard let self, self.foreground != id else { return }
                    self.foreground = id
                    self.onActivate?(id)
                }
            })
        observers.append(
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    view?.focusLost()
                    self?.focusMoved()
                }
            })
        // Moved to a display of another backing scale: drawn at its pixels.
        observers.append(
            center.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let crop = self.crops[id] else { return }
                    self.place(crop)
                }
            })
    }

    /// Tells whether a guest window is key, once the key window settled (moving between two guest windows is no
    /// change).
    private func focusMoved() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let focused = self.crops.values.contains { $0.window.isKeyWindow }
                guard focused != self.focused else { return }
                self.focused = focused
                self.onFocus?(focused)
            }
        }
    }

    /// Puts the window where the guest has it (or as far from there as it was moved to another display), its renderer
    /// on its part of the display.
    private func place(_ crop: Crop) {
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
        let fronted = ids.filter { added.contains($0) || $0 == raised }
        for id in fronted.reversed() { crops[id]?.window.orderFrontRegardless() }
        var above: SeamlessCropWindow?
        for id in ids {
            guard let crop = crops[id], crop.window.level == .normal else { continue }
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
        display?.removeRenderer(crop.renderer)
        crop.view.input = nil
        crop.window.orderOut(nil)
        crop.window.contentView = nil
        crops[id] = nil
    }
}

extension SpiceDisplay {
    /// Whether seamless mode shows the guest's windows instead of the VM window.
    public var isSeamless: Bool { seamless != nil }

    /// The guest display's size in pixels, once the SPICE session has it.
    public var guestDisplaySize: CGSize? {
        guard let size = display?.displaySize, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// Starts seamless mode: the VM window goes away (its renderer leaves the display, so a hidden window holds up no
    /// frame) and guest windows show through the crops returned.
    public func beginSeamless() -> SeamlessCrops {
        if let seamless { return seamless }
        let crops = SeamlessCrops(owner: self)
        seamless = crops
        crops.input = view.input
        if let display {
            display.removeRenderer(renderer)
            crops.attach(display)
        }
        window.orderOut(nil)
        return crops
    }

    /// Ends seamless mode: the crops close and the VM window draws again (shown by the caller).
    public func endSeamless() {
        guard let crops = seamless else { return }
        crops.stop()
        crops.detach()
        seamless = nil
        if let display { display.addRenderer(renderer) }
    }
}
