import AppKit
import Foundation
import Testing

@testable import VMPaneHost

private func tempFolder() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/vp-stub-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func pngIcon() throws -> Data {
    let rep = try #require(
        NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    return try #require(rep.representation(using: .png, properties: [:]))
}

@Test func aStubOpensItsAppThroughVMPaneAndCarriesItsIcon() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vm = UUID()
    let writer = AppStubWriter(folder: folder, vmID: vm)
    let app = try writer.write(id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", name: "Notepad", png: try pngIcon())
    #expect(app.lastPathComponent == "Notepad.app")
    let info = try #require(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
    #expect(info["CFBundleExecutable"] as? String == "open")
    #expect(info["CFBundleIconFile"] as? String == "AppIcon")
    #expect((info["CFBundleIdentifier"] as? String)?.hasPrefix("app.vmpane.guestapp.") == true)
    let script = try String(contentsOf: app.appendingPathComponent("Contents/MacOS/open"), encoding: .utf8)
    #expect(script.contains("vmpane://open?vm=\(vm.uuidString)&app=Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"))
    #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Resources/AppIcon.icns").path))
    #expect(writer.existing().keys.sorted() == ["Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"])
}

@Test func guestNamesAndIdsCannotLeaveTheFolderOrTheScript() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = AppStubWriter(folder: folder, vmID: UUID())
    let app = try writer.write(id: "x' ; rm -rf ~ ; '", name: "../../evil/\u{7}name:", png: Data("not a png".utf8))
    #expect(app.deletingLastPathComponent().path == folder.path)
    #expect(app.lastPathComponent == "evilname.app")
    let script = try String(contentsOf: app.appendingPathComponent("Contents/MacOS/open"), encoding: .utf8)
    // The id is percent-encoded inside one single-quoted word: no quote of its own survives.
    #expect(script.split(separator: "'").count == 3)
    let info = try #require(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
    #expect(info["CFBundleIconFile"] == nil)  // not a PNG: no icon
}

@Test func stubsOfAppsTheGuestNoLongerHasGo() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = AppStubWriter(folder: folder, vmID: UUID())
    try writer.write(id: "a", name: "A", png: nil)
    try writer.write(id: "b", name: "B", png: nil)
    writer.removeAll(except: ["b"])
    #expect(writer.existing().keys.sorted() == ["b"])
    let folderOfVM = AppStubWriter.folder(home: URL(fileURLWithPath: "/Users/t"), vmName: "Win/11")
    #expect(folderOfVM.path == "/Users/t/Applications/VMPane Apps/Win11")
}
