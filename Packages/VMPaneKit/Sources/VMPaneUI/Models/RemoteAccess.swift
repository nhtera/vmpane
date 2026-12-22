import Foundation
import Observation
import VMPaneControl
import VMPaneCore
import VMPaneGateway
import VMPaneHost
import VMPaneRemote

/// The library, for the person's paired iPhones: tells the gateway what they show, and does what they ask the way the
/// app itself would.
@MainActor
@Observable
public final class RemoteAccess {
    /// VMPane's kill switch, which the app owns.
    public struct AgentSwitch {
        public var stopped: @MainActor () -> Bool
        public var stop: @MainActor () -> Void
        public var letAct: @MainActor () -> Void

        public init(
            stopped: @escaping @MainActor () -> Bool, stop: @escaping @MainActor () -> Void, letAct: @escaping @MainActor () -> Void
        ) {
            (self.stopped, self.stop, self.letAct) = (stopped, stop, letAct)
        }
    }

    public private(set) var status = GatewayStatus()
    /// What phones answered, newest first.
    private(set) var answered: [RemoteAnswer] = []

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let agents: AgentSwitch
    @ObservationIgnored private let macName: @Sendable () -> String
    @ObservationIgnored private var gateway: RemoteGateway?

    public init(store: LibraryStore, agents: AgentSwitch, macName: @escaping @Sendable () -> String = RemoteAccess.thisMac) {
        (self.store, self.agents, self.macName) = (store, agents, macName)
    }

    /// This Mac's name, as in System Settings.
    public nonisolated static func thisMac() -> String { Host.current().localizedName ?? "Mac" }

    /// Starts serving paired iPhones, when the person lets them connect.
    public func start(paths: VMPanePaths) {
        guard gateway == nil else { return }
        let gateway = RemoteGateway(paths: paths, macName: macName) { [weak self] action, phone in
            guard let self else { throw RemoteError("VMPane is quitting.") }
            return try await self.perform(action, phone: phone)
        }
        self.gateway = gateway
        Task { [weak self] in
            for await status in gateway.updates { self?.status = status }
        }
        Task { await gateway.start() }
        follow()
    }

    public func setEnabled(_ enabled: Bool) { Task { await gateway?.setEnabled(enabled) } }
    public func beginPairing() { Task { await gateway?.beginPairing() } }
    public func cancelPairing() { Task { await gateway?.cancelPairing() } }
    public func answerPairing(_ id: UUID, allow: Bool) { Task { await gateway?.answerPairing(id, allow: allow) } }
    public func remove(_ phone: UUID) { Task { await gateway?.remove(phone) } }

    // MARK: - What phones show

