import CoreServices
import Foundation
import VMPaneControl
import VMPaneCore

/// `vm.apps.*`: a Windows VM's apps through its agent (`apps.list`, `apps.icon`, `apps.launch`), for seamless mode's
/// Mac apps. A call right after a start or resume waits for the agent and a signed-in user (up to `appsWait`).
extension HelperController {
    static let appsWait: Duration = .seconds(90)

    /// `vm.apps.launch`: the app, guest files, and host files to copy in first (VMPane's own app only).
    private struct LaunchParams: Decodable {
        var id: String
        var files: [String]?
        var hostFiles: [String]?
    }

    private struct IconParams: Decodable {
        var id: String
        var size: UInt32?
    }

    func appsRequest(
        _ method: String, _ params: JSONValue?, from connection: ControlConnection? = nil
    ) async -> Result<JSONValue, RPCError> {
        do {
            switch ControlMethod(rawValue: method) {
            case .vmAppsList?:
                let call = try await appsCall(AgentMethod.appsList, .object([:]))
                return RPCParams.decode(AgentAppsList.self, from: call).flatMap { list in
                    RPCParams.encode(AgentAppsList(apps: Array(list.apps.prefix(512))))
                }
            case .vmAppsIcon?:
                let wanted = try RPCParams.decode(IconParams.self, from: params).get()
                let size = min(max(wanted.size ?? 256, 16), 256)
                let call = try await appsCall(AgentMethod.appsIcon, RPCParams.encode(AgentAppIconParams(id: wanted.id, size: size)).get())
                let icon = try RPCParams.decode(AgentAppIcon.self, from: call).get()
                // Only a real PNG goes on: the guest's bytes are untrusted.
                guard let data = Data(base64Encoded: icon.png), data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else {
                    return .failure(RPCError(.agentUnavailable, "the guest's icon is not a PNG"))
                }
                return .success(.object(["png": .string(data.base64EncodedString())]))
            case .vmAppsLaunch?:
                let wanted = try RPCParams.decode(LaunchParams.self, from: params).get()
                let hostFiles = wanted.hostFiles ?? []
                // Copying the person's files into the guest is theirs to do (Finder's Open With, an operator's
                // `vmpane apps open`), never an agent's.
                let caller = connection.map { identity(of: $0).identity }
                if !hostFiles.isEmpty, caller != .ui, caller != .operator {
                    return .failure(RPCError(.policyDenied, "only VMPane or an operator session opens Mac files in the guest"))
                }
                // A locked guest is signed in first, with the password kept for it (the person's own request).
                if let connection { await signInForPerson(identity(of: connection)) }
                // Open already, with nothing to open: its window comes forward (a Dock click, ⌘-Tab), as a Mac app's does.
                if hostFiles.isEmpty, wanted.files?.isEmpty ?? true, let front = seamlessWindows.windows(ofApp: wanted.id).first {
                    await seamlessActivate(front.id)
                    return .success(.object(["raised": .bool(true)]))
                }
                var launch = AgentAppLaunchParams(id: wanted.id, files: wanted.files ?? [])
                // Only an app the guest lists: a vmpane:// link from anywhere names nothing else.
                let listed = try RPCParams.decode(AgentAppsList.self, from: await appsCall(AgentMethod.appsList, .object([:]))).get()
                guard listed.apps.contains(where: { $0.id == launch.id }) else {
                    return .failure(RPCError(.invalidParams, "the VM has no such app"))
                }
                if !hostFiles.isEmpty { launch.files += try await copyForApp(hostFiles) }
                _ = try await appsCall(AgentMethod.appsLaunch, RPCParams.encode(launch).get())
                return .success(.object([:]))
            default:
                return .failure(RPCError(.methodNotFound, "\(method) is not available in this helper"))
            }
        } catch let error as RPCError {
            return .failure(error)
        } catch {
            return .failure(RPCError(.agentUnavailable, String(describing: error)))
        }
    }

