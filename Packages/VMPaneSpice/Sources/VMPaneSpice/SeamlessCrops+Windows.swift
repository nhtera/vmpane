import AppKit
@preconcurrency import CocoaSpice
@preconcurrency import CocoaSpiceRenderer
import MetalKit
import VMPaneQEMU

/// The Mac side of each crop: its keyboard, moves, shortcuts, key status and dialogs, and the guest's pointer.
extension SeamlessCrops {
    /// The guest pointer becomes the Mac's: not drawn into the picture (one pointer on screen, not two, and none left
    /// in a window the pointer left), its shape set as each crop's cursor (patch 0008).
    func followCursor(_ guestCursor: CSCursor?) {
        guard let guestCursor else { return }
        guestCursor.isInhibited = true
        cursorShape = guestCursor.observe(\.shapePixels, options: [.initial]) { [weak self] source, _ in
            nonisolated(unsafe) let source = source
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.setCursor(SeamlessCrops.cursor(source)) }
            }
        }
    }

    func setCursor(_ cursor: NSCursor?) {
        self.cursor = cursor
        for crop in crops.values { crop.view.hostCursor = cursor }
        onCursor?(cursor)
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

    /// The keyboard, title-bar moves, ⌘W/⌘Q and activation of the Mac window showing `shown`.
    func wire(_ view: SpiceView, _ window: SeamlessCropWindow, _ shown: SeamlessWindow) {
        let id = shown.id
        view.typeText = { [weak self] text, erase, done in
            if let onType = self?.onType { onType(text, erase, done) } else { done() }
        }
        if shown.kind != .popup {
            // Covered in the guest, a clicked window comes forward once the guest raised and repainted it, never
            // showing the window above it there.
            let holds: () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.covered.contains(id) && self.foreground != id
            }
            window.holdsRaise = holds
            window.raiseLater = { [weak self] in self?.waitForRaise(id) }
            view.isTitleBar = { [weak self] point in await self?.isTitleBar?(id, point) ?? false }
            view.windowMoved = { [weak self] in
                guard let self, let crop = self.crops[id] else { return }
                // Its dialogs moved with it (child windows): they go where they are shown too.
                let children = crop.window.childWindows ?? []
                self.moved(id)
                for child in children {
                    if let childID = self.crops.first(where: { $0.value.window === child })?.key { self.moved(childID) }
                }
            }
        }
        view.windowShortcut = { [weak self] key in
            guard let self, let shown = self.crops[id]?.shown else { return false }
            if key == "m" {
                self.onMinimize?(id)
                return true
            }
            // ⌘W: this window; ⌘Q: every window of its app, as quitting it on the Mac would.
            let ids = key == "w" ? [id] : self.order.filter { self.crops[$0]?.shown.pid == shown.pid && shown.pid != 0 }
            for target in ids.isEmpty ? [id] : ids { self.onClose?(target) }
            return true
        }
        observe(window, id: id, view: view)
    }

    /// Key status, the Dock and display changes of the Mac window showing guest window `id`.
    private func observe(_ window: SeamlessCropWindow, id: UInt64, view: SpiceView) {
        let center = NotificationCenter.default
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
        // Brought back from the Dock on the Mac: the guest restores the window too.
        observers.append(
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.crops[id]?.shown.minimized == true else { return }
                    self.onActivate?(id)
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

    /// Where a Mac window moved by its title bar is shown in the guest: the guest is told, or (on another display) it
    /// stays where it is shown and the guest keeps it where it was.
    func moved(_ id: UInt64) {
        guard let geometry, var crop = crops[id] else { return }
        let placed = geometry.placement(of: crop.window.frame, showing: crop.shown.rect)
        crop.offset = placed.offset
        crops[id] = crop
        if let guest = placed.guest { onMove?(id, guest) } else { place(crop) }
    }

    /// ⌘ as on the Mac, or as the Windows key for the programs in `pcKeysApps`.
    func setShortcuts(_ crop: Crop) {
        let mac = !pcKeysApps.contains(crop.shown.app.lowercased())
        if crop.view.macShortcuts != mac { crop.view.macShortcuts = mac }
    }

    /// Dialogs and other owned windows ride on their owner's Mac window (child windows): above it, moved with it,
    /// in the same Space. Pop-ups keep their own level, above everything.
    func adopt(_ windows: [SeamlessWindow]) {
        for window in windows {
            guard let crop = crops[window.id], window.kind != .popup, !window.minimized else { continue }
            let owner = window.owner.flatMap { crops[$0] }.flatMap { $0.shown.minimized ? nil : $0.window }
            let parent = crop.window.parent
            guard parent !== owner else { continue }
            parent?.removeChildWindow(crop.window)
            if let owner, owner.level == crop.window.level, !Self.ownsAbove(crop.window, owner) {
                owner.addChildWindow(crop.window, ordered: .above)
            }
        }
    }

    /// Whether `window` is `other` or one of its parents (a child window cannot take its own ancestor as a child).
    static func ownsAbove(_ window: NSWindow, _ other: NSWindow) -> Bool {
        var current: NSWindow? = other
        while let next = current {
            if next === window { return true }
            current = next.parent
        }
        return false
    }

    /// Tells whether a guest window is key, once the key window settled (moving between two guest windows is no
    /// change).
    func focusMoved() {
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
}
