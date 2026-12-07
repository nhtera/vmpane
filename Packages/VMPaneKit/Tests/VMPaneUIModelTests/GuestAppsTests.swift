import Foundation
import Testing
import VMPaneControl
import VMPaneCore

@testable import VMPaneUI

/// vmpane://open from a Windows app's Mac app: a running VM launches it at once; an unknown VM is an error.
@Test @MainActor func aWindowsAppOpensInItsRunningVM() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let bundle = try fixture.ops.create(name: "Win", os: .windows, diskGiB: 64)
    let id = try ConfigStore.load(bundle).id
    links.run(id, in: .running)
    await fixture.store.reload()
    #expect(await eventually { fixture.store.row(id)?.isRunning == true })
    await fixture.store.openGuestApp(vm: id, app: "Microsoft.Paint_8wekyb3d8bbwe!App")
    #expect(links.methods == [ControlMethod.vmAppsLaunch.rawValue])
    #expect(links.calls.last?.params == ["id": "Microsoft.Paint_8wekyb3d8bbwe!App"])

    await fixture.store.openGuestApp(vm: UUID(), app: "x")
    #expect(fixture.store.lastError?.contains("no longer in VMPane") == true)
}

/// A stopped VM starts in the background first.
@Test @MainActor func aWindowsAppStartsItsStoppedVMFirst() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let bundle = try fixture.ops.create(name: "Win", os: .windows, diskGiB: 64)
    let id = try ConfigStore.load(bundle).id
    links.run(id, in: .stopped)
    await fixture.store.reload()
    #expect(await eventually { fixture.store.row(id)?.state == .stopped })
    await fixture.store.openGuestApp(vm: id, app: "Microsoft.Paint_8wekyb3d8bbwe!App")
    #expect(links.methods == [ControlMethod.vmStart.rawValue, ControlMethod.vmAppsLaunch.rawValue])
    #expect(links.calls.first?.params == ["headless": true])
}

/// Finder's files reach VMPane as a list the stub left, named by a token: read once, fresh and existing paths only.
@Test func handedOffFilesAreReadOnceAndOnlyAsAbsoluteExistingPaths() throws {
    let folder = URL(fileURLWithPath: "/tmp/vp-handoff-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let doc = folder.appendingPathComponent("report.docx")
    try Data("x".utf8).write(to: doc)
    let token = UUID().uuidString
    try Data("\(doc.path)\nrelative.txt\n/no/such/file\n".utf8).write(to: folder.appendingPathComponent(token))
    #expect(LibraryStore.handedOffFiles(token: token, folder: folder) == [doc])
    #expect(LibraryStore.handedOffFiles(token: token, folder: folder).isEmpty)  // gone after the first read
    #expect(LibraryStore.handedOffFiles(token: "../../etc/passwd", folder: folder).isEmpty)
}
