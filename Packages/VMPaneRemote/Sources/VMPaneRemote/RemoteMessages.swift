import Foundation

/// The protocol between the Mac app and the iPhone app (`docs/remote-protocol.md`).
public enum RemoteProtocol {
    public static let version = 1
    /// The Bonjour service type; the service's name is the Mac's random id, so the network learns no names.
    public static let serviceType = "_vmpane._tcp"
    /// The largest message a phone sends, and a Mac.
    public static let maxRequest = 16 << 10
    public static let maxMessage = 4 << 20
}

/// What the Mac sends.
public enum ServerMessage: Codable, Sendable, Equatable {
    /// The first message on every connection.
    case challenge(Challenge)
    /// The phone is known: states follow.
    case welcome(Welcome)
    /// The person at the Mac allowed the pairing.
    case paired(macName: String)
    /// The connection ends, and why, in words for the person.
    case refused(String)
    case state(RemoteState)
    case reply(RemoteReply)
}

/// Where the Mac is now, for the phone to keep: its addresses may have changed since the pairing.
public struct Welcome: Codable, Sendable, Equatable {
    public var macName: String
    public var hosts: [String]
    public var port: UInt16
    /// The Mac's clock: its times (when a question runs out) are read against it, not the phone's.
    public var now: Date

    public init(macName: String, hosts: [String], port: UInt16, now: Date = Date()) {
        (self.macName, self.hosts, self.port, self.now) = (macName, hosts, port, now)
    }
}

/// What the phone sends.
public enum ClientMessage: Codable, Sendable, Equatable {
    case hello(Hello)
    case pair(PairRequest)
    case request(RemoteRequest)
}

public struct Challenge: Codable, Sendable, Equatable {
    public var version: Int
    /// Random, new for every connection: a recorded proof is worth nothing on another one.
    public var nonce: Data
    /// The Mac's X25519 key for this connection, used when pairing.
    public var publicKey: Data

    public init(version: Int = RemoteProtocol.version, nonce: Data, publicKey: Data) {
        (self.version, self.nonce, self.publicKey) = (version, nonce, publicKey)
    }
}

public struct Hello: Codable, Sendable, Equatable {
    public var version: Int
    public var deviceID: UUID
    public var proof: Data

    public init(version: Int = RemoteProtocol.version, deviceID: UUID, proof: Data) {
        (self.version, self.deviceID, self.proof) = (version, deviceID, proof)
    }
}

public struct PairRequest: Codable, Sendable, Equatable {
    public var version: Int
    public var deviceID: UUID
    public var deviceName: String
    public var publicKey: Data
    public var proof: Data

    public init(version: Int = RemoteProtocol.version, deviceID: UUID, deviceName: String, publicKey: Data, proof: Data) {
        (self.version, self.deviceID, self.deviceName) = (version, deviceID, deviceName)
        (self.publicKey, self.proof) = (publicKey, proof)
    }
}

public struct RemoteRequest: Codable, Sendable, Equatable {
    public var id: Int
    public var action: RemoteAction

    public init(id: Int, action: RemoteAction) { (self.id, self.action) = (id, action) }
}

public struct RemoteReply: Codable, Sendable, Equatable {
    public var id: Int
    /// Why it failed, in words for the person; nil when it worked.
    public var error: String?
    public var data: Data?

    public init(id: Int, error: String? = nil, data: Data? = nil) { (self.id, self.error, self.data) = (id, error, data) }
}

/// Everything a paired iPhone may ask for. What is not here (deleting a VM, changing its settings or an agent's level)
/// stays at the Mac.
public enum RemoteAction: Codable, Sendable, Equatable {
    /// Starts the VM, or resumes a suspended or paused one.
    case start(vm: UUID)
    case suspend(vm: UUID)
    case shutDown(vm: UUID)
    case snapshot(vm: UUID)
    /// The VM's screen now, or its last picture when it is not running: PNG, at most `maxEdge` pixels wide or high.
    case picture(vm: UUID, maxEdge: Int)
    case answer(vm: UUID, question: UUID, allow: Bool)
    case takeOver(vm: UUID)
    case resumeAgents(vm: UUID)
    case stopAgents(vm: UUID)
    case stopAllAgents
    case letAgentsAct
    /// The Mac forgets this iPhone.
    case unpair
}

/// The Mac's VMs and agents as the phone shows them: sent whole whenever something in it changes.
public struct RemoteState: Codable, Sendable, Equatable {
    public var macName: String
    /// VMPane's kill switch is on.
    public var agentsStopped: Bool
    public var machines: [RemoteMachine]
    /// What this Mac's person answered from a phone lately, newest first.
    public var answered: [RemoteAnswer]

    public init(macName: String, agentsStopped: Bool = false, machines: [RemoteMachine] = [], answered: [RemoteAnswer] = []) {
        (self.macName, self.agentsStopped, self.machines, self.answered) = (macName, agentsStopped, machines, answered)
    }
}

public struct RemoteMachine: Codable, Sendable, Equatable, Identifiable {
    /// A phone shows a state it does not know as "Unknown", not as an error.
    public enum RunState: String, Codable, Sendable {
        case stopped, suspended, starting, running, paused, suspending, stopping, error, unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public var id: UUID
    public var name: String
    /// "macos", "linux", "windows", or nil when its config cannot be read.
    public var os: String?
    public var state: RunState
    /// What an install is doing now, or why the VM cannot be opened.
    public var note: String?
    public var thumbnailDate: Date?
    public var agent: RemoteAgent?
    public var question: RemoteQuestion?

    public init(
        id: UUID, name: String, os: String?, state: RunState, note: String? = nil, thumbnailDate: Date? = nil,
        agent: RemoteAgent? = nil, question: RemoteQuestion? = nil
    ) {
        (self.id, self.name, self.os, self.state) = (id, name, os, state)
        (self.note, self.thumbnailDate, self.agent, self.question) = (note, thumbnailDate, agent, question)
    }
}

public struct RemoteAgent: Codable, Sendable, Equatable {
    public struct Action: Codable, Sendable, Equatable {
        public var what: String
        public var ok: Bool
        public var when: Date

        public init(what: String, ok: Bool, when: Date) { (self.what, self.ok, self.when) = (what, ok, when) }
    }

    /// The name the agent gave itself.
    public var name: String
    public var acting: Bool
    public var takenOver: Bool
    public var current: String?
    /// The level the VM allows agents, in VMPane's words ("Run commands").
    public var level: String
    public var recent: [Action]

    public init(name: String, acting: Bool, takenOver: Bool, current: String? = nil, level: String, recent: [Action] = []) {
        (self.name, self.acting, self.takenOver) = (name, acting, takenOver)
        (self.current, self.level, self.recent) = (current, level, recent)
    }
}

public struct RemoteQuestion: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var title: String
    public var detail: String
    /// When no answer becomes a no.
    public var expires: Date

    public init(id: UUID, title: String, detail: String, expires: Date) {
        (self.id, self.title, self.detail, self.expires) = (id, title, detail, expires)
    }
}

public struct RemoteAnswer: Codable, Sendable, Equatable, Identifiable {
    /// The question's id.
    public var id: UUID
    public var title: String
    public var detail: String
    public var allowed: Bool
    public var when: Date

    public init(id: UUID, title: String, detail: String, allowed: Bool, when: Date) {
        (self.id, self.title, self.detail, self.allowed, self.when) = (id, title, detail, allowed, when)
    }
}
