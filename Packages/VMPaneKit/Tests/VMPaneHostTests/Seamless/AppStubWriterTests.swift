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
    #expect(info["CFBundleIconFile"] as? String == "applet")
    #expect((info["CFBundleIdentifier"] as? String)?.hasPrefix("app.vmpane.guestapp.") == true)
    #expect(info["CFBundleDocumentTypes"] != nil)
    let script = AppStubWriter.script(url: try #require(writer.url(for: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App")))
    #expect(script.contains("vmpane://open?vm=\(vm.uuidString)&app=Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"))
    #expect(script.contains("on open theFiles"))
    #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Resources/applet.icns").path))
    // Signed (ad hoc) after its Info.plist became ours.
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    check.arguments = ["--verify", app.path]
    try check.run()
    check.waitUntilExit()
    #expect(check.terminationStatus == 0)
    #expect(writer.existing().keys.sorted() == ["Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"])
}

@Test func guestNamesAndIdsCannotLeaveTheFolderOrTheScript() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = AppStubWriter(folder: folder, vmID: UUID())
    let hostile = "x\" & (do shell script \"rm -rf ~\") & \"\\"
    let app = try writer.write(id: hostile, name: "../../evil/\u{7}name:", png: Data("not a png".utf8))
    #expect(app.deletingLastPathComponent().path == folder.path)
    #expect(app.lastPathComponent == "evilname.app")
    // The id is percent-encoded: no quote or backslash of its own reaches the script.
    let script = AppStubWriter.script(url: try #require(writer.url(for: hostile)))
    #expect(!script.contains("rm -rf ~"))
    let plain = AppStubWriter.script(url: try #require(writer.url(for: "plain")))
    #expect(script.components(separatedBy: "\"").count == plain.components(separatedBy: "\"").count)  // only its own quotes
    let info = try #require(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
    #expect(info["CFBundleIconFile"] as? String != "applet")  // not a PNG: the applet keeps its own icon
}

@Test func stubsOfAppsTheGuestNoLongerHasGo() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = AppStubWriter(folder: folder, vmID: UUID())
    try writer.write(id: "a", name: "A", png: nil)
    try writer.write(id: "b", name: "B", png: nil)
    #expect(writer.apps().map(\.name) == ["A", "B"])
    writer.removeAll(except: ["b"])
    #expect(writer.existing().keys.sorted() == ["b"])
    let folderOfVM = AppStubWriter.folder(home: URL(fileURLWithPath: "/Users/t"), vmName: "Win/11", vmID: UUID())
    #expect(folderOfVM.path == "/Users/t/Applications/VMPane Apps/Win11")
}

/// Two VMs with the same name: the second gets a folder named with its short id, keeps it, and neither lists or
/// removes the other's stubs.
@Test func twoVMsOfOneNameKeepTheirStubsApart() throws {
    let home = try tempFolder()
    defer { try? FileManager.default.removeItem(at: home) }
    let (first, second) = (UUID(), UUID())
    let firstFolder = AppStubWriter.folder(home: home, vmName: "Windows 11", vmID: first)
    #expect(firstFolder.lastPathComponent == "Windows 11")
    try AppStubWriter(folder: firstFolder, vmID: first).write(id: "Notepad", name: "Notepad", png: nil)

    let secondFolder = AppStubWriter.folder(home: home, vmName: "Windows 11", vmID: second)
    #expect(secondFolder.lastPathComponent == "Windows 11 (\(second.uuidString.prefix(8).lowercased()))")
    let secondWriter = AppStubWriter(folder: secondFolder, vmID: second)
    try secondWriter.write(id: "Paint", name: "Paint", png: nil)
    #expect(AppStubWriter.folder(home: home, vmName: "Windows 11", vmID: first) == firstFolder)
    #expect(AppStubWriter.folder(home: home, vmName: "Windows 11", vmID: second) == secondFolder)

    // A stub of the other VM in this VM's folder is neither listed nor removed.
    let stray = AppStubWriter(folder: secondFolder, vmID: first)
    try stray.write(id: "Notepad", name: "Notepad", png: nil)
    secondWriter.removeAll(except: [])
    #expect(secondWriter.existing().isEmpty)
    #expect(stray.existing().keys.sorted() == ["Notepad"])
}

/// With the app host known, a stub is a copy of it that knows its link (it shows its app's windows itself, and opens
/// its app when the person opens it); without it, stubs stay AppleScript applets.
@Test func withTheAppHostAStubIsACopyOfIt() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let template = folder.appendingPathComponent("Template/VMPaneAppHost.app", isDirectory: true)
    try FileManager.default.createDirectory(at: template.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: template.appendingPathComponent("Contents/MacOS/VMPaneAppHost").path)
    let plist: NSDictionary = ["CFBundleExecutable": "VMPaneAppHost", "CFBundlePackageType": "APPL", "CFBundleName": "Windows App"]
    plist.write(to: template.appendingPathComponent("Contents/Info.plist"), atomically: true)
    let vm = UUID()
    var writer = AppStubWriter(folder: folder.appendingPathComponent("Apps", isDirectory: true), vmID: vm)
    writer.template = template
    let app = try writer.write(id: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App", name: "Calculator", png: try pngIcon())
    #expect(AppStubWriter.isHost(app))
    let info = try #require(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
    #expect(info["CFBundleExecutable"] as? String == "VMPaneAppHost")
    #expect(info["CFBundleDisplayName"] as? String == "Calculator")
    #expect(info["VMPaneGuestAppURL"] as? String == "vmpane://open?vm=\(vm.uuidString)&app=Microsoft.WindowsCalculator_8wekyb3d8bbwe!App")
    #expect(writer.stubs().first?.url?.resolvingSymlinksInPath() == app.resolvingSymlinksInPath())
}
