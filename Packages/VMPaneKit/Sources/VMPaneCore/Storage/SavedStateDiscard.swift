import Foundation

/// Discarding saved RAM state in two steps. Deleting a state file the size of the guest's memory takes seconds on
/// APFS (4 to 9 s for 4 GiB on a nearly full disk), and a resume clears the state before its start returns, so the
/// files are first moved out of `current/state/` (renames, at once), then deleted off the caller's path.
extension VMBundle {
    static let discardedStatePrefix = ".discarded-state-"

    /// Moves the saved state's files into a new folder at the bundle's top (outside `current/`, which snapshots
    /// clone and swap), the commit marker first: a crash part way leaves no marker, so no start resumes what is
    /// left. A file that cannot be moved is deleted in place. Returns the folder, nil when there was nothing.
    public func moveSavedStateAside() -> URL? {
        let fm = FileManager.default
        let entries = ((try? fm.contentsOfDirectory(at: stateDirectory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { first, _ in first.lastPathComponent == StateMeta.fileName }
        guard !entries.isEmpty else { return nil }
        let aside = url.appendingPathComponent(Self.discardedStatePrefix + UUID().uuidString, isDirectory: true)
        let made = (try? fm.createDirectory(at: aside, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil
        for entry in entries {
            if made, (try? fm.moveItem(at: entry, to: aside.appendingPathComponent(entry.lastPathComponent))) != nil { continue }
            try? fm.removeItem(at: entry)
        }
        return made ? aside : nil
    }

    /// Deletes every folder `moveSavedStateAside` left (this one's, and any a crash left before).
    public func deleteDiscardedState() {
        let fm = FileManager.default
        for entry in (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        where entry.lastPathComponent.hasPrefix(Self.discardedStatePrefix) {
            try? fm.removeItem(at: entry)
        }
    }
}
