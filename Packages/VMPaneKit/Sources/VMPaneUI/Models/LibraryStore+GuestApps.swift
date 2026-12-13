import Foundation
import VMPaneControl
import VMPaneCore

extension LibraryStore {
    /// Seamless mode's Mac apps (`vmpane://open?vm=…&app=…`): starts the VM in the background when it is not running
    /// (a suspended one resumes), then has it launch the app, with `files` (from Finder) copied in for it to open. A cold start takes a while: the launch is asked again
    /// until the guest tools answer (about three minutes at most).
    public func openGuestApp(vm id: UUID, app: String, name: String? = nil, files: [URL] = []) async {
        guard let row = row(id) else {
            lastError = "That Windows app's VM is no longer in VMPane."
            return
        }
        // The menu bar shows the wait (a start or resume first takes a few seconds).
        let opening = name ?? "a Windows app"
        openingApps[id, default: []].append(opening)
        defer {
            if let index = openingApps[id]?.firstIndex(of: opening) { openingApps[id]?.remove(at: index) }
            if openingApps[id]?.isEmpty == true { openingApps[id] = nil }
        }
        if !row.isRunning { await perform(.start(headless: true), on: id) }
        for attempt in 1...6 {
            do {
                var params: [String: JSONValue] = ["id": .string(app)]
                if !files.isEmpty { params["hostFiles"] = .array(files.map { .string($0.path) }) }
                _ = try await links.call(id, ControlMethod.vmAppsLaunch.rawValue, params: .object(params))
                return
            } catch let error as RPCError where error.code == ControlErrorCode.agentUnavailable.rawValue && attempt < 6 {
                continue
            } catch let error as RPCError {
                lastError = error.message
                return
            } catch {
                guard attempt < 6 else {
                    lastError = String(describing: error)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

extension LibraryStore {
    /// The files a Windows app's Mac app was asked to open: the list it left in the handoff folder under `token`
    /// (read once, then removed; only a fresh list of absolute paths that exist). A `vmpane://` link names only the
    /// token, never a path.
    public nonisolated static func handedOffFiles(token: String, folder: URL) -> [URL] {
        guard UUID(uuidString: token) != nil else { return [] }
        let list = folder.appendingPathComponent(token)
        defer { try? FileManager.default.removeItem(at: list) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: list.path),
            let modified = attributes[.modificationDate] as? Date, Date().timeIntervalSince(modified) < 120,
            let text = try? String(contentsOf: list, encoding: .utf8)
        else { return [] }
        return text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }
            .prefix(64).map { URL(fileURLWithPath: $0) }
    }
}
