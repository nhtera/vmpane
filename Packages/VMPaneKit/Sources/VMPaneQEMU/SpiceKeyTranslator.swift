/// The person's Mac keys as a Windows guest takes them: PC scancodes (`SpiceKeyMap`), with the Command keys made to
/// work as they do on the Mac.
///
/// Mac shortcuts (the default): ⌘ with another key is Control (⌘C copies, ⌘V pastes, ⌘Z undoes), and ⌘ pressed and
/// released alone is the Windows key (it opens Start). Nothing reaches the guest when ⌘ goes down: until a key
/// follows, it cannot tell which of the two it is. PC keys (`macShortcuts` false): ⌘ is the Windows key, as a PC
/// keyboard has it (⌘R is Win+R).
///
/// The Control it sends is the right one, so a held physical Control (left or right) and this one never release
/// each other.
public struct SpiceKeyTranslator: Sendable {
    public enum Event: Equatable, Sendable {
        case press(Int)
        case release(Int)
    }

    /// macOS key codes of left and right Command.
    static let commandKeys: Set<UInt16> = [55, 54]
    /// Right Control (E0 1D) and left Windows (E0 5B).
    static let control = SpiceKeyMap.extended | 0x1D
    static let windows = SpiceKeyMap.extended | 0x5B

    public var macShortcuts = true {
        didSet { reset() }
    }
    private var commandsDown: Set<UInt16> = []
    /// Control went down for a shortcut and stays down until the last ⌘ goes up.
    private var controlDown = false
    /// A key or click came with this ⌘ press: its release is no Windows key.
    private var commandUsed = false
    /// Shift, Control and Option keys (Mac key codes) the guest holds down, as sent.
    private var modifiersDown: Set<UInt16> = []
    /// macOS key codes of left and right Shift, Control and Option, by the modifier they are.
    static let shiftKeys: Set<UInt16> = [56, 60]
    static let controlKeys: Set<UInt16> = [59, 62]
    static let optionKeys: Set<UInt16> = [58, 61]

    public init() {}

    /// The guest's events for a press or release of the Mac key `code` (none for keys without a scancode, Fn).
    public mutating func key(macKeyCode code: UInt16, pressed: Bool) -> [Event] {
        guard let scancode = SpiceKeyMap.scancode(forMacKeyCode: code) else { return [] }
        let tracked = Self.shiftKeys.union(Self.controlKeys).union(Self.optionKeys).union(macShortcuts ? [] : Self.commandKeys)
        if tracked.contains(code) {
            if pressed { modifiersDown.insert(code) } else { modifiersDown.remove(code) }
        }
        guard macShortcuts else { return [pressed ? .press(scancode) : .release(scancode)] }
        if Self.commandKeys.contains(code) { return command(code, pressed: pressed) }
        guard pressed else { return [.release(scancode)] }
        return shortcutControl() + [.press(scancode)]
    }

    /// Before a key goes down: the modifiers the key comes with, as the Mac has them (`NSEvent.modifierFlags`), where
    /// they differ from what the guest was told. A modifier pressed while another app or window had the keyboard
    /// (⌘ held through ⌘-Tab into VMPane, Shift held over a click) never came here as its own key: without this, ⌘W
    /// would type a w and Shift-1 a 1.
    public mutating func sync(command: Bool, shift: Bool, control: Bool, option: Bool) -> [Event] {
        var events: [Event] = []
        var modifiers = [(shift, Self.shiftKeys, UInt16(56)), (control, Self.controlKeys, 59), (option, Self.optionKeys, 58)]
        if !macShortcuts {
            modifiers.append((command, Self.commandKeys, 55))  // the Windows key, as any modifier
        } else if command, commandsDown.isEmpty {
            commandsDown.insert(55)
            commandUsed = true  // held since before: its release opens no Start menu
        } else if !command, !commandsDown.isEmpty {
            for code in commandsDown.sorted() { events += self.command(code, pressed: false) }
        }
        for (wanted, codes, left) in modifiers {
            let held = modifiersDown.intersection(codes)
            if wanted, held.isEmpty {
                events += key(macKeyCode: left, pressed: true)
            } else if !wanted, !held.isEmpty {
                for code in held.sorted() { events += key(macKeyCode: code, pressed: false) }
            }
        }
        return events
    }

    /// Before a mouse button goes down: with ⌘ held it is a Control-click (Windows' add-to-selection).
    public mutating func click() -> [Event] {
        guard macShortcuts else { return [] }
        return shortcutControl()
    }

    /// The Mac took a ⌘-shortcut itself (seamless mode's ⌘W): the ⌘ held now is no Windows key on its release.
    public mutating func commandTaken() {
        if !commandsDown.isEmpty { commandUsed = true }
    }

    /// Forgets the held ⌘ (focus left the guest: its release may never come here). Keys the guest holds are
    /// released by the caller.
    public mutating func reset() {
        commandsDown = []
        modifiersDown = []
        controlDown = false
        commandUsed = false
    }

    private mutating func command(_ code: UInt16, pressed: Bool) -> [Event] {
        if pressed {
            if commandsDown.isEmpty { commandUsed = false }
            commandsDown.insert(code)
            return []
        }
        // A release without its press (⌘ went down in another app) is nothing.
        guard commandsDown.remove(code) != nil, commandsDown.isEmpty else { return [] }
        if controlDown {
            controlDown = false
            return [.release(Self.control)]
        }
        return commandUsed ? [] : [.press(Self.windows), .release(Self.windows)]
    }

    private mutating func shortcutControl() -> [Event] {
        guard !commandsDown.isEmpty else { return [] }
        commandUsed = true
        guard !controlDown else { return [] }
        controlDown = true
        return [.press(Self.control)]
    }
}
