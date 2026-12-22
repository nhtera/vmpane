import Foundation
import Testing
import VMPaneControl
import VMPaneCore

@testable import VMPaneUI

/// Helpers the test controls: a VM "runs" once `run` gives it a state stream.
final class FakeLinks: LiveVMLink, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [UUID: AsyncStream<LiveVMEvent>.Continuation] = [:]
    private var pendingStreams: [UUID: AsyncStream<LiveVMEvent>] = [:]
    struct Call {
        let vm: UUID
        let method: String
        let params: JSONValue?
    }

    private(set) var calls: [Call] = []
    var failure: RPCError?
    /// What the fake helper does on a call (after recording it), e.g. let go of its bundle on `helper.shutdown`.
    var onCall: (@Sendable (String) -> Void)?
    /// What the fake helper answers, by method (otherwise `{}`).
    var answers: [String: JSONValue] = [:]

    /// Makes `vmID` look like it has a helper in `state`.
    func run(_ vmID: UUID, in state: VMRunState) {
        let (stream, continuation) = AsyncStream.makeStream(of: LiveVMEvent.self)
        continuation.yield(.state(state))
        lock.withLock {
            streams[vmID] = continuation
            pendingStreams[vmID] = stream
        }
    }

    func emit(_ vmID: UUID, _ state: VMRunState) { _ = lock.withLock { streams[vmID] }?.yield(.state(state)) }

    /// The helper says what agents are doing.
    func emitActivity(_ vmID: UUID, _ activity: JSONValue) { _ = lock.withLock { streams[vmID] }?.yield(.activity(activity)) }

    /// The helper says what an agent asks for (nil: nothing now).
    func emitQuestion(_ vmID: UUID, _ question: JSONValue) { _ = lock.withLock { streams[vmID] }?.yield(.question(question)) }

    /// The helper says where its install is.
    func emitInstall(_ vmID: UUID, _ progress: JSONValue) { _ = lock.withLock { streams[vmID] }?.yield(.install(progress)) }

    /// The helper goes away.
    func end(_ vmID: UUID) { lock.withLock { streams.removeValue(forKey: vmID) }?.finish() }

    func watch(_ vmID: UUID) async -> AsyncStream<LiveVMEvent>? {
        lock.withLock { pendingStreams.removeValue(forKey: vmID) }
    }

    func call(_ vmID: UUID, _ method: String, params: JSONValue?) async throws -> JSONValue {
        try lock.withLock {
            calls.append(Call(vm: vmID, method: method, params: params))
            if let failure { throw failure }
        }
        lock.withLock { onCall }?(method)
        return lock.withLock { answers[method] } ?? [:]
    }

    var methods: [String] { lock.withLock { calls.map(\.method) } }
}

@MainActor
struct Fixture {
    let store: LibraryStore
    let ops: LibraryOps
    let root: URL
}

@MainActor
func makeStore(_ links: FakeLinks, launch: @escaping @Sendable (VMBundle, Bool) async throws -> Void = { _, _ in })
    throws -> Fixture
{
    let root = URL(fileURLWithPath: "/tmp/vp-ui-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let library = VMLibrary(paths: VMPanePaths(root: root))
    let ops = LibraryOps(library: library, identity: .ui)
    return Fixture(store: LibraryStore(library: library, links: links, launch: launch), ops: ops, root: root)
}

/// Waits (up to 10 s, returning as soon as it holds) for `condition` on the main actor: background work (a create, a
/// reload) can take seconds while the Mac is loaded, and these tests check that it ends, not how fast.
@MainActor
func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@Test @MainActor func reloadListsBundlesWithSizesAndNoHelper() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let linux = try ops.create(name: "Ubuntu", os: .linux, diskGiB: 8)
    _ = try ops.create(name: "Win", os: .windows, diskGiB: 64)
    await store.reload()
    #expect(store.rows.map(\.name).sorted() == ["Ubuntu", "Win"])
    let row = try #require(store.rows.first { $0.name == "Ubuntu" })
    #expect(row.os == .linux)
    #expect(row.bundleURL.standardizedFileURL == linux.url.standardizedFileURL)
    #expect(row.state == nil && !row.isRunning)
    #expect(row.diskBytes != nil)  // sparse: small, but measured
}

@Test @MainActor func helperEventsDriveTheRowState() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let bundle = try ops.create(name: "VM", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(bundle).id
    links.run(id, in: .running)
    await store.reload()
    #expect(await eventually { store.row(id)?.state == .running })
    links.emit(id, .paused)
    #expect(await eventually { store.row(id)?.state == .paused })
    links.end(id)
    #expect(await eventually { store.row(id)?.state == nil })
}

/// An agent or the command line starts a VM while no window of the app looks at the library.
@Test @MainActor func aHelperStartedOutsideTheAppIsFollowedAtOnce() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let bundle = try fixture.ops.create(name: "Dev", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(bundle).id
    let paths = VMPanePaths(root: fixture.root)
    fixture.store.followHelpers(paths: paths)
    await fixture.store.reload()
    #expect(fixture.store.row(id)?.state == nil)
    links.run(id, in: .running)
    try Data().write(to: paths.runDirectory.appendingPathComponent("helper.sock"))
    #expect(await eventually { fixture.store.row(id)?.state == .running })
}

