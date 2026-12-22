import Foundation
import Testing
import VMPaneControl
import VMPaneCore
import VMPaneRemote

@testable import VMPaneUI

@MainActor
private func access(_ store: LibraryStore, stopped: @escaping @MainActor () -> Bool = { false }) -> RemoteAccess {
    RemoteAccess(store: store, agents: RemoteAccess.AgentSwitch(stopped: stopped, stop: {}, letAct: {}), macName: { "Mac" })
}

private let asked: JSONValue = [
    "question": [
        "id": "3F2504E0-4F89-41D3-9A0C-0305E82C3301", "title": "“claude” wants to run a command in VM", "detail": "make",
        "expiresAt": "2030-01-01T00:00:00Z",
    ]
]

@Test @MainActor func aPhoneSeesTheLibraryItsAgentsAndTheirQuestions() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let id = try ConfigStore.load(try fixture.ops.create(name: "VM", os: .linux, diskGiB: 8)).id
    links.run(id, in: .running)
    await fixture.store.reload()
    links.emitActivity(id, ["acting": true, "client": "claude", "current": "typing", "level": "exec", "recent": []])
    links.emitQuestion(id, asked)
    let access = access(fixture.store)
    #expect(await eventually { access.state().machines.first?.question != nil })
    let machine = try #require(access.state().machines.first)
    #expect(machine.name == "VM" && machine.os == "linux" && machine.state == .running)
    #expect(machine.agent?.name == "claude" && machine.agent?.level == "Run commands")
    #expect(machine.question?.detail == "make")

    let question = try #require(machine.question?.id)
    _ = try await access.perform(.answer(vm: id, question: question, allow: false), phone: "iPhone")
    #expect(links.calls.last?.method == "vm.agent.answer")
    #expect(links.calls.last?.params == ["id": .string(question.uuidString), "allow": false])
    #expect(access.state().answered.map(\.allowed) == [false])
    links.emitQuestion(id, [:])
    #expect(await eventually { access.state().machines.first?.question == nil })
}

@Test @MainActor func aPhonesFailuresGoToThePhoneNotTheMac() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let id = try ConfigStore.load(try fixture.ops.create(name: "VM", os: .linux, diskGiB: 8)).id
    links.run(id, in: .paused)
    await fixture.store.reload()
    #expect(await eventually { fixture.store.row(id)?.state == .paused })
    let access = access(fixture.store)
    _ = try await access.perform(.start(vm: id), phone: "iPhone")
    #expect(links.methods.last == "vm.resume")
    links.failure = RPCError(.invalidState, "cannot suspend while paused")
    await #expect(throws: RemoteError("cannot suspend while paused")) { try await access.perform(.suspend(vm: id), phone: "iPhone") }
    await #expect(throws: RemoteError.self) { try await access.perform(.shutDown(vm: UUID()), phone: "iPhone") }
    #expect(fixture.store.lastError == nil)
}

/// Nobody is at the Mac to answer its low-memory alert.
@Test @MainActor func aPhoneIsToldWhenTheMacIsLowOnMemory() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let id = try ConfigStore.load(try fixture.ops.create(name: "VM", os: .linux, diskGiB: 8)).id
    await fixture.store.reload()
    fixture.store.lowMemoryGuard = LowMemoryGuard(
        memory: { HostMemory(availableBytes: 1 << 20, physicalBytes: 8 << 30) },
        confirm: { _ in
            Issue.record("asked at the Mac")
            return true
        })
    await #expect(throws: RemoteError.self) { try await access(fixture.store).perform(.start(vm: id), phone: "iPhone") }
    #expect(links.calls.isEmpty)
}

@Test @MainActor func aStoppedVMsSnapshotNamesThePhone() async throws {
    let links = FakeLinks()
    let fixture = try makeStore(links)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let bundle = try fixture.ops.create(name: "VM", os: .linux, diskGiB: 8)
    let id = try ConfigStore.load(bundle).id
    await fixture.store.reload()
    _ = try await access(fixture.store).perform(.snapshot(vm: id), phone: "Lan's iPhone")
    #expect(try fixture.ops.snapshots(of: bundle).first?.name.hasPrefix("From Lan's iPhone") == true)
}
