import Testing

@testable import VMPaneUI

/// `ui.pcKeysApps` as typed in Settings: file names by commas or spaces, lowercase, each once.
@Test func programListReadsNamesByCommaOrSpace() throws {
    let list = ProgramList()
    #expect(try list.parseStrategy.parse("mstsc.exe, Game.EXE  vlc.exe,,mstsc.exe") == ["mstsc.exe", "game.exe", "vlc.exe"])
    #expect(try list.parseStrategy.parse("  ") == [])
    #expect(list.format(["mstsc.exe", "game.exe"]) == "mstsc.exe, game.exe")
}
