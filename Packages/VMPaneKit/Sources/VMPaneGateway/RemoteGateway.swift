import CryptoKit
import Foundation
import Network
import OSLog
import VMPaneCore
import VMPaneRemote

/// The server paired iPhones connect to. It listens only while the person lets iPhones connect and there is one to
/// expect (paired, or being paired), and does only what `RemoteAction` names, through the handler it is given.
public actor RemoteGateway {
    /// Does what a phone asks (its name with it) and returns the answer; a thrown error's words go to the phone.
    public typealias Handler = @Sendable (RemoteAction, _ phone: String) async throws -> Data?

    /// The gateway as Settings shows it, now and after each change.
    public nonisolated let updates: AsyncStream<GatewayStatus>
    private let update: AsyncStream<GatewayStatus>.Continuation

    static let maxConnections = 24
    static let maxStrangers = 8
    static let maxRequests = 8
    static let greetingTimeout: Duration = .seconds(10)
    static let log = Logger(subsystem: VMPane.SigningIdentifier.app, category: "gateway")

    private struct Session {
        let channel: RemoteChannel
        /// nil until the phone has proved which one it is.
        var phone: UUID?
        var states: AsyncStream<RemoteState>.Continuation?
        var requests = 0
    }

    private struct Pairing {
        let secret: SymmetricKey
        let expires: Date
        var ask: GatewayStatus.PairingAsk?
        var answer: CheckedContinuation<Bool, Never>?
    }

    private let paths: VMPanePaths
    private let macName: @Sendable () -> String
    private let addresses: @Sendable () -> [String]
    private let handler: Handler
    private let pairingTime: Duration
    private var known: PairedPhones
    private var listener: GatewayListener?
    private var opening: Task<Void, Never>?
    private var problem: String?
    private var pairing: Pairing?
    private var pairingTimer: Task<Void, Never>?
    private var sessions: [UUID: Session] = [:]
    private var state: RemoteState?

    public init(paths: VMPanePaths, macName: @escaping @Sendable () -> String, handler: @escaping Handler) {
        self.init(paths: paths, macName: macName, addresses: LocalAddresses.current, handler: handler)
    }

    init(
        paths: VMPanePaths, macName: @escaping @Sendable () -> String, addresses: @escaping @Sendable () -> [String],
        pairingTime: Duration = .seconds(300), handler: @escaping Handler
    ) {
        (self.paths, self.macName, self.addresses, self.handler) = (paths, macName, addresses, handler)
        self.pairingTime = pairingTime
        known = PairedPhones.load(paths)
        (updates, update) = AsyncStream.makeStream(of: GatewayStatus.self, bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - From the Mac

    /// Opens the port if iPhones may connect.
    public func start() async { await reopen() }

    public func setEnabled(_ enabled: Bool) async {
        guard known.enabled != enabled else { return }
        known.enabled = enabled
        save()
        if !enabled {
            endPairing()
            for session in sessions.values { session.channel.close() }
        }
        await reopen()
    }

    /// Shows a new QR code, good for one iPhone and a few minutes. It turns connecting on.
    public func beginPairing() async {
        endPairing()
        known.enabled = true
        save()
        pairing = Pairing(secret: SymmetricKey(size: .bits256), expires: Date().addingTimeInterval(pairingTime / .seconds(1)))
        let time = pairingTime
        pairingTimer = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled else { return }
            await self?.cancelPairing()
        }
        await reopen()
    }

    public func cancelPairing() async {
        guard pairing != nil else { return }
        endPairing()
        await reopen()
    }

    /// The person's answer to `status.asking`.
    public func answerPairing(_ id: UUID, allow: Bool) {
        guard pairing?.ask?.id == id, let answer = pairing?.answer else { return }
        pairing?.answer = nil
        pairing?.ask = nil
        answer.resume(returning: allow)
        report()
    }

    public func remove(_ phone: UUID) async {
        known.phones.removeAll { $0.id == phone }
        save()
        for session in sessions.values where session.phone == phone { session.channel.close() }
        await reopen()
    }

    /// What phones show; sent to each when it changed.
    public func show(_ state: RemoteState) {
        guard self.state != state else { return }
        self.state = state
        for session in sessions.values { session.states?.yield(state) }
    }

    public var status: GatewayStatus {
        var status = GatewayStatus()
        status.enabled = known.enabled
        status.port = listener?.port
        status.problem = problem
        let connected = Set(sessions.values.compactMap(\.phone))
        status.phones = known.phones.map {
            GatewayStatus.Phone(id: $0.id, name: $0.name, added: $0.added, lastSeen: $0.lastSeen, connected: connected.contains($0.id))
        }
        if let pairing, let port = listener?.port {
            status.offer = PairingOffer(
                macID: known.macID, macName: macName(), hosts: addresses(), port: port, secret: pairing.secret.bytes)
            status.offerExpires = pairing.expires
            status.asking = pairing.ask
        }
        return status
    }

    private func report() { update.yield(status) }

    private func save() {
        do {
            try known.save(paths)
        } catch {
            Self.log.error("cannot save the paired iPhones: \(error, privacy: .public)")
        }
    }

    private func endPairing() {
        pairingTimer?.cancel()
        pairingTimer = nil
        pairing?.answer?.resume(returning: false)
        pairing = nil
    }

    // MARK: - The port

    /// Closes the port and opens it again with the keys there are now; one at a time, in turn.
    private func reopen() async {
        let before = opening
        let task = Task {
            await before?.value
            await self.openPort()
        }
        opening = task
        await task.value
    }

    private func openPort() async {
        await listener?.close()
        listener = nil
        problem = nil
        defer { report() }
        var keys = known.phones.map { RemoteTLS.Key(identity: $0.id.uuidString, secret: SymmetricKey(data: $0.key)) }
        if let pairing { keys.append(RemoteTLS.Key(identity: RemoteTLS.pairingIdentity, secret: pairing.secret)) }
        guard known.enabled, !keys.isEmpty else { return }
        do {
            listener = try await openListener(keys)
        } catch {
            problem = "VMPane cannot open a port for your iPhone: \(error.localizedDescription)"
            Self.log.error("no port for phones: \(error, privacy: .public)")
            return
        }
        if known.port != listener?.port {
            known.port = listener?.port
            save()
        }
    }

    /// At the port used before, unless something else took it.
    private func openListener(_ keys: [RemoteTLS.Key]) async throws -> GatewayListener {
        let accept: @Sendable (NWConnection) -> Void = { [weak self] connection in
            Task {
                guard let self else { return connection.cancel() }
                await self.accept(connection)
            }
        }
        let failed: @Sendable () -> Void = { [weak self] in
            Task {
                try? await Task.sleep(for: .seconds(2))
                await self?.reopen()
            }
        }
        if let port = known.port,
            let same = try? await GatewayListener.open(keys, port: port, name: known.macID, accept: accept, onFailure: failed)
        {
            return same
        }
        return try await GatewayListener.open(keys, port: nil, name: known.macID, accept: accept, onFailure: failed)
    }
}

// MARK: - Connections

extension RemoteGateway {
    private func accept(_ connection: NWConnection) {
        let strangers = sessions.values.count { $0.phone == nil }
        guard sessions.count < Self.maxConnections, strangers < Self.maxStrangers else { return connection.cancel() }
        let id = UUID()
        let channel = RemoteChannel(connection)
        sessions[id] = Session(channel: channel)
        Task {
            try? await serve(id, channel)
            channel.close()
            sessions.removeValue(forKey: id)?.states?.finish()
            report()
        }
    }

    private func serve(_ id: UUID, _ channel: RemoteChannel) async throws {
        try await channel.open(timeout: Self.greetingTimeout)
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let nonce = SymmetricKey(size: .bits256).bytes
        let challenge = Challenge(nonce: nonce, publicKey: mine.publicKey.rawRepresentation)
        let greeting = try await channel.closing(after: Self.greetingTimeout) {
            try await channel.send(ServerMessage.challenge(challenge))
            return try await channel.receive(ClientMessage.self, limit: RemoteProtocol.maxRequest)
        }
        switch greeting {
        case .hello(let hello): try await serve(id, channel, hello, nonce)
        case .pair(let request): try await pair(channel, request, mine, nonce)
        case .request: break
        }
    }

    private func pair(
        _ channel: RemoteChannel, _ request: PairRequest, _ mine: Curve25519.KeyAgreement.PrivateKey, _ nonce: Data
    ) async throws {
        guard request.version == RemoteProtocol.version else { return try await refuse(channel, Self.versionProblem(request.version)) }
        guard let secret = pairing?.secret, pairing?.ask == nil,
            RemoteKeys.isValid(request.proof, secret, nonce: nonce, deviceID: request.deviceID, publicKey: request.publicKey)
        else { return try await refuse(channel, "This code was already used, or its time ran out. Show a new one on your Mac.") }
        let key = try RemoteKeys.deviceKey(
            secret: secret, mine: mine, theirs: request.publicKey, macKey: mine.publicKey.rawRepresentation, phoneKey: request.publicKey)
        let ask = GatewayStatus.PairingAsk(id: UUID(), name: Self.printable(request.deviceName), code: RemoteKeys.checkCode(key))
        // The phone says nothing more while it waits: this read ends when it gives up.
        let gone = Task {
            _ = try? await channel.receive(ClientMessage.self, limit: RemoteProtocol.maxRequest)
            answerPairing(ask.id, allow: false)
        }
        defer { gone.cancel() }
        let allowed = await withCheckedContinuation { answer in
            pairing?.ask = ask
            pairing?.answer = answer
            report()
        }
        // One use, whatever the answer: the code was seen.
        let current = pairing?.secret == secret
        if current { endPairing() }
        guard allowed, current else {
            await reopen()
            return try await refuse(channel, "Your Mac did not allow this iPhone.")
        }
        known.phones.removeAll { $0.id == request.deviceID }
        known.phones.append(PairedPhones.Phone(id: request.deviceID, name: ask.name, key: key.bytes, added: Date()))
        save()
        // The phone connects with its key as soon as it hears this, so the port has to know it first.
        await reopen()
        Self.log.notice("an iPhone was paired")
        try await channel.send(ServerMessage.paired(macName: macName()))
        try? await Task.sleep(for: .milliseconds(200))
    }

    private func refuse(_ channel: RemoteChannel, _ why: String) async throws {
        try await channel.send(ServerMessage.refused(why))
        try? await Task.sleep(for: .milliseconds(200))  // closing at once could drop the words
    }

    private static func versionProblem(_ theirs: Int) -> String {
        "Update VMPane on \(theirs < RemoteProtocol.version ? "this iPhone" : "your Mac") to connect."
    }

    /// A name the phone gave itself: one short printable line.
    static func printable(_ name: String) -> String {
        let scalars = name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) && $0.properties.generalCategory != .format
        }
        let line = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces).prefix(40)
        return line.isEmpty ? "iPhone" : String(line)
    }

    // MARK: - A paired phone

    private func serve(_ id: UUID, _ channel: RemoteChannel, _ hello: Hello, _ nonce: Data) async throws {
        guard hello.version == RemoteProtocol.version else { return try await refuse(channel, Self.versionProblem(hello.version)) }
        guard let index = known.phones.firstIndex(where: { $0.id == hello.deviceID }), let port = known.port,
            RemoteKeys.isValid(hello.proof, SymmetricKey(data: known.phones[index].key), nonce: nonce, deviceID: hello.deviceID)
        else { return try await refuse(channel, "Your Mac no longer knows this iPhone. Pair it again.") }
        known.phones[index].lastSeen = Date()
        let phone = known.phones[index]
        save()
        let (states, continuation) = AsyncStream.makeStream(of: RemoteState.self, bufferingPolicy: .bufferingNewest(1))
        sessions[id]?.phone = phone.id
        sessions[id]?.states = continuation
        report()
        try await channel.send(ServerMessage.welcome(Welcome(macName: macName(), hosts: addresses(), port: port)))
        if let state { continuation.yield(state) }
        let pushing = Task {
            for await state in states {
                guard (try? await channel.send(ServerMessage.state(state))) != nil else { return channel.close() }
            }
        }
        defer { pushing.cancel() }
        while case .request(let request) = try await channel.receive(ClientMessage.self, limit: RemoteProtocol.maxRequest) {
            guard sessions[id]?.requests ?? .max < Self.maxRequests else {
                try await channel.send(ServerMessage.reply(RemoteReply(id: request.id, error: "Your Mac is busy. Try again in a moment.")))
                continue
            }
            sessions[id]?.requests += 1
            Task {
                let reply = await answer(request, phone)
                sessions[id]?.requests -= 1
                try? await channel.send(ServerMessage.reply(reply))
                if request.action == .unpair { await remove(phone.id) }
            }
        }
    }

    private func answer(_ request: RemoteRequest, _ phone: PairedPhones.Phone) async -> RemoteReply {
        if request.action == .unpair { return RemoteReply(id: request.id) }
        // A phone removed a moment ago gets nothing more done.
        guard known.enabled, known.phones.contains(where: { $0.id == phone.id }) else {
            return RemoteReply(id: request.id, error: "Your Mac no longer knows this iPhone.")
        }
        do {
            return RemoteReply(id: request.id, data: try await handler(request.action, phone.name))
        } catch {
            return RemoteReply(id: request.id, error: error.localizedDescription)
        }
    }
}
