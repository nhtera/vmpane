import Foundation
import VMPaneCore

/// The memory balloon before an idle suspend (seamless mode): the guest gives the memory it has free to the
/// balloon, whose pages the saved state then holds as zero pages (written as flags, not bytes), so saving and
/// restoring take less time and disk. Windows' balloon driver does not report free pages on its own (no free page
/// reporting), but its statistics say how much is free. After any restore the balloon goes back to the VM's full
/// memory (a state saved with it inflated would keep it inflated).
enum QEMUBalloon {
    /// The guest keeps at least this much.
    static let floorMiB: Int64 = 1024
    /// Not worth a wait below this.
    static let worthMiB: Int64 = 512

    /// The balloon's target for a guest with `actualMiB` and `freeMiB` free: three quarters of the free memory given
    /// back, never under the floor; nil when that frees too little to matter.
    static func target(actualMiB: Int64, freeMiB: Int64) -> Int64? {
        guard actualMiB > 0, freeMiB > 0 else { return nil }
        let target = max(actualMiB - freeMiB * 3 / 4, floorMiB)
        return actualMiB - target >= worthMiB ? target : nil
    }

    /// Inflates the balloon by what the guest has free, waiting (at most `wait`) for it to get there. Best effort:
    /// a guest without statistics, or anything that fails, leaves memory as it is.
    static func trim(_ qmp: QMPClient, wait: Duration = .seconds(15)) async {
        do {
            guard let device = try await balloonPath(qmp) else { return }
            _ = try await qmp.execute(
                "qom-set", ["path": .string(device), "property": "guest-stats-polling-interval", "value": .int(1)])
            defer {
                let off: [String: JSONValue] = ["path": .string(device), "property": "guest-stats-polling-interval", "value": .int(0)]
                Task { _ = try? await qmp.execute("qom-set", off) }
            }
            try await Task.sleep(for: .milliseconds(2500))
            let stats = try await qmp.execute("qom-get", ["path": .string(device), "property": "guest-stats"])
            guard let free = stats["stats"]?["stat-free-memory"]?.intValue, free > 0,
                let actual = try await qmp.execute("query-balloon")["actual"]?.intValue,
                let target = target(actualMiB: actual >> 20, freeMiB: free >> 20)
            else { return }
            _ = try await qmp.execute("balloon", ["value": .int(target << 20)])
            let deadline = ContinuousClock.now + wait
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(500))
                if let now = try await qmp.execute("query-balloon")["actual"]?.intValue, now >> 20 <= target + 64 { break }
            }
        } catch {
            return
        }
    }

    /// The balloon back at the VM's full memory.
    static func release(_ qmp: QMPClient, memoryMiB: Int) async {
        _ = try? await qmp.execute("balloon", ["value": .int(Int64(memoryMiB) << 20)])
    }

    /// The balloon device's QOM path (it has no id: `-device virtio-balloon-pci`).
    private static func balloonPath(_ qmp: QMPClient) async throws -> String? {
        guard case .array(let children) = try await qmp.execute("qom-list", ["path": "/machine/peripheral-anon"]) else { return nil }
        let balloon = children.first { $0["type"]?.stringValue == "child<virtio-balloon-pci>" }
        return balloon?["name"]?.stringValue.map { "/machine/peripheral-anon/\($0)" }
    }
}
