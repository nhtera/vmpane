import Foundation
import Observation
import UIKit
import VMPaneRemote

/// One paired Mac: keeps a connection to it while the app is on screen, and holds what it last said.
@MainActor
@Observable
final class MacLink: Identifiable {
    enum Status: Equatable {
        case connecting, connected
        /// Trying again; the last reason.
        case offline(String)
        /// The Mac said no: trying again changes nothing.
        case refused(String)
    }

    nonisolated let id: UUID
    private(set) var mac: PairedMac
    private(set) var status: Status = .connecting
    private(set) var state: RemoteState?
    /// The last picture of each VM's screen.
    private(set) var pictures: [UUID: UIImage] = [:]

    /// How far the Mac's clock is behind this iPhone's.
    @ObservationIgnored private var clockOffset: TimeInterval = 0
    @ObservationIgnored private var session: RemoteSession?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let moved: @MainActor () -> Void
    @ObservationIgnored private let changed: @MainActor () -> Void

    /// `moved`: the Mac's name or addresses changed. `changed`: its state did.
    init(_ mac: PairedMac, moved: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        id = mac.id
        self.mac = mac
        self.moved = moved
        self.changed = changed
    }

    var name: String { mac.name }
    var machines: [RemoteMachine] { state?.machines ?? [] }
    var isConnected: Bool { status == .connected }

    /// A time the Mac gave, on this iPhone's clock.
    func local(_ date: Date) -> Date { date.addingTimeInterval(clockOffset) }

    func start() {
        guard task == nil else { return }
        if case .refused = status { status = .connecting }
        task = Task { [weak self] in
            var pause: Duration = .seconds(1)
            while !Task.isCancelled {
                // nil: the Mac refused, or this link is gone.
                guard let connected = await self?.connectOnce() else { return }
                pause = connected ? .seconds(1) : min(pause * 2, .seconds(15))
                try? await Task.sleep(for: pause)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        let session = session
        self.session = nil
        Task { await session?.close() }
        if case .refused = status { return }
        status = .connecting
    }

    /// Connects and follows the Mac until the connection ends. Whether it had connected; nil: the Mac refused.
    private func connectOnce() async -> Bool? {
        do {
            let session = try await RemoteSession.connect(to: mac)
            guard !Task.isCancelled else {
                await session.close()
                return false
            }
            self.session = session
            clockOffset = Date().timeIntervalSince(session.welcome.now)
            keep(session.welcome)
            status = .connected
            for await state in session.states {
                self.state = state
                changed()
            }
            await session.close()
            guard !Task.isCancelled else { return true }
            self.session = nil
            status = .offline("The connection ended.")
            clearQuestions()
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            clearQuestions()
            if let error = error as? RemoteError, error.refused {
                status = .refused(error.message)
                return nil
            }
            status = .offline(error.localizedDescription)
            return false
        }
    }

    /// A question cannot be answered while the Mac cannot be reached.
    private func clearQuestions() {
        guard var state, state.machines.contains(where: { $0.question != nil }) else { return }
        for index in state.machines.indices { state.machines[index].question = nil }
        self.state = state
        changed()
    }

    private func keep(_ welcome: Welcome) {
        guard mac.name != welcome.macName || mac.hosts != welcome.hosts || mac.port != welcome.port else { return }
        mac.name = welcome.macName
        mac.port = welcome.port
        // An address it does not have now (its VPN is off) may be back later.
        mac.hosts = Array((welcome.hosts + mac.hosts.filter { !welcome.hosts.contains($0) }).prefix(8))
        moved()
    }

    @discardableResult
    func request(_ action: RemoteAction) async throws -> Data? {
        guard let session else { throw RemoteError("\(name) is not connected.") }
        return try await session.request(action)
    }

    /// Fetches a new picture of the VM's screen; keeps the last one when there is none.
    func refreshPicture(_ vm: UUID, maxEdge: Int) async {
        guard let data = try? await request(.picture(vm: vm, maxEdge: maxEdge)), let image = UIImage(data: data),
            let ready = await image.byPreparingForDisplay()
        else { return }
        pictures[vm] = ready
    }
}
