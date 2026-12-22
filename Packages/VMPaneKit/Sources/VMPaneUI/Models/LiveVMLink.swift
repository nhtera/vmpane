import Foundation
import VMPaneControl
import VMPaneCore

/// What a VM's helper tells the library: its state, what AI agents are doing on it (`vm.agent.activity`) and
/// asking for (`vm.agent.question`), and its install's stage (`install.progress`; a new subscriber gets the current one at once).
public enum LiveVMEvent: Sendable {
    case state(VMRunState)
    case activity(JSONValue)
    case question(JSONValue)
    case install(JSONValue)
}

/// How the library reaches running VMs: each one's helper, over its control socket.
public protocol LiveVMLink: Sendable {
    /// The VM's state (and agents' activity) now and as it changes, until its helper goes away; nil when no helper runs it.
    func watch(_ vmID: UUID) async -> AsyncStream<LiveVMEvent>?
    /// A control request to the VM's helper.
    func call(_ vmID: UUID, _ method: String, params: JSONValue?) async throws -> JSONValue
    /// The same, for one that takes longer than most.
    func call(_ vmID: UUID, _ method: String, params: JSONValue?, timeout: Duration) async throws -> JSONValue
}

extension LiveVMLink {
    public func call(_ vmID: UUID, _ method: String, params: JSONValue?, timeout: Duration) async throws -> JSONValue {
        try await call(vmID, method, params: params)
    }
}

/// `LiveVMLink` over `HelperDiscovery`.
public struct HelperLinks: LiveVMLink {
    let paths: VMPanePaths

    public init(paths: VMPanePaths) {
        self.paths = paths
    }

    private func connect(_ vmID: UUID) async throws -> HelperDiscovery.Session {
        try await HelperDiscovery.connect(to: vmID, paths: paths, clientName: "VMPane", clientVersion: VMPane.version, kind: "ui")
    }

    public func watch(_ vmID: UUID) async -> AsyncStream<LiveVMEvent>? {
        guard let session = try? await connect(vmID) else { return nil }
        let client = session.client
        guard let info = try? await client.call(ControlMethod.vmInfo.rawValue),
            let first = info["state"]?.stringValue.flatMap(VMRunState.init(rawValue:)),
            (try? await client.call(ControlMethod.eventsSubscribe.rawValue, params: ["topics": ["vm", "install"]])) != nil
        else {
            client.close()
            return nil
        }
        // An older helper has no activity to tell.
        let activity = try? await client.call(ControlMethod.vmAgentActivity.rawValue)
        let question = try? await client.call(ControlMethod.vmAgentQuestion.rawValue)
        return AsyncStream { continuation in
            continuation.yield(.state(first))
            if let activity { continuation.yield(.activity(activity)) }
            if let question { continuation.yield(.question(question)) }
            let task = Task {
                for await note in client.notifications {
                    switch note.method {
                    case ControlNotification.vmStateChanged.rawValue:
                        if let state = note.params?["state"]?.stringValue.flatMap(VMRunState.init(rawValue:)) {
                            continuation.yield(.state(state))
                        }
                    case ControlNotification.agentActivity.rawValue:
                        if let params = note.params { continuation.yield(.activity(params)) }
                    case ControlNotification.agentQuestion.rawValue:
                        if let params = note.params { continuation.yield(.question(params)) }
                    case ControlNotification.installProgress.rawValue:
                        if let params = note.params { continuation.yield(.install(params)) }
                    default:
                        break
                    }
                }
                continuation.finish()  // the helper went away
            }
            continuation.onTermination = { _ in
                task.cancel()
                client.close()
            }
        }
    }

    public func call(_ vmID: UUID, _ method: String, params: JSONValue?) async throws -> JSONValue {
        try await call(vmID, method, params: params, timeout: .seconds(30))
    }

    public func call(_ vmID: UUID, _ method: String, params: JSONValue?, timeout: Duration) async throws -> JSONValue {
        let session = try await connect(vmID)
        defer { session.client.close() }
        return try await session.client.call(method, params: params, timeout: timeout)
    }
}
