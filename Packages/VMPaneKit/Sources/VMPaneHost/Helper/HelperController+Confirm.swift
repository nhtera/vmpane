import Foundation
import VMPaneControl
import VMPaneCore

/// What an agent wants, for the person to allow or deny.
public struct ConfirmationRequest: Sendable, Equatable {
    /// "Claude Code wants to run a command in Ubuntu".
    public let title: String
    /// The command, or what is restored or deleted.
    public let detail: String

    public init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }
}

/// Asking before an agent runs a command, goes back to a snapshot, or does an admin action (`mcp.confirmExec`, on
/// by default). The helper app shows the question; no answer within a minute is a no, and so is a helper that
/// cannot ask.
extension HelperController {
    /// The helper app's way of asking (a dialog); nil: nobody can answer, so nothing is allowed.
    /// `dismiss` closes an open question at once (the kill switch).
    public func setConfirmationPresenter(
        _ presenter: @escaping @Sendable (ConfirmationRequest) async -> Bool, dismiss: @escaping @Sendable () async -> Void
    ) {
        confirmationPresenter = presenter
        confirmationDismiss = dismiss
    }

    /// What to ask about `request`, if anything.
    func confirmation(for request: RPCRequest, _ caller: CallerIdentity) -> ConfirmationRequest? {
        guard caller.identity != .ui, caller.identity != .operator, config.mcp.confirmExec else { return nil }
        let who = Self.who(caller)
        let params = request.params
        switch request.method {
        case ControlMethod.agentExec.rawValue:
            let command =
                params?["shell"]?.stringValue
                ?? params?["argv"].map { value -> String in
                    guard case .array(let parts) = value else { return "" }
                    return parts.compactMap(\.stringValue).joined(separator: " ")
                } ?? "?"
            let admin = params?["as"] == "admin" ? " as administrator" : ""
            let input = params?["input"]?.stringValue.map { "\n\n— with this input —\n" + String($0.prefix(4096)) } ?? ""
            return ConfirmationRequest(title: "\(who) wants to run a command\(admin) in \(config.name)", detail: command + input)
        case ControlMethod.vmSnapshotRestore.rawValue:
            return ConfirmationRequest(
                title: "\(who) wants to restore a snapshot of \(config.name)", detail: "What changed since the snapshot will be lost.")
        case ControlMethod.vmSnapshotDelete.rawValue:
            return ConfirmationRequest(
                title: "\(who) wants to delete a snapshot of \(config.name)", detail: "You can no longer go back to that snapshot.")
        case ControlMethod.vmStop.rawValue where params?["mode"] == "force":
            return ConfirmationRequest(title: "\(who) wants to force \(config.name) to stop", detail: "Unsaved work in it will be lost.")
        case ControlMethod.vmStop.rawValue, ControlMethod.helperShutdown.rawValue:
            return ConfirmationRequest(title: "\(who) wants to shut down \(config.name)", detail: "Unsaved work in it may be lost.")
        default:
            return nil
        }
    }

    /// The agent as the person is told about it. The client names itself: one line, printable, short, so it cannot
    /// pose as VMPane's own text.
    static func who(_ caller: CallerIdentity) -> String {
        printableName(caller).map { "“\($0)” (an AI agent)" } ?? "An AI agent"
    }