    /// Host files copied into the guest (the drop folder on its desktop) for an app to open: their guest paths.
    private func copyForApp(_ paths: [String]) async throws -> [String] {
        guard paths.count <= 64, paths.allSatisfy({ $0.hasPrefix("/") }) else {
            throw RPCError(.invalidParams, "at most 64 files, by absolute path")
        }
        guard let connection = await agentHub.waitForConnection(timeout: Self.appsWait), let peer = await agentHub.status.peer else {
            throw RPCError(.agentUnavailable, "the guest agent is not connected")
        }
        let copied = try await copyIntoGuest(
            paths.map { URL(fileURLWithPath: $0) }, place: .drop, windows: peer.hello.os == "windows", on: connection)
        return copied.top
    }

    /// An `apps.*` call once the agent is connected with the cap and a user is signed in.
    private func appsCall(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        let deadline = ContinuousClock.now + Self.appsWait
        while true {
            let status = await agentHub.status
            if let connection = await agentHub.connection, status.peer?.hello.caps?.contains(AgentCap.apps) == true {
                do {
                    return try await connection.call(method, params, timeout: .seconds(20)).result
                } catch AgentConnection.ConnectionError.rpc(let error) {
                    // Nobody signed in yet (a resume before the sign-in): wait; anything else is the answer.
                    guard error.code == AgentErrorCode.noSession.rawValue, ContinuousClock.now < deadline else {
                        throw RPCError(.agentUnavailable, error.message)
                    }
                }
            } else if status.peer != nil {
                throw RPCError(.agentUnavailable, "the guest tools are too old for apps: update them")
            }
            guard ContinuousClock.now < deadline else {
                throw RPCError(.agentUnavailable, "the guest agent is not connected")
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// This VM's Mac apps (`AppStubWriter`). Tests and development point them elsewhere: never the person's
    /// ~/Applications from a test run.
    func appStubWriter() -> AppStubWriter {
        let folder =
            ProcessInfo.processInfo.environment["VMPANE_SEAMLESS_APPS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? AppStubWriter.folder(home: FileManager.default.homeDirectoryForCurrentUser, vmName: config.name, vmID: config.id)
        return AppStubWriter(folder: folder, vmID: config.id)
    }

    /// The Mac app of the guest app window `id` belongs to (its name and icon), when it has one.
    public func seamlessAppStub(forWindow id: UInt64) -> AppStubWriter.Stub? {
        guard let window = seamlessWindows.windows[id] else { return nil }
        return appStubWriter().stubs().first { window.belongs(toApp: $0.id) }
    }

    /// App `id`'s windows, top to bottom (minimized ones too).
    public func seamlessWindowsOfApp(_ id: String) -> [UInt64] {
        seamlessWindows.windows(ofApp: id).map(\.id)
    }

    /// The Mac app of the guest app `id` (a toast's sender), when it has one.
    public func seamlessAppStub(forApp id: String) -> AppStubWriter.Stub? {
        appStubWriter().stubs().first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    /// Seamless mode: a Mac app (`AppStubWriter`) for each of the guest's apps, in `~/Applications/VMPane Apps/<VM>`,
    /// new ones with their icon; stubs of apps the guest no longer has go. Run once per agent connection.
    func refreshAppStubs() async {
        guard case .success(let value) = await appsRequest(ControlMethod.vmAppsList.rawValue, nil),
            case .success(let list) = RPCParams.decode(AgentAppsList.self, from: value)
        else { return }
        let writer = appStubWriter()
        let have = writer.existing()
        // New apps, and stubs older than the app host (AppleScript applets) once it is there.
        let renew = AppStubWriter.hostTemplate != nil
        for app in list.apps where have[app.id].map({ renew && !AppStubWriter.isHost($0) }) ?? true {
            var png: Data?
            for size in [256, 128] where png == nil {
                let params: JSONValue = .object(["id": .string(app.id), "size": .int(Int64(size))])
                if case .success(.object(let icon)) = await appsRequest(ControlMethod.vmAppsIcon.rawValue, params),
                    case .string(let encoded)? = icon["png"]
                {
                    png = Data(base64Encoded: encoded)
                }
            }
            do {
                let stub = try writer.write(id: app.id, name: app.name, png: png)
                LSRegisterURL(stub as CFURL, true)
            } catch {
                let why = String(describing: error)
                Self.log.notice("cannot write the Mac app of \(app.name, privacy: .private): \(why, privacy: .public)")
            }
        }
        writer.removeAll(except: Set(list.apps.map(\.id)))
        Self.log.notice("seamless apps: \(list.apps.count) Windows apps as Mac apps")
    }
}
