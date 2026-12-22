import CryptoKit
import Foundation
import Network
import Security

/// Why a connection to the Mac ended or could not be made, in words for the person.
public struct RemoteError: Error, Sendable, Equatable, LocalizedError {
    public var message: String
    /// The Mac answered and said no, so trying again changes nothing.
    public var refused: Bool

    public init(_ message: String, refused: Bool = false) { (self.message, self.refused) = (message, refused) }

    public var errorDescription: String? { message }

    static let closed = RemoteError("The connection to your Mac ended.")
    /// Something answered at the Mac's address but does not hold the key this iPhone uses.
    static let unknownKey = RemoteError(
        "Your Mac did not accept this iPhone. Pair it again in VMPane's Settings on your Mac.", refused: true)
}

/// TLS with keys both ends already share (from pairing) instead of certificates: neither end completes the handshake
/// with a stranger.
public enum RemoteTLS {
    public struct Key: Sendable {
        public var identity: String
        public var secret: SymmetricKey

        public init(identity: String, secret: SymmetricKey) { (self.identity, self.secret) = (identity, secret) }
    }

    /// The identity of the QR code's secret; a paired phone's is its id.
    public static let pairingIdentity = "pairing"

    public static func parameters(_ keys: [Key]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        for key in keys {
            // Never the key itself on two layers: TLS gets one derived for it, the proofs use the original.
            let secret = HKDF<SHA256>.deriveKey(inputKeyMaterial: key.secret, info: Data("vmpane remote tls".utf8), outputByteCount: 32)
            sec_protocol_options_add_pre_shared_key(
                options, dispatchData(secret.bytes) as __DispatchData, dispatchData(Data(key.identity.utf8)) as __DispatchData)
        }
        // Network.framework offers pre-shared keys with TLS 1.2 only.
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        if let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(options, suite)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        return NWParameters(tls: tls, tcp: tcp)
    }

    private static func dispatchData(_ data: Data) -> DispatchData {
        data.withUnsafeBytes { DispatchData(bytes: $0) }
    }
}

/// One connection: messages in order, each a 4-byte big-endian length and that many bytes of JSON.
public final class RemoteChannel: Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.vmpane.remote.channel")

    public init(_ connection: NWConnection) { self.connection = connection }

    /// Returns once the TLS handshake is done.
    public func open(timeout: Duration) async throws {
        let (states, state) = AsyncStream.makeStream(of: NWConnection.State.self)
        connection.stateUpdateHandler = { state.yield($0) }
        connection.start(queue: queue)
        do {
            try await closing(after: timeout) {
                for await state in states {
                    switch state {
                    case .ready: return
                    case .failed(.tls), .waiting(.tls): throw RemoteError.unknownKey
                    case .failed, .cancelled: throw RemoteError.closed
                    default: continue  // `waiting`: no route yet; the timeout decides
                    }
                }
                throw RemoteError.closed
            }
        } catch {
            close()
            throw error
        }
    }

    public func close() { connection.cancel() }

    /// Runs `body`, closing the connection (which ends any send or receive in it) when it takes longer.
    public func closing<T: Sendable>(after timeout: Duration, _ body: @Sendable () async throws -> T) async throws -> T {
        let connection = connection
        let closer = Task {
            try await Task.sleep(for: timeout)
            connection.cancel()
        }
        defer { closer.cancel() }
        return try await body()
    }

    public func send(_ message: some Encodable & Sendable) async throws {
        let body = try Self.encoder().encode(message)
        guard body.count <= RemoteProtocol.maxMessage else { throw RemoteError("That is too large to send.") }
        let count = UInt32(body.count)
        let header = Data([UInt8(count >> 24 & 0xFF), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)])
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: header + body,
                completion: .contentProcessed { error in
                    if error != nil { done.resume(throwing: RemoteError.closed) } else { done.resume() }
                })
        }
    }

    public func receive<Message: Decodable & Sendable>(
        _ type: Message.Type, limit: Int = RemoteProtocol.maxMessage
    ) async throws -> Message {
        let count = try await read(4).reduce(0) { $0 << 8 | Int($1) }
        guard count > 0, count <= limit else {
            close()
            throw RemoteError("The other side sent something VMPane does not understand.")
        }
        let body = try await read(count)
        do {
            return try Self.decoder().decode(type, from: body)
        } catch {
            close()
            throw RemoteError("The other side sent something VMPane does not understand. Update VMPane on your Mac and iPhone.")
        }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                if let data, data.count == count { done.resume(returning: data) } else { done.resume(throwing: RemoteError.closed) }
            }
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
