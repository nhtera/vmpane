import AppKit
@preconcurrency import CocoaSpice
import MetalKit
import VMPaneCore
import VMPaneQEMU

/// The Metal view of the guest display; turns keyboard and mouse events into SPICE input (PC scancodes,
/// absolute pointer in guest pixels). A left-button drag that leaves the guest's picture asks the guest what it drags
/// (`dragOut`); files go on as a drag on the Mac, to Finder.
final class SpiceView: MTKView {
    var input: CSInput?
    var dragOut: SpiceDragOut?
    /// This drag's way out: not asked yet, asking the guest, its files ready for the next move, or nothing to do.
    private enum DragOutState {
        case idle, probing, ready([SpiceDragOut.Item]), done
    }
    private var dragOutState = DragOutState.idle
    /// Left presses so far: a probe's answer belongs to the press that asked.
    private var presses = 0
    /// The guest display size and the points-to-guest-pixels factor, set by `SpiceDisplay`.
    var guestSize: CGSize = .zero
    var guestScale: CGFloat = 1
    var onResize: (() -> Void)?
    /// Seamless mode: where a point of this view is in the guest, in guest pixels (the view shows one guest window, not
    /// the whole display centred). Set, pointer events also come while the view's window is not key.
    var guestPointMapper: ((CGPoint) -> CGPoint?)?
    /// Seamless mode: types what a Mac input method composed into the guest as characters (`input.text`). Set, keys
    /// go to the Mac's input method whenever one is selected (Vietnamese Telex, Pinyin), plain layouts stay scancodes.
    /// It calls `done` once the guest typed it: keys that come meanwhile wait (`heldKeys`), so they land after the text.
    var typeText: ((_ text: String, _ erase: Int, _ done: @escaping @MainActor () -> Void) -> Void)?
    /// Typings sent to the guest and not yet done, and the keys held back until they are.
    var typingInFlight = 0
    var heldKeys: [SpiceKeyTranslator.Event] = []
    /// The input method is dropping its composition at our request: what it says meanwhile is not new text.
    var discardingComposition = false
    /// Seamless mode: whether a guest pixel is its window's title bar (asked at each press). Set, a drag from the title
    /// bar moves the Mac window here, at the Mac's pace, and `windowMoved` tells the guest where once it ends.
    var isTitleBar: ((CGPoint) async -> Bool)?
    var windowMoved: (() -> Void)?
    /// A left press while the title-bar question is out (its events kept), or the window being moved.
    var titleBarPress = TitleBarPress.none
    /// Seamless mode: the guest's pointer shape as the Mac's, over this view.
    var hostCursor: NSCursor? {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    override func resetCursorRects() {
        if let hostCursor { addCursorRect(bounds, cursor: hostCursor) } else { super.resetCursorRects() }
    }
    /// Keys whose press the input method took: their release is not the guest's either.
    var keysComposed: Set<UInt16> = []
    /// The key the input method is handling now, and what it did with it.
    var composing: (event: NSEvent, asKey: Bool)?
    /// The input method's text not yet committed, as typed into the guest (replaced there as it changes).
    var markedText = ""
    private var buttons: CSInputButton = []
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    /// Seamless mode: a click on a guest window that is not in front goes to the guest at once, as on Windows.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { guestPointMapper != nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onResize?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onResize?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let active: NSTrackingArea.Options = guestPointMapper == nil ? .activeInKeyWindow : .activeInActiveApp
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, active, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    // MARK: Keyboard

    /// Mac shortcuts (⌘C is Control-C, ⌘ alone is Start) or PC keys (⌘ is the Windows key): `SpiceKeyTranslator`.
    private var keys = SpiceKeyTranslator()
    private var keyUpMonitor: Any?

    /// Whether ⌘ works as on the Mac (true, the default) or is the Windows key and every ⌘-shortcut goes to the guest.
    var macShortcuts: Bool {
        get { keys.macShortcuts }
        set {
            keys.macShortcuts = newValue
            input?.releaseKeys()
        }
    }

    /// Shortcuts that stay with the Mac in Mac-shortcut mode: Quit, Hide, Hide Others, Minimize, Settings.
    private static let macOnly: Set<String> = ["q", "h", "m", ","]

    /// Seamless mode: ⌘W, ⌘Q and ⌘M act on the guest window this view shows (its window, its app, minimized) instead
    /// of the Mac's own: called with "w", "q" or "m"; true when it took the shortcut.
    var windowShortcut: ((String) -> Bool)?

    /// Auto-repeat arrives as more presses, which is what a PC keyboard sends too. With a Mac input method on
    /// (seamless mode), the key goes to it first (`SpiceView+TextInput`).
    override func keyDown(with event: NSEvent) {
        if composeKey(event) { return }
        key(event, pressed: true)
    }

    override func keyUp(with event: NSEvent) {
        if keysComposed.remove(event.keyCode) != nil { return }  // its press went in as text
        key(event, pressed: false)
    }

    /// ⌘- and Control-keys come here before the menus and the window's own handling (⌃Tab moves the key view,
    /// the Edit menu's ⌘C would copy nothing): the guest takes them, but for the Mac's own few.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, input != nil else {
            return super.performKeyEquivalent(with: event)
        }
        commitComposition()  // ⌘A after a word being composed acts on the word too, as in a Mac text field
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if macShortcuts, mods == [.command], let chars = event.charactersIgnoringModifiers?.lowercased(),
            ["w", "q", "m"].contains(chars), windowShortcut?(chars) == true
        {
            keys.commandTaken()  // ⌘'s release then opens no Start menu
            return true
        }
        if macShortcuts, mods.contains(.command), !mods.contains(.control),
            let chars = event.charactersIgnoringModifiers?.lowercased(), Self.macOnly.contains(chars)
        {
            return super.performKeyEquivalent(with: event)
        }
        key(event, pressed: true)
        return true
    }

    /// Modifier keys only report a flags change: pressed if their flag is now set.
    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags? =
            switch event.keyCode {
            case 56, 60: .shift
            case 59, 62: .control
            case 58, 61: .option
            case 55, 54: .command
            case 57: .capsLock
            default: nil
            }
        guard let flag else { return }
        if flag == .capsLock {  // one event per toggle: a full press
            key(event, pressed: true)
            key(event, pressed: false)
        } else {
            key(event, pressed: event.modifierFlags.contains(flag))
        }
    }

    func key(_ event: NSEvent, pressed: Bool) {
        guard let input else { return }
        if KeyNames.hidUsage(forMacKeyCode: event.keyCode) == 0x48 {  // Pause has its own sequence
            input.sendPause(pressed ? .press : .release)
            return
        }
        if pressed, event.type == .keyDown {
            let flags = event.modifierFlags
            send(
                keys.sync(
                    command: flags.contains(.command), shift: flags.contains(.shift), control: flags.contains(.control),
                    option: flags.contains(.option)))
        }
        send(keys.key(macKeyCode: event.keyCode, pressed: pressed))
    }

    private func send(_ events: [SpiceKeyTranslator.Event]) {
        guard let input else { return }
        guard typingInFlight == 0 else { return heldKeys.append(contentsOf: events) }
        for event in events {
            switch event {
            case .press(let code): input.send(.press, code: Int32(code))
            case .release(let code): input.send(.release, code: Int32(code))
            }
        }
    }

    /// AppKit sends no key-up for a key released while ⌘ is down (⌘C's C would stay down in the guest): a monitor
    /// sees it before AppKit drops it. A second release of a key already up is nothing to `CSInput`.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        keyUpMonitor = nil
        guard window != nil else { return }
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            if let self, event.modifierFlags.contains(.command), event.window === self.window,
                self.window?.firstResponder === self
            {
                self.key(event, pressed: false)
            }
            return event
        }
    }

    /// The window became key: the guest's Caps Lock follows the Mac's (it may have changed in another app).
    func focusGained() {
        guard let input else { return }
        let caps = NSEvent.modifierFlags.contains(.capsLock)
        var locks = input.keyLock
        guard locks.contains(.caps) != caps else { return }
        if caps { locks.insert(.caps) } else { locks.remove(.caps) }
        input.keyLock = locks
    }

    /// The window is no longer key (⌘-Tab, a click in another app): the keys held now are released in other apps,
    /// so nothing stays down in the guest, and a ⌘ that went down here is no Start press.
    func focusLost() {
        commitComposition()
        keys.reset()
        input?.releaseKeys()
    }

    override func resignFirstResponder() -> Bool {
        focusLost()
        return super.resignFirstResponder()
    }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) { pointer(event) }
    override func mouseDragged(with event: NSEvent) {
        if titleBarDragged(event) { return }
        pointer(event)
        dragLeaving(event)
    }
    override func rightMouseDragged(with event: NSEvent) { pointer(event) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event) }
    override func mouseDown(with event: NSEvent) {
        commitComposition()  // a click ends a word being composed, as in a Mac text field
        if titleBarPressed(event) { return }
        leftDown(event)
    }

    func leftDown(_ event: NSEvent) {
        dragOutState = .idle
        presses += 1
        button(.left, event, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        if titleBarReleased(event) { return }
        leftUp(event)
    }

    func leftUp(_ event: NSEvent) {
        dragOutState = .idle
        button(.left, event, pressed: false)
    }
    override func rightMouseDown(with event: NSEvent) { button(.right, event, pressed: true) }
    override func rightMouseUp(with event: NSEvent) { button(.right, event, pressed: false) }
    override func otherMouseDown(with event: NSEvent) { button(.middle, event, pressed: true) }
    override func otherMouseUp(with event: NSEvent) { button(.middle, event, pressed: false) }

    override func scrollWheel(with event: NSEvent) {
        guard let input, event.scrollingDeltaY != 0 else { return }
        input.sendMouseScroll(.smooth, buttonMask: buttons, dy: -event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 10 : 1))
    }

    private func button(_ button: CSInputButton, _ event: NSEvent, pressed: Bool) {
        pointer(event)
        if pressed { send(keys.click()) }  // ⌘-click is Control-click
        if pressed { buttons.insert(button) } else { buttons.remove(button) }
        input?.sendMouseButton(button, mask: buttons, pressed: pressed)
    }

    /// The pointer in guest pixels (the display is drawn scaled and centred in the view).
    private func pointer(_ event: NSEvent) {
        guard let input, let point = guestPoint(event) else { return }
        input.sendMousePosition(buttons, absolutePoint: point)
    }

    /// Where `event` is in the guest's picture, in guest pixels; nil outside it.
    private func guestPoint(_ event: NSEvent) -> CGPoint? {
        if let guestPointMapper { return guestPointMapper(convert(event.locationInWindow, from: nil)) }
        guard guestSize.width > 0, guestScale > 0 else { return nil }
        let local = convert(event.locationInWindow, from: nil)
        let drawn = CGSize(width: guestSize.width * guestScale, height: guestSize.height * guestScale)
        let originX = (bounds.width - drawn.width) / 2, originY = (bounds.height - drawn.height) / 2
        let x = (local.x - originX) / guestScale, y = (bounds.height - local.y - originY) / guestScale
        guard x >= 0, y >= 0, x < guestSize.width, y < guestSize.height else { return nil }
        return CGPoint(x: x, y: y)
    }

    // MARK: Dragging out

    /// A left drag out of the view: the guest is asked once what it drags. When that is files, the guest's button
    /// goes up at once (its drag ends on the probe's window, which refuses it: nothing can drop in the guest later),
    /// and the next move starts the Mac's drag (AppKit starts one only from a drag event).
    private func dragLeaving(_ event: NSEvent) {
        switch dragOutState {
        case .idle:
            guard let dragOut, buttons == [.left], !bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            dragOutState = .probing
            let press = presses
            Task { @MainActor [weak self] in
                let items = await dragOut.probe()
                // An answer for an earlier press, or after this one ended, starts nothing.
                guard let self, press == presses, case .probing = dragOutState else { return }
                guard !items.isEmpty, buttons == [.left] else {
                    dragOutState = .done
                    return
                }
                buttons.remove(.left)
                input?.sendMouseButton(.left, mask: buttons, pressed: false)
                dragOutState = .ready(items)
            }
        case .ready(let items):
            dragOutState = .done
            beginDragOut(items, event)
        case .probing, .done:
            break
        }
    }

    private func beginDragOut(_ items: [SpiceDragOut.Item], _ event: NSEvent) {
        guard let dragOut else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dragged = items.enumerated().map { index, item in
            let dragging = NSDraggingItem(pasteboardWriter: GuestFilePromise(item, copy: dragOut.copy).provider())
            let offset = CGFloat(index) * 6
            let frame = NSRect(x: point.x - 24 + offset, y: point.y - 24 - offset, width: 48, height: 48)
            dragging.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(for: item.type))
            return dragging
        }
        beginDraggingSession(with: dragged, event: event, source: self)
    }
}

extension SpiceView: NSDraggingSource {
    /// A copy, outside VMPane only (dropped back on the VM's own window, nothing happens).
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}
