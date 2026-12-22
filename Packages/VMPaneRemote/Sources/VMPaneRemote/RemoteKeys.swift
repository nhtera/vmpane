import CryptoKit
import Foundation

/// What pairing and signing in compute from the keys, the same on both ends. Only CryptoKit's own primitives.
public enum RemoteKeys {
    /// The key a phone keeps: from a fresh X25519 exchange and the QR code's secret, so it never travels and
    /// someone who later learns the secret cannot work it out.
    public static func deviceKey(
        secret: SymmetricKey, mine: Curve25519.KeyAgreement.PrivateKey, theirs: Data, macKey: Data, phoneKey: Data
    ) throws -> SymmetricKey {
        let shared = try mine.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs))
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: secret.bytes, sharedInfo: Data("vmpane remote device key".utf8) + macKey + phoneKey,
            outputByteCount: 32)
    }

    /// Six digits both screens show while pairing: they differ when the two ends hold different keys.
    public static func checkCode(_ deviceKey: SymmetricKey) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data("vmpane remote check code".utf8), using: deviceKey)
        let number = code.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        let digits = String(number)
        let padded = String(repeating: "0", count: 6 - digits.count) + digits
        return padded.prefix(3) + " " + padded.suffix(3)
    }

    /// Proof that the phone holds `key`, for this connection's `nonce` only.
    public static func proof(_ key: SymmetricKey, nonce: Data, deviceID: UUID, publicKey: Data = Data()) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(nonce, deviceID, publicKey), using: key))
    }

    public static func isValid(_ proof: Data, _ key: SymmetricKey, nonce: Data, deviceID: UUID, publicKey: Data = Data()) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message(nonce, deviceID, publicKey), using: key)
    }

    private static func message(_ nonce: Data, _ deviceID: UUID, _ publicKey: Data) -> Data {
        Data("vmpane remote hello\n\(deviceID.uuidString)\n".utf8) + nonce + publicKey
    }
}

extension SymmetricKey {
    public var bytes: Data { withUnsafeBytes { Data($0) } }
}

/// What the Mac's QR code says: where the Mac is, and a secret good for one pairing within a few minutes.
public struct PairingOffer: Sendable, Equatable {
    public static let scheme = "vmpane-pair"

    /// The Mac's id, which is also its Bonjour name.
    public var macID: UUID
    public var macName: String
    /// Its addresses, the likeliest first; a VPN's (Tailscale) are among them, for use away from home.
    public var hosts: [String]
    public var port: UInt16
    public var secret: Data

    public init(macID: UUID, macName: String, hosts: [String], port: UInt16, secret: Data) {
        (self.macID, self.macName, self.hosts, self.port, self.secret) = (macID, macName, hosts, port, secret)
    }

    public var url: URL? {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = "mac"
        parts.queryItems = [
            URLQueryItem(name: "v", value: String(RemoteProtocol.version)), URLQueryItem(name: "id", value: macID.uuidString),
            URLQueryItem(name: "name", value: macName), URLQueryItem(name: "hosts", value: hosts.joined(separator: ",")),
            URLQueryItem(name: "port", value: String(port)), URLQueryItem(name: "key", value: secret.map(Self.hex).joined()),
        ]
        return parts.url
    }

    /// nil when `text` is not a VMPane pairing code this version understands.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 2048, let parts = URLComponents(string: trimmed), parts.scheme == Self.scheme else { return nil }
        let items = parts.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("v") == String(RemoteProtocol.version), let id = value("id").flatMap(UUID.init(uuidString:)),
            let port = value("port").flatMap(UInt16.init), port > 0, let secret = value("key").flatMap(Self.data(hex:)), secret.count == 32
        else { return nil }
        let hosts = (value("hosts") ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        self.init(
            macID: id, macName: String((value("name") ?? "Mac").prefix(80)), hosts: Array(hosts.prefix(16)), port: port, secret: secret)
    }

    private static func hex(_ byte: UInt8) -> String { (byte < 16 ? "0" : "") + String(byte, radix: 16) }

    private static func data(hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let pair = String(bytes: digits[index...(index + 1)], encoding: .utf8), let byte = UInt8(pair, radix: 16) else {
                return nil
            }
            bytes.append(byte)
        }
        return bytes
    }
}
