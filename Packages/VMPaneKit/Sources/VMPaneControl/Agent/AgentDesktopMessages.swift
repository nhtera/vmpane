import Foundation
import VMPaneCore

// MARK: notifications and the notification area (seamless mode, Windows guests)

extension AgentMethod {
    /// A restart that updates wait for, and the system drive's space (`AgentCap.systemStatus`, Windows guests).
    public static let systemStatus = "system.status"
}

extension AgentCap {
    /// `system.status` (Windows guests).
    public static let systemStatus = "system.status"
}

/// `system.status`: what Windows needs of the person.
public struct AgentSystemStatus: Codable, Equatable, Sendable {
    public var rebootPending: Bool
    public var diskFreeBytes: UInt64
    public var diskTotalBytes: UInt64

    public init(rebootPending: Bool, diskFreeBytes: UInt64, diskTotalBytes: UInt64) {
        self.rebootPending = rebootPending
        self.diskFreeBytes = diskFreeBytes
        self.diskTotalBytes = diskTotalBytes
    }
}

/// A notification-area icon. The name and picture are the guest's: untrusted (cleaned and capped; a picture that
/// is no PNG is dropped).
public struct AgentTrayItem: Codable, Equatable, Sendable {
    public var index: UInt32
    public var name: String
    /// A PNG.
    public var png: Data?

    public init(index: UInt32, name: String, png: Data? = nil) {
        self.index = index
        self.name = name
        self.png = png
    }

    enum CodingKeys: String, CodingKey { case index, name, png }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        index = try values.decode(UInt32.self, forKey: .index)
        name = GuestText.clean(try values.decodeIfPresent(String.self, forKey: .name) ?? "", maxLength: AgentLimits.windowMaxTitle)
        let encoded = try values.decodeIfPresent(String.self, forKey: .png).flatMap { $0.count <= 64 << 10 ? $0 : nil }
        png = encoded.flatMap { Data(base64Encoded: $0) }.flatMap { $0.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? $0 : nil }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(index, forKey: .index)
        try values.encode(name, forKey: .name)
        try values.encodeIfPresent(png?.base64EncodedString(), forKey: .png)
    }
}

public struct AgentTrayList: Codable, Equatable, Sendable {
    public var items: [AgentTrayItem]
}

/// A toast Windows showed. Every string is the guest's: untrusted, cleaned and capped.
public struct AgentGuestNotification: Codable, Equatable, Sendable {
    /// The app that sent it, by its AppUserModelID (an `apps.list` id).
    public var app: String
    public var title: String
    public var body: String

    public init(app: String, title: String, body: String = "") {
        self.app = app
        self.title = title
        self.body = body
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        app = GuestText.clean(try values.decodeIfPresent(String.self, forKey: .app) ?? "", maxLength: 1024)
        title = GuestText.clean(try values.decodeIfPresent(String.self, forKey: .title) ?? "", maxLength: 512)
        // Line breaks kept between the body's lines, each line cleaned.
        let body = try values.decodeIfPresent(String.self, forKey: .body) ?? ""
        self.body = String(
            body.split(separator: "\n", omittingEmptySubsequences: false).prefix(16)
                .map { GuestText.clean(String($0), maxLength: 512) }.joined(separator: "\n").prefix(1024))
    }
}
