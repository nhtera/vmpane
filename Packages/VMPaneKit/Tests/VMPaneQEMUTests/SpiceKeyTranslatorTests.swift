import Testing

@testable import VMPaneQEMU

private let leftCommand: UInt16 = 55, rightCommand: UInt16 = 54, keyC: UInt16 = 8, shift: UInt16 = 56
private let ctrl = SpiceKeyTranslator.control, win = SpiceKeyTranslator.windows
private let cCode = 0x2E, shiftCode = 0x2A

@Test func commandWithAKeyIsControl() {
    var keys = SpiceKeyTranslator()
    #expect(keys.key(macKeyCode: leftCommand, pressed: true) == [])  // nothing until a key says what ⌘ is
    #expect(keys.key(macKeyCode: keyC, pressed: true) == [.press(ctrl), .press(cCode)])
    #expect(keys.key(macKeyCode: keyC, pressed: false) == [.release(cCode)])
    #expect(keys.key(macKeyCode: keyC, pressed: true) == [.press(cCode)])  // ⌘C again: Control is still down
    #expect(keys.key(macKeyCode: keyC, pressed: false) == [.release(cCode)])
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [.release(ctrl)])  // and no Start menu
}

@Test func commandAloneIsTheWindowsKey() {
    var keys = SpiceKeyTranslator()
    #expect(keys.key(macKeyCode: rightCommand, pressed: true) == [])
    #expect(keys.key(macKeyCode: rightCommand, pressed: false) == [.press(win), .release(win)])
    // Both ⌘ keys: one tap, when the last goes up.
    #expect(keys.key(macKeyCode: leftCommand, pressed: true) == [])
    #expect(keys.key(macKeyCode: rightCommand, pressed: true) == [])
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [])
    #expect(keys.key(macKeyCode: rightCommand, pressed: false) == [.press(win), .release(win)])
}

@Test func commandShiftKeepsShift() {
    var keys = SpiceKeyTranslator()
    #expect(keys.key(macKeyCode: shift, pressed: true) == [.press(shiftCode)])
    _ = keys.key(macKeyCode: leftCommand, pressed: true)
    #expect(keys.key(macKeyCode: 6, pressed: true) == [.press(ctrl), .press(0x2C)])  // ⇧⌘Z: Control-Shift-Z
    #expect(keys.key(macKeyCode: shift, pressed: false) == [.release(shiftCode)])
}

@Test func commandClickIsControlClick() {
    var keys = SpiceKeyTranslator()
    #expect(keys.click() == [])  // a plain click
    _ = keys.key(macKeyCode: leftCommand, pressed: true)
    #expect(keys.click() == [.press(ctrl)])
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [.release(ctrl)])
}

@Test func focusLossForgetsCommand() {
    var keys = SpiceKeyTranslator()
    _ = keys.key(macKeyCode: leftCommand, pressed: true)  // ⌘-Tab to another app
    keys.reset()
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [])  // no Start menu on the way back
    #expect(keys.key(macKeyCode: keyC, pressed: true) == [.press(cCode)])  // and no Control left over
}

@Test func pcKeysMakeCommandTheWindowsKey() {
    var keys = SpiceKeyTranslator()
    keys.macShortcuts = false
    #expect(keys.key(macKeyCode: leftCommand, pressed: true) == [.press(win)])
    #expect(keys.key(macKeyCode: keyC, pressed: true) == [.press(cCode)])
    #expect(keys.click() == [])
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [.release(win)])
    #expect(keys.key(macKeyCode: 63, pressed: true) == [])  // Fn has no scancode
}

/// Seamless mode's ⌘W is the Mac's: the ⌘ that came with it opens no Start menu when it goes up.
@Test func aCommandShortcutTheMacTookIsNoWindowsKey() {
    var keys = SpiceKeyTranslator()
    #expect(keys.key(macKeyCode: leftCommand, pressed: true) == [])
    keys.commandTaken()
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [])
    // Without a ⌘ held, it changes nothing.
    keys.commandTaken()
    #expect(keys.key(macKeyCode: leftCommand, pressed: true) == [])
    #expect(keys.key(macKeyCode: leftCommand, pressed: false) == [.press(win), .release(win)])
}

/// A modifier held before VMPane had the keyboard (⌘ through ⌘-Tab, Shift over a click) comes with the next key.
@Test func modifiersTheKeyComesWithAreSentWhenTheGuestMissedThem() throws {
    var keys = SpiceKeyTranslator()
    let control = SpiceKeyTranslator.control
    // ⌘W with the ⌘ press never seen: Control goes down before the W, and up with ⌘ (no Start menu).
    #expect(keys.sync(command: true, shift: false, control: false, option: false).isEmpty)
    let wKey = try #require(SpiceKeyMap.scancode(forMacKeyCode: 13))
    #expect(keys.key(macKeyCode: 13, pressed: true) == [.press(control), .press(wKey)])
    #expect(keys.sync(command: false, shift: false, control: false, option: false) == [.release(control)])
    // Shift-1 with the Shift press never seen: Shift first; once Shift is up, it is released.
    let shift = try #require(SpiceKeyMap.scancode(forMacKeyCode: 56))
    #expect(keys.sync(command: false, shift: true, control: false, option: false) == [.press(shift)])
    #expect(keys.sync(command: false, shift: true, control: false, option: false).isEmpty)  // already down
    #expect(keys.sync(command: false, shift: false, control: false, option: false) == [.release(shift)])
    // Modifiers the guest was told about are left alone.
    _ = keys.key(macKeyCode: 60, pressed: true)
    #expect(keys.sync(command: false, shift: true, control: false, option: false).isEmpty)
}

/// With PC keys a missed ⌘ is the Windows key, held like any modifier.
@Test func withPCKeysAMissedCommandIsTheWindowsKey() throws {
    var keys = SpiceKeyTranslator()
    keys.macShortcuts = false
    let windows = try #require(SpiceKeyMap.scancode(forMacKeyCode: 55))
    #expect(keys.sync(command: true, shift: false, control: false, option: false) == [.press(windows)])
    #expect(keys.sync(command: false, shift: false, control: false, option: false) == [.release(windows)])
}
