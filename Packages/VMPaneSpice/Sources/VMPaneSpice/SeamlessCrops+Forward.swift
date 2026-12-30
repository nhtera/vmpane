import AppKit

/// One Mac process per Windows app: the input of a window shown by another process comes here, as the event it was
/// there, and goes on through that window's crop view as if the crop had it (its keyboard and pointer handling, ⌘
/// shortcuts, typing). The crop windows stay, unseen, as that machinery.
extension SeamlessCrops {
    /// Whether the crop windows are hidden (another process shows the windows).
    public var cropsHidden: Bool {
        get { hidesCrops }
        set {
            hidesCrops = newValue
            for crop in crops.values { hide(crop) }
        }
    }

    func hide(_ crop: Crop) {
        crop.window.alphaValue = hidesCrops ? 0 : 1
        crop.window.ignoresMouseEvents = hidesCrops
        crop.window.hasShadow = !hidesCrops
    }

    /// An event of guest window `id`'s Mac window in its app's process: `type` (`NSEvent.EventType`), the location
    /// in the window (points, origin bottom left), modifier flags, and per type the key (keyCode, characters,
    /// repeat), the clicks or the scroll deltas.
    public func forward(_ id: UInt64, _ event: [String: Any]) {
        guard let crop = crops[id], let raw = event["type"] as? Int, let type = NSEvent.EventType(rawValue: UInt(raw)) else { return }
        let view = crop.view
        if crop.window.firstResponder !== view { crop.window.makeFirstResponder(view) }
        let location = NSPoint(x: event["x"] as? Double ?? 0, y: event["y"] as? Double ?? 0)
        let flags = NSEvent.ModifierFlags(rawValue: UInt(event["flags"] as? Int ?? 0))
        let number = crop.window.windowNumber
        let time = ProcessInfo.processInfo.systemUptime
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved:
            guard
                let synthetic = NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: flags, timestamp: time, windowNumber: number, context: nil,
                    eventNumber: 0, clickCount: event["clicks"] as? Int ?? 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return }
            Self.mouse(synthetic, to: view)
        case .scrollWheel:
            let dy = Int32((event["dy"] as? Double ?? 0).rounded())
            let dx = Int32((event["dx"] as? Double ?? 0).rounded())
            guard
                let cgEvent = CGEvent(
                    scrollWheelEvent2Source: nil, units: (event["precise"] as? Bool ?? false) ? .pixel : .line, wheelCount: 2,
                    wheel1: dy, wheel2: dx, wheel3: 0),
                let synthetic = NSEvent(cgEvent: cgEvent)
            else { return }
            view.scrollWheel(with: synthetic)
        case .keyDown, .keyUp:
            guard
                let synthetic = NSEvent.keyEvent(
                    with: type, location: location, modifierFlags: flags, timestamp: time, windowNumber: number, context: nil,
                    characters: event["chars"] as? String ?? "", charactersIgnoringModifiers: event["bare"] as? String ?? "",
                    isARepeat: event["repeat"] as? Bool ?? false, keyCode: UInt16(event["keyCode"] as? Int ?? 0))
            else { return }
            if type == .keyUp {
                view.keyUp(with: synthetic)
            } else if flags.contains(.command) || flags.contains(.control) {
                _ = view.performKeyEquivalent(with: synthetic)
            } else {
                view.key(synthetic, pressed: true)
            }
        case .flagsChanged:
            guard
                let cgEvent = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(event["keyCode"] as? Int ?? 0), keyDown: true)
            else { return }
            cgEvent.type = .flagsChanged
            cgEvent.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            if let synthetic = NSEvent(cgEvent: cgEvent) { view.flagsChanged(with: synthetic) }
        default:
            break
        }
    }

    /// A mouse event to the crop view's handler of its type.
    static func mouse(_ event: NSEvent, to view: SpiceView) {
        switch event.type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .rightMouseDown: view.rightMouseDown(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        case .rightMouseDragged: view.rightMouseDragged(with: event)
        case .otherMouseDown: view.otherMouseDown(with: event)
        case .otherMouseUp: view.otherMouseUp(with: event)
        case .otherMouseDragged: view.otherMouseDragged(with: event)
        default: view.mouseMoved(with: event)
        }
    }

    /// Text an input method committed in guest window `id`'s Mac window in its app's process: typed into the guest.
    public func forwardText(_ id: UInt64, _ text: String) {
        crops[id]?.view.type(text)
    }

    /// Guest window `id`'s Mac window became key in its app's process (nil: no guest window is key now): the guest
    /// gives it the keyboard, and clipboard sharing follows.
    public func forwardKey(_ id: UInt64?) {
        if focused != (id != nil) {
            focused = id != nil
            onFocus?(focused)
        }
        guard let id, foreground != id else { return }
        foreground = id
        onActivate?(id)
    }
}