    /// Sends the state now, and again a moment after something in it changed (changes come in bursts).
    private func follow() {
        let now = withObservationTracking {
            self.state()
        } onChange: { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                self?.follow()
            }
        }
        Task { await gateway?.show(now) }
    }

    func state() -> RemoteState {
        RemoteState(macName: macName(), agentsStopped: agents.stopped(), machines: store.rows.map(machine), answered: answered)
    }

    private func machine(_ row: LibraryStore.Row) -> RemoteMachine {
        let stopped = row.state == nil || row.state == .stopped
        var state = RemoteMachine.RunState(rawValue: (row.state ?? .stopped).rawValue) ?? .unknown
        if row.suspended, stopped { state = .suspended }
        var agent: RemoteAgent?
        if let activity = store.agentActivities[row.id], activity.visible {
            agent = RemoteAgent(
                name: activity.client ?? "An AI agent", acting: activity.acting, takenOver: activity.takenOver, current: activity.current,
                level: activity.level.title,
                recent: activity.recent.map { RemoteAgent.Action(what: $0.what, ok: $0.ok, when: $0.when) })
        }
        return RemoteMachine(
            id: row.id, name: row.name, os: row.os?.rawValue, state: state, note: row.error ?? (stopped ? nil : row.install?.message),
            thumbnailDate: row.thumbnailDate, agent: agent,
            question: store.agentQuestions[row.id].map {
                RemoteQuestion(id: $0.id, title: $0.title, detail: $0.detail, expires: $0.expires)
            })
    }

    // MARK: - What phones ask

    func perform(_ action: RemoteAction, phone: String) async throws -> Data? {
        do {
            switch action {
            case .picture(let vm, let maxEdge): return try await picture(vm, maxEdge)
            case .start, .suspend, .shutDown, .snapshot: try await power(action, phone)
            case .answer(let vm, let question, let allow): try await answer(vm, question, allow)
            case .takeOver(let vm): try await agent(.vmAgentTakeOver, vm)
            case .resumeAgents(let vm): try await agent(.vmAgentResume, vm)
            case .stopAgents(let vm): try await agent(.vmAgentStop, vm)
            case .stopAllAgents: agents.stop()
            case .letAgentsAct: agents.letAct()
            case .unpair: break  // the gateway's own
            }
            return nil
        } catch let error as RPCError {
            throw RemoteError(error.message)
        }
    }

    private func row(_ id: UUID) throws -> LibraryStore.Row {
        guard let row = store.row(id) else { throw RemoteError("This VM is no longer in your Mac's library.") }
        return row
    }

    private func power(_ action: RemoteAction, _ phone: String) async throws {
        switch action {
        case .start(let vm):
            let row = try row(vm)
            if row.state == .paused { return try await store.run(.resume, on: vm) }
            // Without its window, which nobody at the Mac asked for.
            if !row.isRunning { try await store.run(.start(headless: true), on: vm, atThisMac: false) }
        case .suspend(let vm):
            _ = try await store.links.call(row(vm).id, ControlMethod.vmSuspend.rawValue, params: nil, timeout: .seconds(300))
        case .shutDown(let vm):
            _ = try await store.links.call(
                row(vm).id, ControlMethod.vmStop.rawValue, params: ["mode": "graceful"], timeout: .seconds(150))
        case .snapshot(let vm):
            let row = try row(vm)
            let name = "From \(phone), \(Date().formatted(date: .abbreviated, time: .shortened))"
            if row.state != nil {
                let params: JSONValue = ["name": .string(name), "kind": row.isRunning ? "live" : "disk"]
                _ = try await store.links.call(vm, ControlMethod.vmSnapshotCreate.rawValue, params: params, timeout: .seconds(300))
            } else {
                let ops = LibraryOps(library: store.library, identity: .ui)
                _ = try await Blocking.run { try ops.createSnapshot(named: name, in: VMBundle.open(row.bundleURL)) }
            }
        default: break
        }
    }

    private func picture(_ vm: UUID, _ maxEdge: Int) async throws -> Data? {
        let row = try row(vm)
        if row.state == .running || row.state == .paused {
            let params: JSONValue = ["maxEdge": .int(Int64(min(max(maxEdge, 160), 1280)))]
            let shot = try await store.links.call(vm, ControlMethod.vmScreenshot.rawValue, params: params)
            return shot["dataB64"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        }
        guard let url = row.thumbnail else { return nil }
        return await Blocking.run { try? Data(contentsOf: url) }
    }

    private func agent(_ method: ControlMethod, _ vm: UUID) async throws {
        _ = try await store.links.call(row(vm).id, method.rawValue, params: nil)
    }

    private func answer(_ vm: UUID, _ id: UUID, _ allow: Bool) async throws {
        let question = store.agentQuestions[vm]
        do {
            _ = try await store.links.call(
                row(vm).id, ControlMethod.vmAgentAnswer.rawValue, params: ["id": .string(id.uuidString), "allow": .bool(allow)])
        } catch let error as RPCError where error.code == ControlErrorCode.invalidState.rawValue {
            throw RemoteError("This was already answered, or its time ran out.")
        }
        guard let question, question.id == id else { return }
        let answer = RemoteAnswer(id: id, title: question.title, detail: String(question.detail.prefix(200)), allowed: allow, when: Date())
        answered = Array(([answer] + answered).prefix(10))
    }
}
