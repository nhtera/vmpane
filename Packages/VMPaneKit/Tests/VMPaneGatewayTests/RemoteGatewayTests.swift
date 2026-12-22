import Foundation
import Synchronization
import Testing
import VMPaneCore
import VMPaneRemote

@testable import VMPaneGateway

/// A gateway on this Mac's loopback, and what its handler was asked.
private final class Bench: Sendable {
    let paths = VMPanePaths(root: URL(fileURLWithPath: "/tmp/vp-gw-\(UUID().uuidString.prefix(8))", isDirectory: true))
    let gateway: RemoteGateway
    let heard: Heard

    final class Heard: Sendable { let actions = Mutex<[RemoteAction]>([]) }

    init(pairingTime: Duration = .seconds(300)) {
        let heard = Heard()
        gateway = RemoteGateway(
            paths: paths, macName: { "Test Mac" }, addresses: { ["127.0.0.1"] }, pairingTime: pairingTime,
            handler: { action, phone in
                heard.actions.withLock { $0.append(action) }
                #expect(phone == "Test iPhone")
                if case .suspend = action { throw RemoteError("cannot suspend") }
                return Data("ok".utf8)
            })
        self.heard = heard
    }

    func offer() async throws -> PairingOffer {
        await gateway.beginPairing()
        return try #require(await gateway.status.offer)
    }

    /// Pairs, the person answering `allow` once both codes are known.
    func pair(_ offer: PairingOffer, allow: Bool = true, id: UUID = UUID()) async throws -> PairedMac {
        let gateway = gateway
        return try await RemoteSession.pair(offer, deviceID: id, deviceName: "Test\u{202E} iPhone\n") { code in
            for _ in 0..<200 {
                if let ask = await gateway.status.asking {
                    #expect(ask.code == code)
                    #expect(ask.name == "Test iPhone")
                    return await gateway.answerPairing(ask.id, allow: allow)
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("the Mac was never asked")
        }
    }

    func end() async {
        await gateway.setEnabled(false)
        try? FileManager.default.removeItem(at: paths.root)
    }
}

@Suite(.serialized) struct RemoteGatewayTests {
    @Test(.timeLimit(.minutes(1))) func aPairedPhoneConnectsAndAsks() async throws {
        let bench = Bench()
        let mac = try await bench.pair(try await bench.offer())
        #expect(mac.name == "Test Mac")
        let session = try await RemoteSession.connect(to: mac)
        #expect(session.welcome.hosts == ["127.0.0.1"])
        await bench.gateway.show(RemoteState(macName: "Test Mac", agentsStopped: true))
        var states = session.states.makeAsyncIterator()
        #expect(await states.next()?.agentsStopped == true)
        let vm = UUID()
        #expect(try await session.request(.start(vm: vm)) == Data("ok".utf8))
        #expect(bench.heard.actions.withLock { $0 } == [.start(vm: vm)])
        await #expect(throws: RemoteError("cannot suspend", refused: true)) { try await session.request(.suspend(vm: vm)) }
        #expect(await bench.gateway.status.phones.first?.connected == true)
        await session.close()
        await bench.end()
    }

    @Test(.timeLimit(.minutes(1))) func twoPhonesHaveTheirOwnKeys() async throws {
        let bench = Bench()
        let first = try await bench.pair(try await bench.offer())
        let connected = try await RemoteSession.connect(to: first)
        let second = try await bench.pair(try await bench.offer())
        #expect(first.key != second.key)
        // The first stayed connected while the port opened again for the second.
        _ = try await connected.request(.stopAllAgents)
        let other = try await RemoteSession.connect(to: second)
        _ = try await other.request(.stopAllAgents)
        // One phone's key does not open the Mac as another phone.
        var impostor = first
        impostor.deviceID = second.deviceID
        await #expect(throws: RemoteError.self) { try await RemoteSession.connect(to: impostor, timeout: .seconds(3)) }
        await bench.end()
    }

    @Test(.timeLimit(.minutes(1))) func aDeniedPhoneGetsNothingAndTheCodeIsSpent() async throws {
        let bench = Bench()
        let offer = try await bench.offer()
        await #expect(throws: RemoteError("Your Mac did not allow this iPhone.", refused: true)) {
            try await bench.pair(offer, allow: false)
        }
        #expect(await bench.gateway.status.phones.isEmpty)
        #expect(await bench.gateway.status.offer == nil)
        #expect(await bench.gateway.status.port == nil)  // nobody to expect: no port
        await bench.end()
    }

    @Test(.timeLimit(.minutes(1))) func aRemovedPhoneIsCutOff() async throws {
        let bench = Bench()
        let mac = try await bench.pair(try await bench.offer())
        // Another one, so the port stays open.
        _ = try await bench.pair(try await bench.offer())
        let session = try await RemoteSession.connect(to: mac)
        await bench.gateway.remove(mac.deviceID)
        await #expect(throws: RemoteError.self) { try await session.request(.stopAllAgents) }
        await #expect(throws: RemoteError.self) { try await RemoteSession.connect(to: mac, timeout: .seconds(3)) }
        #expect(bench.heard.actions.withLock { $0 }.isEmpty)
        await bench.end()
    }

    @Test(.timeLimit(.minutes(1))) func aPhoneCanUnpairItself() async throws {
        let bench = Bench()
        let mac = try await bench.pair(try await bench.offer())
        let session = try await RemoteSession.connect(to: mac)
        try await session.request(.unpair)
        for _ in 0..<100 where await bench.gateway.status.port != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await bench.gateway.status.phones.isEmpty)
        #expect(await bench.gateway.status.port == nil)
        // It was the only one, so nothing answers it any more: its words say what may have happened.
        let error = await #expect(throws: RemoteError.self) { try await RemoteSession.connect(to: mac, timeout: .seconds(2)) }
        #expect(error?.refused == false && error?.message.contains("pair it again") == true)
        await bench.end()
    }

    @Test(.timeLimit(.minutes(1))) func aCodeExpires() async throws {
        let bench = Bench(pairingTime: .milliseconds(300))
        _ = try await bench.offer()
        try await Task.sleep(for: .seconds(1))
        #expect(await bench.gateway.status.offer == nil)
        await bench.end()
    }

    /// The phones, their keys and the port outlive the app, in a file only the person can read.
    @Test(.timeLimit(.minutes(1))) func phonesAreKept() async throws {
        let bench = Bench()
        let mac = try await bench.pair(try await bench.offer())
        let port = try #require(await bench.gateway.status.port)
        let file = PairedPhones.url(bench.paths)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let kept = PairedPhones.load(bench.paths)
        #expect(kept.phones.map(\.key) == [mac.key] && kept.port == port && kept.enabled)
        await bench.end()
    }
}
