import AppKit
import VMPaneQEMU
import os

private let imeLog = Logger(subsystem: "app.vmpane.mac.vm", category: "ime")

/// Mac input methods in seamless mode: with one selected (a layout that is not a plain `com.apple.keylayout.*`), a key
/// goes to it first. What it commits reaches the guest as characters through the agent (`typeText`, `input.text`),
/// whatever the guest's own keyboard layout; keys it hands back (arrows, Return, Delete, shortcuts) go to the guest as
/// scancodes, as without it. With `showsComposing`, what it is still composing is typed too, as it changes (only the
/// difference: the backspaces and characters that turn what the guest shows into the new text, `ComposedText`).
extension SpiceView: @preconcurrency NSTextInputClient {
    /// Whether the key went to the input method (true: nothing more to do with its press).
    func composeKey(_ event: NSEvent) -> Bool {
        guard typeText != nil, Self.inputMethodSelected(inputContext), let context = inputContext else { return false }
        composing = (event, false)
        defer { composing = nil }
        guard context.handleEvent(event) else { return false }
        if composing?.asKey != true { keysComposed.insert(event.keyCode) }
        return true
    }

    /// An input method, not a plain keyboard layout, is selected.
    static func inputMethodSelected(_ context: NSTextInputContext?) -> Bool {
        guard let source = context?.selectedKeyboardInputSource else { return false }
        return !source.hasPrefix("com.apple.keylayout.")
    }

    /// Whether composing text is typed into the guest as it forms (`VMPANE_SEAMLESS_COMPOSE=1`). Off: in a live test
    /// (2026-12-14) Windows lost or garbled characters typed in quick bursts after backspaces, in Notepad and in a
    /// plain text box alike, with the same keys sent from inside Windows; only what the input method commits is typed.
    static let showsComposing = ProcessInfo.processInfo.environment["VMPANE_SEAMLESS_COMPOSE"] == "1"

    func insertText(_ string: Any, replacementRange: NSRange) {
        imeLog.debug("insert, \(self.markedText.count) composing")
        guard !discardingComposition else { return }
        replaceComposed(with: (string as? NSAttributedString)?.string ?? (string as? String) ?? "")
        markedText = ""
    }

    /// Turns what the guest shows of the composing text into `text`.
    private func replaceComposed(with text: String) {
        let edit = ComposedText.edit(from: Self.showsComposing ? markedText : "", to: text)
        guard edit.erase > 0 || !edit.type.isEmpty else { return }
        type(edit.type, erasing: edit.erase)
    }

    /// Types `text` into the guest; keys pressed meanwhile go after it.
    func type(_ text: String, erasing erase: Int = 0) {
        guard let typeText else { return }
        typingInFlight += 1
        typeText(text, erase) { [weak self] in self?.typed() }
    }

    private func typed() {
        typingInFlight = max(0, typingInFlight - 1)
        guard typingInFlight == 0, let input, !heldKeys.isEmpty else { return }
        let held = heldKeys
        heldKeys = []
        for event in held {
            switch event {
            case .press(let code): input.send(.press, code: Int32(code))
            case .release(let code): input.send(.release, code: Int32(code))
            }
        }
    }

    /// Ends a word the input method is still composing (a shortcut, a click, the window losing the keyboard): the
    /// guest gets it as typed, as a Mac text field keeps it, and the input method starts afresh.
    func commitComposition() {
        guard !markedText.isEmpty else { return }
        let text = markedText
        markedText = ""
        discardingComposition = true
        inputContext?.discardMarkedText()
        discardingComposition = false
        if !Self.showsComposing { type(text) }  // shown as composed, it is in the guest already
    }

    /// A key the input method does not turn into text (arrows, Return, Delete): the guest gets the key itself.
    override func doCommand(by selector: Selector) {
        guard let event = composing?.event else { return }
        composing?.asKey = true
        key(event, pressed: true)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        imeLog.debug("mark, \(self.markedText.count) composing")
        guard !discardingComposition else { return }
        let text = ComposedText.typed((string as? NSAttributedString)?.string ?? (string as? String) ?? "")
        guard text != markedText else { return }
        if Self.showsComposing { replaceComposed(with: text) }
        markedText = text
    }

    /// The composing text stays as typed: it is the guest's now.
    func unmarkText() {
        imeLog.debug("unmark")
        markedText = ""
    }

    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: markedText.utf16.count)
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// Where the input method's candidate window goes: the guest's caret is not known here, so the view's lower left.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(NSRect(x: 0, y: 0, width: 1, height: 20), to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}
