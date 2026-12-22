import Foundation
import VMPaneCore

extension LibraryStore {
    /// Looks again as soon as a helper starts or ends outside the app (an agent or the command line started its VM),
    /// so paired iPhones hear of what an agent asks there even while no window of the app is open.
    public func followHelpers(paths: VMPanePaths) {
        guard helpersWatch == nil else { return }
        // A helper makes it at its start; the first one may still be to come.
        try? FileManager.default.createDirectory(
            at: paths.runDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = open(paths.runDirectory.path, O_EVTONLY)
        guard folder >= 0 else { return }
        // On the main queue: the handler is this main-actor class's (Swift checks where it runs).
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.helpersDidChange() } }
        source.setCancelHandler { close(folder) }
        source.resume()
        helpersWatch = source
    }

    /// Its files come one after the other, the socket it listens on last: look once they are all there.
    private func helpersDidChange() {
        helpersChanged?.cancel()
        helpersChanged = Task { [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            await self?.reload()
        }
    }
}