@Test @MainActor func actionsGoToTheHelperAndFailuresAreKept() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try ConfigStore.load(try ops.create(name: "VM", os: .linux, diskGiB: 8)).id
    links.run(id, in: .running)
    await store.reload()
    await store.perform(.stop(force: false), on: id)
    await store.perform(.pause, on: id)
    #expect(links.methods == ["vm.stop", "vm.pause"])
    #expect(links.calls.first?.params == ["mode": "graceful"])
    links.failure = RPCError(.invalidState, "cannot resume while running")
    await store.perform(.resume, on: id)
    #expect(store.lastError == "cannot resume while running")
}

@Test @MainActor func startingAStoppedVMLaunchesItsHelperFirst() async throws {
    let links = FakeLinks()
    let launched = LockedFlag()
    let fixture = try makeStore(links) { bundle, headless in
        launched.set()
        #expect(!headless)
        // The launched helper starts listening a moment later.
        let id = try ConfigStore.load(bundle).id
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            links.run(id, in: .stopped)
        }
    }
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try ConfigStore.load(try ops.create(name: "VM", os: .linux, diskGiB: 8)).id
    await store.reload()
    await store.perform(.start(headless: false), on: id)
    #expect(launched.value)
    #expect(store.lastError == nil)
    #expect(links.methods == ["vm.start"])
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

@Test @MainActor func clonesAndDeletesStoppedVMs() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try ConfigStore.load(try ops.create(name: "Base", os: .linux, diskGiB: 8)).id
    await store.reload()
    await store.clone(id, name: "Base copy")
    #expect(store.rows.map(\.name).sorted() == ["Base", "Base copy"])
    await store.delete(id)
    #expect(store.rows.map(\.name) == ["Base copy"])
    #expect(store.lastError == nil)
}

/// A stopped VM's helper keeps running and holds its bundle: Delete asks it to quit, then deletes. Before, the
/// delete failed ("VMRunning()").
@Test @MainActor func deletingAStoppedVMWhoseHelperStillRunsQuitsTheHelperFirst() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let bundle = try ops.create(name: "Kept", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(bundle).id
    // The helper's hold (retried: a process another test is launching briefly holds copies of every descriptor).
    let held = try #require(try bundle.tryLock(retryingFor: 5))
    links.onCall = { method in
        if method == ControlMethod.helperShutdown.rawValue {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { held.release() }  // it quits a moment later
        }
    }
    links.run(id, in: .stopped)
    await store.reload()
    #expect(await eventually { store.row(id)?.state == .stopped })
    await store.delete(id)
    #expect(store.lastError == nil)
    #expect(links.methods == [ControlMethod.helperShutdown.rawValue])
    #expect(store.rows.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
}

@Test @MainActor func aVMGoneFromDiskIsExplainedAndDeletingItTakesItOffTheList() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let bundle = try ops.create(name: "Gone", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(bundle).id
    try FileManager.default.removeItem(at: bundle.url)
    await store.reload()
    let row = try #require(store.row(id))
    #expect(row.isMissing)
    #expect(row.error?.hasPrefix("Not found.") == true)
    await store.delete(id)
    #expect(store.rows.isEmpty)
    #expect(store.lastError == nil)
}

@Test @MainActor func importedBundlesAreListedAndSelected() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let made = try ops.create(name: "Elsewhere", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(made).id
    try VMLibrary(paths: VMPanePaths(root: root)).unregister(id: id)
    let outside = root.appendingPathComponent("Downloads/Elsewhere.vmpane")  // not in the library folder
    try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: made.url, to: outside)
    await store.reload()
    #expect(store.rows.isEmpty)
    await store.importBundles([outside, root.appendingPathComponent("notes.txt")])
    #expect(store.rows.map(\.name) == ["Elsewhere"])
    #expect(store.selection == id)
    #expect(store.lastError == nil)
}

@Test @MainActor func riskyShareFoldersAreFlagged() {
    let home = URL(fileURLWithPath: "/Users/someone")
    #expect(ShareWarning.reason(for: URL(fileURLWithPath: "/"), home: home) != nil)
    #expect(ShareWarning.reason(for: home, home: home) != nil)
    #expect(ShareWarning.reason(for: home.appendingPathComponent(".ssh"), home: home) != nil)
    #expect(ShareWarning.reason(for: home.appendingPathComponent("Library/Keychains"), home: home) != nil)
    #expect(ShareWarning.reason(for: home.appendingPathComponent("Projects/app"), home: home) == nil)
}

