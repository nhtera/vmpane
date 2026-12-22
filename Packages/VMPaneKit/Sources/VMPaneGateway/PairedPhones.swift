import CryptoKit
import Foundation
import VMPaneCore

/// The iPhones this Mac knows, whether they may connect, and where the Mac listens: `phones.json` in VMPane's folder,
/// 0600 like the policy key, because it holds each phone's key.
struct PairedPhones: Codable, Sendable, Equatable {
    struct Phone: Codable, Sendable, Equatable {
        var id: UUID
        var name: String
        var key: Data
        var added: Date
        var lastSeen: Date?
    }

    /// This Mac's id for phones, made once.
    var macID = UUID()
    var enabled = false
    /// Kept, so a phone finds the Mac at an address it knows; nil until the first listen.
    var port: UInt16?
    var phones: [Phone] = []

    static func url(_ paths: VMPanePaths) -> URL { paths.root.appendingPathComponent("phones.json") }

    /// A file that cannot be read counts as none: phones then have to be paired again.
    static func load(_ paths: VMPanePaths) -> PairedPhones {
        (try? JSONDecoder().decode(PairedPhones.self, from: Data(contentsOf: url(paths)))) ?? PairedPhones()
    }

    func save(_ paths: VMPanePaths) throws {
        try paths.ensureRoot()
        try DurableWrite.write(JSONEncoder().encode(self), to: Self.url(paths))
    }
}
