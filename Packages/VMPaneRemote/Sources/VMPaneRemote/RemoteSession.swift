import CryptoKit
import Foundation
import Network

/// A Mac this iPhone is paired with. `key` is secret: keep it in the keychain.
public struct PairedMac: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var hosts: [String]
    public var port: UInt16
    public var deviceID: UUID
    public var key: Data

    public init(id: UUID, name: String, hosts: [String], port: UInt16, deviceID: UUID, key: Data) {
        (self.id, self.name, self.hosts, self.port, self.deviceID, self.key) = (id, name, hosts, port, deviceID, key)
    }
}

/// The phone's end of a connection to one Mac.
public actor RemoteSession {
    /// The Mac's state, each time it changes; ends with the connection.
    public nonisolated let states: AsyncStream<RemoteState>
    /// Where the Mac says it is now.
    public nonisolated let welcome: Welcome
    private let stateContinuation: AsyncStream<RemoteState>.Continuation
    private let channel: RemoteChannel
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<Data?, any Error>] = [:]
    private var closed = false

    private init(_ channel: RemoteChannel, _ welcome: Welcome) {
        self.channel = channel
        self.welcome = welcome
        (states, stateContinuation) = AsyncStream.makeStream(of: RemoteState.self, bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - Connecting

    /// Looks for the Mac by Bonjour and at its known addresses (its VPN's too) at once; the first that answers is used.
    public static func connect(to mac: PairedMac, timeout: Duration = .seconds(10)) async throws -> RemoteSession {
        let key = SymmetricKey(data: mac.key)
        let tls = RemoteTLS.Key(identity: mac.deviceID.uuidString, secret: key)
        // With no iPhone left to expect, the Mac closes its port: a removed one hears nothing from it.
        let channel = try await first(
            of: endpoints(mac.id, mac.hosts, mac.port), key: tls, timeout: timeout,
            hint: " If you removed this iPhone in VMPane's Settings, pair it again.")
        do {
            return try await channel.closing(after: timeout) {
                guard case .challenge(let challenge) = try await channel.receive(ServerMessage.self) else { throw RemoteError.closed }
                try check(challenge)
                let proof = RemoteKeys.proof(key, nonce: challenge.nonce, deviceID: mac.deviceID)
                try await channel.send(ClientMessage.hello(Hello(deviceID: mac.deviceID, proof: proof)))
                switch try await channel.receive(ServerMessage.self) {
                case .welcome(let welcome):
                    let session = RemoteSession(channel, welcome)
                    Task { await session.run() }
                    return session
                case .refused(let why): throw RemoteError(why, refused: true)
                default: throw RemoteError.closed
                }
            }
        } catch {
            channel.close()
            throw error
        }
    }

    /// Pairs with the Mac of `offer`. `showCode` gets the six digits to compare with the Mac's, where the person allows it.
    public static func pair(
        _ offer: PairingOffer, deviceID: UUID, deviceName: String, showCode: @escaping @Sendable (String) async -> Void
    ) async throws -> PairedMac {
        let secret = SymmetricKey(data: offer.secret)
        let tls = RemoteTLS.Key(identity: RemoteTLS.pairingIdentity, secret: secret)
        let channel = try await first(of: endpoints(offer.macID, offer.hosts, offer.port), key: tls, timeout: .seconds(12))
        defer { channel.close() }
        return try await withTaskCancellationHandler {
            // The person walks to the Mac meanwhile.
            try await channel.closing(after: .seconds(150)) {
                guard case .challenge(let challenge) = try await channel.receive(ServerMessage.self) else { throw RemoteError.closed }
                try check(challenge)
                let mine = Curve25519.KeyAgreement.PrivateKey()
                let publicKey = mine.publicKey.rawRepresentation
                let key = try RemoteKeys.deviceKey(
                    secret: secret, mine: mine, theirs: challenge.publicKey, macKey: challenge.publicKey, phoneKey: publicKey)
                let proof = RemoteKeys.proof(secret, nonce: challenge.nonce, deviceID: deviceID, publicKey: publicKey)
                try await channel.send(
                    ClientMessage.pair(PairRequest(deviceID: deviceID, deviceName: deviceName, publicKey: publicKey, proof: proof)))
                await showCode(RemoteKeys.checkCode(key))
                switch try await channel.receive(ServerMessage.self) {
                case .paired(let name):
                    return PairedMac(
                        id: offer.macID, name: name, hosts: offer.hosts, port: offer.port, deviceID: deviceID, key: key.bytes)
                case .refused(let why): throw RemoteError(why, refused: true)
                default: throw RemoteError.closed
                }
            }
        } onCancel: {
            channel.close()
        }
    }

    private static func check(_ challenge: Challenge) throws {
        guard challenge.version == RemoteProtocol.version else {
            let old = challenge.version < RemoteProtocol.version ? "your Mac" : "this iPhone"
            throw RemoteError("Update VMPane on \(old) to connect.", refused: true)
        }
    }

    private static func endpoints(_ id: UUID, _ hosts: [String], _ port: UInt16) -> [NWEndpoint] {
        guard let port = NWEndpoint.Port(rawValue: port) else { return [] }
        return [.service(name: id.uuidString, type: RemoteProtocol.serviceType, domain: "local.", interface: nil)]
            + hosts.map { .hostPort(host: NWEndpoint.Host($0), port: port) }
    }

    /// `hint`: what else to say when no address answers.
    private static func first(
        of endpoints: [NWEndpoint], key: RemoteTLS.Key, timeout: Duration, hint: String = ""
    ) async throws -> RemoteChannel {
        let channels = endpoints.map { RemoteChannel(NWConnection(to: $0, using: RemoteTLS.parameters([key]))) }
        let (winner, refusal) = await withTaskGroup(of: Result<Int, RemoteError>.self) { group in
            for (index, channel) in channels.enumerated() {
                group.addTask {
                    do {
                        try await channel.open(timeout: timeout)
                        return .success(index)
                    } catch {
                        return .failure(error as? RemoteError ?? .closed)
                    }
                }
            }
            var refusal: RemoteError?
            for await outcome in group {
                switch outcome {
                case .success(let index):
                    group.cancelAll()
                    // One that opened at the same moment is not needed either.
                    for (other, channel) in channels.enumerated() where other != index { channel.close() }
                    return (Int?.some(index), RemoteError?.none)
                case .failure(let error):
                    if error.refused { refusal = error }
                }
            }
            return (nil, refusal)
        }
        guard let winner else {
            throw refusal
                ?? RemoteError(
                    "Can't reach your Mac. Check that it is awake with VMPane open, and that both are on the same network or VPN." + hint)
        }
        return channels[winner]
    }

    // MARK: - Talking

    private func run() async {
        while let message = try? await channel.receive(ServerMessage.self) {
            switch message {
            case .state(let state): stateContinuation.yield(state)
            case .reply(let reply):
                let waiter = waiting.removeValue(forKey: reply.id)
                if let error = reply.error {
                    waiter?.resume(throwing: RemoteError(error, refused: true))
                } else {
                    waiter?.resume(returning: reply.data)
                }
            default: break
            }
        }
        close()
    }

    /// Asks the Mac; a clean shutdown or a snapshot can take minutes.
    @discardableResult
    public func request(_ action: RemoteAction, timeout: Duration = .seconds(320)) async throws -> Data? {
        guard !closed else { throw RemoteError.closed }
        let id = nextID
        nextID += 1
        let timer = Task {
            try await Task.sleep(for: timeout)
            fail(id, RemoteError("Your Mac took too long to answer."))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { done in
            waiting[id] = done
            Task {
                do {
                    try await channel.send(ClientMessage.request(RemoteRequest(id: id, action: action)))
                } catch {
                    fail(id, error)
                }
            }
        }
    }

    private func fail(_ id: Int, _ error: any Error) {
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    public func close() {
        closed = true
        channel.close()
        stateContinuation.finish()
        for id in Array(waiting.keys) { fail(id, RemoteError.closed) }
    }
}