/// A VM duplicated in Finder: listing it again and again works (rows never share an id), and starting the copy
/// follows it to the identity its helper gives it.
@Test @MainActor func aFinderCopyIsListedAndStartedUnderItsNewIdentity() async throws {
    let links = FakeLinks()
    // The helper: adopts the copy (a new id), then answers.
    let fixture = try makeStore(links) { bundle, _ in
        let library = VMLibrary(paths: VMPanePaths(root: bundle.url.deletingLastPathComponent().deletingLastPathComponent()))
        let lock = try #require(try bundle.tryLock(retryingFor: 5))
        let adopted = try library.adopt(holding: lock)
        lock.release()
        links.run(adopted.config.id, in: .stopped)
    }
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try ops.create(name: "Base", os: .linux, diskGiB: 8)
    let copy = original.url.deletingLastPathComponent().appendingPathComponent("Base copy.vmpane")
    try FileManager.default.copyItem(at: original.url, to: copy)
    await store.reload()
    await store.reload()
    #expect(store.rows.count == 2)
    let listed = try #require(store.rows.first { $0.bundleURL.lastPathComponent == "Base copy.vmpane" })
    store.selection = listed.id
    await store.perform(.start(headless: false), on: listed.id)
    #expect(store.lastError == nil)
    let adopted = try ConfigStore.load(try VMBundle.open(copy)).id
    #expect(adopted != (try ConfigStore.load(original).id))
    #expect(links.calls.last.map { "\($0.method) \($0.vm)" } == "vm.start \(adopted)")
    #expect(store.selection == adopted)
}

/// A VM stopped with its RAM state saved reads "Suspended" in the library (a start resumes it).
@Test @MainActor func aSuspendedVMIsShownAsSuspended() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let bundle = try ops.create(name: "VM", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(bundle).id
    await store.reload()
    #expect(store.row(id)?.suspended == false)
    try FileManager.default.createDirectory(at: bundle.stateDirectory, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: bundle.stateDirectory.appendingPathComponent(StateMeta.fileName))
    await store.reload()
    let row = try #require(store.row(id))
    #expect(row.suspended)
    #expect(StateDot.label(row.state, suspended: row.suspended) == "Suspended")
    #expect(StateDot.label(.running, suspended: true) == "Running")
}

@Test @MainActor func aStartOnAMacLowOnMemoryAsksBeforeTheHelperLaunches() async throws {
    let links = FakeLinks()
    let launched = LockedFlag()
    let fixture = try makeStore(links) { bundle, _ in
        launched.set()
        let id = try ConfigStore.load(bundle).id
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            links.run(id, in: .stopped)
        }
    }
    let (store, ops, root) = (fixture.store, fixture.ops, fixture.root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try ConfigStore.load(try ops.create(name: "Dev", os: .linux, diskGiB: 8)).id  // 4 GB of memory
    await store.reload()
    let answers = LowMemoryAnswers()
    store.lowMemoryGuard = answers.guardOver(MemoryBox(available: 1 << 30))

    await store.perform(.start(headless: false), on: id)
    #expect(answers.asked == [LowMemoryStart(name: "Dev", guestBytes: 4 << 30, availableBytes: 1 << 30)])
    #expect(!launched.value && links.methods.isEmpty, "Cancel launches nothing")

    answers.startAnyway = true
    await store.perform(.start(headless: false), on: id)
    #expect(launched.value && links.methods == ["vm.start"])
}

@MainActor
@Test func aRowSaysWhenAnAgentActs() async throws {
    let root = URL(fileURLWithPath: "/tmp/vp-act-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = VMPanePaths(root: root)
    let bundle = try LibraryOps(library: VMLibrary(paths: paths), identity: .ui).create(name: "A", os: .linux, diskGiB: 1)
    let id = try ConfigStore.load(bundle).id
    let links = FakeLinks()
    links.run(id, in: .running)
    let store = LibraryStore(library: VMLibrary(paths: paths), links: links) { _, _ in }
    await store.reload()
    links.emitActivity(id, ["acting": true, "client": "claude-code", "level": "control", "recent": []])
    for _ in 0..<50 where store.row(id)?.agentActive != true { try await Task.sleep(for: .milliseconds(20)) }
    #expect(store.row(id)?.agentActive == true && store.row(id)?.agentClient == "claude-code")
    links.emitActivity(id, ["acting": false, "level": "control", "recent": []])
    for _ in 0..<50 where store.row(id)?.agentActive != false { try await Task.sleep(for: .milliseconds(20)) }
    #expect(store.row(id)?.agentActive == false)
}

/// A library row's tile, system and size: the distribution from the VM's name (only its colour, never its text), the
/// size from its config.
@MainActor @Test func aRowSaysItsSystemAndSize() {
    var row = LibraryStore.Row(id: UUID(), name: "Ubuntu 26.04 2", os: .linux, bundleURL: URL(fileURLWithPath: "/tmp/u.vmpane"))
    #expect(row.system == .ubuntu && row.systemName == "Linux" && row.spec == nil)
    (row.cpuCount, row.memoryMiB) = (4, 8192)
    #expect(row.spec == "4 CPUs · 8 GB")
    (row.cpuCount, row.memoryMiB) = (1, 512)
    #expect(row.spec == "1 CPU · 512 MB")
    row.name = "dev box"
    #expect(row.system == .linux && row.systemName == "Linux")
    row.os = .windows
    #expect(row.system == .windows && row.systemName == "Windows")
    row.os = nil
    #expect(row.system == .unknown)
}
