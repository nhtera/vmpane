import Testing

@testable import VMPaneQEMU

@Test func aComposedWordChangesByItsDifferenceOnly() {
    // Telex: t, ti, tie, tiê, tiên.
    #expect(ComposedText.edit(from: "", to: "t") == (0, "t"))
    #expect(ComposedText.edit(from: "tie", to: "tiê") == (1, "ê"))
    #expect(ComposedText.edit(from: "tiê", to: "tiên") == (0, "n"))
    // A tone mark that lands mid-word: from the changed letter on.
    #expect(ComposedText.edit(from: "tiên", to: "tiến") == (2, "ến"))
    // Erased back to nothing, and unchanged.
    #expect(ComposedText.edit(from: "ab", to: "") == (2, ""))
    #expect(ComposedText.edit(from: "ab", to: "ab") == (0, ""))
}

@Test func composedTextIsTypedPrecomposed() {
    // e + combining circumflex + combining acute: one character typed, one backspace to take it back.
    let decomposed = "e\u{0302}\u{0301}"
    #expect(ComposedText.typed(decomposed) == "\u{1EBF}")
    #expect(ComposedText.edit(from: "", to: decomposed) == (0, "\u{1EBF}"))
    #expect(ComposedText.edit(from: "\u{1EBF}", to: "e\u{0302}") == (1, "\u{00EA}"))
    // Characters beyond the BMP count once.
    #expect(ComposedText.edit(from: "a😀", to: "a") == (1, ""))
}
