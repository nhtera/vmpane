/// Seamless mode's idle rule: with no guest app window shown and nothing at work in the guest (no AI agent, command
/// or transfer) for `limit`, the VM suspends; it resumes when an app is opened. Pure: the helper feeds it what it sees.
public struct SeamlessIdle: Sendable {
    public let limit: Duration
    private var idleSince: ContinuousClock.Instant?

    public init(limit: Duration) {
        self.limit = limit
    }

    /// What was seen at `now`; true when the VM should suspend now (then the rule starts over).
    public mutating func observe(windows: Int, busy: Bool, at now: ContinuousClock.Instant) -> Bool {
        guard windows == 0, !busy, limit > .zero else {
            idleSince = nil
            return false
        }
        guard let since = idleSince else {
            idleSince = now
            return false
        }
        guard now - since >= limit else { return false }
        idleSince = nil
        return true
    }

    /// The VM stopped running (suspended, shut down): idleness counts again from its next start.
    public mutating func reset() {
        idleSince = nil
    }
}
