import VMPaneControl

/// Seamless mode's word to the person when Windows needs them where no window shows it (Phase 4): a restart that
/// updates wait for, or the system drive nearly full. Pure: the helper feeds it what `system.status` says now and
/// then, and posts what it answers. Each is said when it starts, and again a day later if it still holds.
public struct SeamlessAttention: Sendable {
    public enum Notice: Equatable, Sendable {
        case restartForUpdates
        case lowDisk(freeBytes: UInt64)

        /// The notification's title and body.
        public var text: (title: String, body: String) {
            switch self {
            case .restartForUpdates:
                return ("Windows needs a restart", "Updates are waiting to finish. Restart Windows from its Start menu when it suits you.")
            case .lowDisk(let free):
                let gigabytes = Double(free) / 1_000_000_000
                return ("Windows is running out of disk space", String(format: "%.1f GB left on its system drive.", gigabytes))
            }
        }
    }

    /// Less than this free (bytes, or this share of the drive, whichever is less) is low.
    public static let lowBytes: UInt64 = 5 << 30
    public static let lowShare = 0.05
    public static let again: Duration = .seconds(24 * 3600)

    private var said: [String: ContinuousClock.Instant] = [:]

    public init() {}

    /// The notices to post for `status` seen at `now`.
    public mutating func observe(_ status: AgentSystemStatus, at now: ContinuousClock.Instant) -> [Notice] {
        var notices: [Notice] = []
        let threshold = min(Self.lowBytes, UInt64(Double(status.diskTotalBytes) * Self.lowShare))
        let low = status.diskTotalBytes > 0 && status.diskFreeBytes < threshold
        if note("restart", holds: status.rebootPending, at: now) { notices.append(.restartForUpdates) }
        if note("disk", holds: low, at: now) { notices.append(.lowDisk(freeBytes: status.diskFreeBytes)) }
        return notices
    }

    private mutating func note(_ key: String, holds: Bool, at now: ContinuousClock.Instant) -> Bool {
        guard holds else {
            said[key] = nil
            return false
        }
        if let last = said[key], now - last < Self.again { return false }
        said[key] = now
        return true
    }
}
