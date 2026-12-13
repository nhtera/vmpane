import Foundation

/// The text a Mac input method is composing, as the guest shows it while it forms (seamless mode): each change is
/// typed as the fewest backspaces and characters that turn what the guest shows into the new text.
public enum ComposedText {
    /// The text as it is typed into the guest: precomposed (`ê`, not `e` and a combining circumflex), so one
    /// backspace takes back one character in any Windows text box.
    public static func typed(_ text: String) -> String { text.precomposedStringWithCanonicalMapping }

    /// From `shown` (what the guest shows, `typed`) to `text`: how many characters to erase from its end, then what to
    /// type. Characters are Unicode scalars: one backspace erases one in Windows' text boxes.
    public static func edit(from shown: String, to text: String) -> (erase: Int, type: String) {
        let old = Array(shown.unicodeScalars)
        let new = Array(typed(text).unicodeScalars)
        var common = 0
        while common < old.count, common < new.count, old[common] == new[common] { common += 1 }
        var rest = String.UnicodeScalarView()
        rest.append(contentsOf: new[common...])
        return (old.count - common, String(rest))
    }
}
