import Foundation
import LocalAuthentication
import Observation
import VMPaneRemote

/// The Macs this iPhone is paired with, and what waits for the person across them.
@MainActor
@Observable
final class PhoneModel {
    enum PairingStart: Identifiable {
        case scan
        /// The code was opened with the Camera app.
        case offered(PairingOffer)

        var id: String {
            switch self {
            case .scan: "scan"
            case .offered(let offer): offer.url?.absoluteString ?? "offer"
            }
        }
    }

    /// A question an agent's request waits on, and where.
    struct Waiting: Identifiable, Equatable {
        let mac: UUID
        let macName: String
        let vm: UUID
        let vmName: String
        let question: RemoteQuestion
        var id: UUID { question.id }

        static func == (lhs: Waiting, rhs: Waiting) -> Bool { lhs.id == rhs.id }
    }

    private(set) var links: [MacLink] = []
    /// The question on screen.
    var reviewing: Waiting?
    var pairing: PairingStart?
    /// Why the last thing asked for failed.
    var problem: String?
    /// Questions already put on screen once: "Later" leaves them in the Agents tab.
    @ObservationIgnored private var shown: Set<UUID> = []
    @ObservationIgnored private var active = false

    init() {
        links = MacKeychain.load().map(link)
    }

    private func link(_ mac: PairedMac) -> MacLink {
        MacLink(mac, moved: { [weak self] in self?.save() }, changed: { [weak self] in self?.followQuestions() })
    }

    private func save() { MacKeychain.save(links.map(\.mac)) }

    // MARK: - Macs

    func connect() {
        active = true
        for link in links { link.start() }
    }

    /// iOS stops the app's connections soon after it leaves the screen, so it ends them itself.
    func disconnect() {
        active = false
        for link in links { link.stop() }
    }

    func add(_ mac: PairedMac) {
        links.first { $0.id == mac.id }?.stop()
        links.removeAll { $0.id == mac.id }
        let new = link(mac)
        links.append(new)
        save()
        if active { new.start() }
    }

    /// Forgets the Mac here, and asks it to forget this iPhone when it can be reached.
    func unpair(_ link: MacLink) async {
        _ = try? await link.request(.unpair)
        link.stop()
        links.removeAll { $0.id == link.id }
        save()
        followQuestions()
    }

    func link(_ mac: UUID) -> MacLink? { links.first { $0.id == mac } }

    // MARK: - Questions

    var waiting: [Waiting] {
        links.flatMap { link in
            link.machines.compactMap { machine in
                machine.question.map {
                    Waiting(mac: link.id, macName: link.name, vm: machine.id, vmName: machine.name, question: $0)
                }
            }
        }
    }

    /// Shows a question as it arrives, and takes it off when it was answered elsewhere or ran out.
    private func followQuestions() {
        let waiting = waiting
        if let current = reviewing, !waiting.contains(current) { reviewing = nil }
        guard reviewing == nil, pairing == nil, let next = waiting.first(where: { !shown.contains($0.id) }) else { return }
        review(next)
    }

    func review(_ next: Waiting) {
        shown.insert(next.id)
        reviewing = next
    }

    /// Whether the answer reached the Mac.
    func answer(_ waiting: Waiting, allow: Bool) async -> Bool {
        if allow, UserDefaults.standard.faceIDToAllow, !(await Self.isOwner("Allow what the agent asked for")) { return false }
        return await perform(.answer(vm: waiting.vm, question: waiting.question.id, allow: allow), on: waiting.mac)
    }

    // MARK: - Asking a Mac

    @discardableResult
    func perform(_ action: RemoteAction, on mac: UUID) async -> Bool {
        guard let link = link(mac) else { return false }
        do {
            try await link.request(action)
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    /// Stops agents on every Mac that can be reached, or lets them act again.
    func setAgentsStopped(_ stopped: Bool) async {
        if !stopped, UserDefaults.standard.faceIDToAllow, !(await Self.isOwner("Let AI agents act again")) { return }
        for link in links where link.isConnected { await perform(stopped ? .stopAllAgents : .letAgentsAct, on: link.id) }
    }

    /// Face ID, Touch ID or the passcode. An iPhone with none of them has nothing to check.
    static func isOwner(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

extension UserDefaults {
    static let faceIDKey = "faceIDToAllow"
    var faceIDToAllow: Bool { object(forKey: Self.faceIDKey) as? Bool ?? true }
}