    /// The client's name for itself: one line, printable, at most 40 characters; nil when it gave none.
    static func printableName(_ caller: CallerIdentity) -> String? {
        let claimed = caller.claimedClient?.replacingOccurrences(of: " (claimed)", with: "") ?? ""
        let printable = String(String.UnicodeScalarView(claimed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces).prefix(40)
        return printable.isEmpty ? nil : String(printable)
    }

    /// What an agent's call must pass after the policy, in order: input that travels with a confirmed command,
    /// the person's answer, the session's undo snapshot, and the kill switch once more (both waits can be long, and
    /// agents may have been stopped meanwhile: a call the switch stopped stays stopped, even when the app has released
    /// the switch since). A call whose client closed its side meanwhile still goes ahead: it may only have half-closed.
    func agentChecks(_ request: RPCRequest, _ caller: CallerIdentity) async -> RPCError? {
        guard caller.identity != .ui else { return nil }
        let admitted = agentGeneration
        if let refusal = hostPathRefusal(request) { return refusal }
        if caller.identity != .operator, config.mcp.confirmExec, request.method == ControlMethod.agentExec.rawValue,
            request.params?["stdin"] == true
        {
            return RPCError(
                .policyDenied,
                "with \"Ask before an agent runs a command\" on, a command's input goes with it "
                    + "(the input parameter), so the person sees it")
        }
        if let question = confirmation(for: request, caller), await !ask(question) {
            // A question closed by the kill switch or a Take over says so (not "not allowed").
            return agentStopRefusal(since: admitted, caller, method: request.method)
                ?? RPCError(.policyDenied, "the person at this Mac did not allow it (\(question.title))")
        }
        if let refusal = await snapshotBeforeAgentChange(request, caller) { return refusal }
        // Agents may have been stopped, or the person may have taken over, during the waits.
        return agentStopRefusal(since: admitted, caller, method: request.method)
    }

    /// Asks, one question at a time and never while agents are stopped, with the timeout; false when nobody
    /// can answer. At the timeout the question is closed and the answer is no, whether or not the presenter
    /// gives up (a modal dialog does not end when its task is cancelled).
    func ask(_ question: ConfirmationRequest) async -> Bool {
        guard let presenter = confirmationPresenter else { return false }
        while confirming { try? await Task.sleep(for: .milliseconds(100)) }
        guard !killSwitchEngaged, !activity.takenOver else { return false }
        confirming = true
        defer { confirming = false }
        // The person's answer in the window (`here`) or through the app, or nil at the timeout: whichever comes first.
        let (answers, answer) = AsyncStream.makeStream(of: Answer.self)
        let asking = Task { answer.yield(Answer(allowed: await presenter(question), here: true)) }
        let timeout = confirmationTimeout
        openQuestion = OpenQuestion(
            request: question, expires: Date().addingTimeInterval(timeout / .seconds(1)),
            answer: { answer.yield(Answer(allowed: $0, here: false)) })
        broadcastAgentQuestion()
        defer {
            openQuestion = nil
            broadcastAgentQuestion()
        }
        let timing = Task {
            try? await Task.sleep(for: timeout)
            answer.yield(Answer(allowed: nil, here: false))
        }
        var first = answers.makeAsyncIterator()
        let given = await first.next()
        timing.cancel()
        answer.finish()
        if given?.here != true {
            asking.cancel()
            await confirmationDismiss?()
        }
        return given?.allowed ?? false
    }

    private struct Answer: Sendable {
        /// nil: nobody answered in time.
        let allowed: Bool?
        /// Given in the VM's window, which has closed the question itself.
        let here: Bool
    }

    // MARK: - Answering through the app

    /// A question nobody has answered yet.
    struct OpenQuestion: Sendable {
        let id = UUID()
        let request: ConfirmationRequest
        let expires: Date
        let answer: @Sendable (Bool) -> Void
    }

    private struct AnswerParams: Decodable {
        var id: UUID
        var allow: Bool
    }

    /// `vm.agent.question`: the question on screen now, if any.
    func agentQuestion() -> JSONValue {
        guard let open = openQuestion else { return [:] }
        return [
            "question": [
                "id": .string(open.id.uuidString), "title": .string(open.request.title), "detail": .string(open.request.detail),
                "expiresAt": .string(open.expires.formatted(.iso8601)),
            ]
        ]
    }

    /// `vm.agent.answer`: only the question it names, so a late answer never decides the next one.
    func answerQuestion(_ params: JSONValue?) -> Result<JSONValue, RPCError> {
        RPCParams.decode(AnswerParams.self, from: params).flatMap { params in
            guard let open = openQuestion, open.id == params.id else {
                return .failure(RPCError(.invalidState, "this question was already answered, or its time ran out"))
            }
            openQuestion = nil
            open.answer(params.allow)
            Self.log.notice(
                "the person answered an agent's question through the app: \(params.allow ? "allowed" : "denied", privacy: .public)")
            return .success([:])
        }
    }

    /// To the app's connections only, as with agents' activity.
    func broadcastAgentQuestion() {
        guard let server else { return }
        let question = agentQuestion()
        for connection in server.activeConnections where identities[ObjectIdentifier(connection)]?.identity == .ui {
            connection.notify(topic: "vm", method: ControlNotification.agentQuestion.rawValue, params: question)
        }
    }
}
