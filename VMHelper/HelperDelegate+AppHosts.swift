import AppKit
import Foundation
import IOSurface
import VMPaneHost
import VMPaneQEMU
import VMPaneSpice
import os

private let hostLog = Logger(subsystem: "app.vmpane.mac.vm", category: "seamless")

/// One Mac process per Windows app (off with `VMPANE_SEAMLESS_HOSTS=0`): each app's guest windows are shown by a
/// process of its own (`VMPaneAppHost`, copied and named after the app), so the app has its own Dock tile and ⌘-Tab
/// entry. The helper starts the processes, tells them over a Unix socket where to show which part of the shared
/// frames (IOSurfaces), and hears back what the person does.
@MainActor
final class SeamlessAppHosts {
    static var enabled: Bool { ProcessInfo.processInfo.environment["VMPANE_SEAMLESS_HOSTS"] != "0" }

    private final class Host {
        let app: String
        var process: Process?
        var handle: FileHandle?
        /// The helper's port this process alone holds a send right to, and the port it gave back (the surfaces go
        /// there).
        var port = mach_port_t(MACH_PORT_NULL)
        var remote = mach_port_t(MACH_PORT_NULL)
        /// When the app last had a window: its process quits once it has had none for a while (the guest's window
        /// list can leave a window out for a moment).
        var seen = Date()
        init(app: String) { self.app = app }
    }

    /// A Windows app's name, icon and Mac app (a copy of the app host, when it is one), looked up before its process
    /// starts.
    struct AppIdentity {
        var name: String
        var icon: URL?
        var bundle: URL?
    }

    /// How long an app keeps its process with no window shown.
    static let linger: TimeInterval = 5
    /// Apps whose name and icon are being looked up before their process starts.
    private var identifying: Set<String> = []

    /// The crop windows, whose views take the input of the windows the processes show.
    weak var crops: SeamlessCrops?
    private let socketPath: String
    private var listener: Int32 = -1
    private var hosts: [String: Host] = [:]
    /// Hosts connected but not yet named by their hello (their pid names them).
    private var pending: [FileHandle] = []
    private var surfaces: [IOSurfaceRef] = []
    private var generation: UInt64 = 0
    private var frame = 0
    private var lastLists: [String: [[String: Any]]] = [:]
    private var lastCursor: [String: Any]?
    /// The guest window last raised (its process brings it forward once).
    private var lastFront: UInt64?

    init?() {
        socketPath = NSTemporaryDirectory() + "vmpane-hosts-\(getpid()).sock"
        unlink(socketPath)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8.prefix(MemoryLayout.size(ofValue: address.sun_path) - 1))
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in bytes.enumerated() { raw[i] = b } }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else { return nil }
        chmod(socketPath, 0o600)
        let fd = listener
        let accepted = AsyncStream.makeStream(of: Int32.self)
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return accepted.continuation.finish() }
                accepted.continuation.yield(client)
            }
        }
        Task { [weak self] in
            for await client in accepted.stream { self?.connected(client) }
        }
    }

    func stop() {
        for host in hosts.values { send(["t": "quit"], to: host) }
        close(listener)
        unlink(socketPath)
    }

    // MARK: Frames

    func surfaces(_ surfaces: [IOSurfaceRef]) {
        self.surfaces = surfaces
        generation += 1
        for host in hosts.values { sendSurfaces(to: host) }
    }

    /// The surfaces to a process, as Mach ports (send rights moved to it).
    private func sendSurfaces(to host: Host) {
        guard host.remote != MACH_PORT_NULL, !surfaces.isEmpty else { return }
        let ports = surfaces.map { IOSurfaceCreateMachPort($0) }
        if !HostPorts.send(ports, disposition: Int32(MACH_MSG_TYPE_MOVE_SEND), value: generation, to: host.remote) {
            for port in ports { mach_port_deallocate(mach_task_self_, port) }
        }
    }

    func frame(_ index: Int) {
        frame = index
        for host in hosts.values where host.handle != nil { send(["t": "frame", "i": index], to: host) }
    }

    // MARK: Windows

    /// Shows `windows` (top to bottom, each with its app's key) through their apps' processes; `identify` names an
    /// app (and its icon) from one of its windows before its process starts.
    func show(
        _ windows: [(SeamlessWindow, String)], foreground: UInt64?, geometry: SeamlessGeometry,
        identify: @escaping (UInt64) async -> AppIdentity?
    ) {
        var lists: [String: [[String: Any]]] = [:]
        var firstWindow: [String: SeamlessWindow] = [:]
        let size = geometry.guestSize
        let front = foreground != lastFront ? foreground : nil
        lastFront = foreground
        let covered = SeamlessCrops.covered(windows.map(\.0))
        for (window, app) in windows where !app.isEmpty {
            if firstWindow[app] == nil, !window.minimized { firstWindow[app] = window }
            let frame = geometry.windowFrame(for: window.rect)
            let rect = window.rect
            let crop = [
                rect.minX / size.width, 1 - rect.maxY / size.height, rect.width / size.width, rect.height / size.height,
            ]
            var spec: [String: Any] = [
                "id": NSNumber(value: window.id), "frame": [frame.minX, frame.minY, frame.width, frame.height], "crop": crop,
                "title": window.title, "minimized": window.minimized, "front": window.id == front,
                "covered": covered.contains(window.id),
                "kind": window.kind == .popup ? "popup" : window.kind == .dialog ? "dialog" : "normal",
            ]
            if let owner = window.owner { spec["owner"] = NSNumber(value: owner) }
            lists[app, default: []].append(spec)
        }
        lastLists = lists
        for (app, list) in lists {
            if let host = hosts[app] {
                host.seen = Date()
                send(["t": "windows", "list": list], to: host)
            } else if let window = firstWindow[app], identifying.insert(app).inserted {
                Task {
                    let identity = await identify(window.id)
                    self.identifying.remove(app)
                    guard self.hosts[app] == nil, self.lastLists[app] != nil else { return }
                    _ = self.start(
                        app, name: identity?.name ?? Self.name(ofProgram: window.app), icon: identity?.icon,
                        stub: identity?.bundle.flatMap { AppStubWriter.isHost($0) ? $0 : nil })
                }
            }
        }
        for (app, host) in hosts where lists[app] == nil && Date().timeIntervalSince(host.seen) > Self.linger {
            send(["t": "quit"], to: host)
            hosts[app] = nil
        }
    }

    /// Each window with its app's key: its AppUserModelID (one ApplicationFrameHost serves many Store apps), else its
    /// program; a window with an owner goes with its owner, an ownerless pop-up (a menu) with the app in front.
    static func keyed(_ windows: [SeamlessWindow], model: SeamlessModel) -> [(SeamlessWindow, String)] {
        func own(_ id: UInt64) -> String? {
            guard let window = model.windows[id] else { return nil }
            return window.aumid ?? (window.app.isEmpty ? nil : window.app)
        }
        func key(_ window: SeamlessWindow, depth: Int = 0) -> String? {
            if let owner = window.owner, depth < 8, let ownerWindow = windows.first(where: { $0.id == owner }) {
                return key(ownerWindow, depth: depth + 1)
            }
            if window.kind == .popup, let front = model.foreground, front != window.id,
                let frontWindow = windows.first(where: { $0.id == front }), frontWindow.kind != .popup
            {
                return key(frontWindow, depth: depth + 1)
            }
            return own(window.id)
        }
        return windows.compactMap { window in key(window).map { (window, $0) } }
    }

    /// The guest's pointer shape, for every process's windows.
    func cursor(_ cursor: NSCursor?) {
        var message: [String: Any] = ["t": "cursor"]
        if let cursor, let tiff = cursor.image.tiffRepresentation,
            let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        {
            message["png"] = png.base64EncodedString()
            message["size"] = [cursor.image.size.width, cursor.image.size.height]
            message["hot"] = [cursor.hotSpot.x, cursor.hotSpot.y]
        }
        lastCursor = message
        for host in hosts.values { send(message, to: host) }
    }

    /// `notepad.exe` → `Notepad`.
    static func name(ofProgram program: String) -> String {
        let bare = program.lowercased().hasSuffix(".exe") ? String(program.dropLast(4)) : program
        return bare.prefix(1).uppercased() + bare.dropFirst()
    }

}

// MARK: Processes

extension SeamlessAppHosts {

    /// Starts the process of app `app`: its Mac app in VMPane Apps (a copy of the app host: the Dock tile the person
    /// pinned is then this process), or the template copied as `<name>.app` with the app's icon, signed ad hoc.
    private func start(_ app: String, name: String, icon: URL?, stub: URL?) -> Host {
        let host = Host(app: app)
        hosts[app] = host
        if let stub {
            launch(host, bundle: stub)
            return host
        }
        guard let template = Self.template else {
            hostLog.error("no app host template in the app")
            return host
        }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VMPane/AppHosts", isDirectory: true)
        let bundle = folder.appendingPathComponent("\(name).app", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: bundle)
            try FileManager.default.copyItem(at: template, to: bundle)
            let plist = bundle.appendingPathComponent("Contents/Info.plist")
            let info = NSMutableDictionary(contentsOf: plist) ?? [:]
            info["CFBundleName"] = name
            info["CFBundleDisplayName"] = name
            info["CFBundleIdentifier"] = "app.vmpane.guestapp.host.\(name.lowercased().filter { $0.isLetter || $0.isNumber })"
            if let icon {
                try? FileManager.default.copyItem(at: icon, to: bundle.appendingPathComponent("Contents/Resources/AppIcon.icns"))
                info["CFBundleIconFile"] = "AppIcon"
            }
            info.write(to: plist, atomically: true)
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", bundle.path]
            try sign.run()
            sign.waitUntilExit()
            launch(host, bundle: bundle)
        } catch {
            hostLog.error("app host for \(app, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
        return host
    }

    /// Runs the app host in `bundle` for `host`, connected to this helper (its socket, and a port only it inherits).
    private func launch(_ host: Host, bundle: URL) {
        let process = Process()
        process.executableURL = bundle.appendingPathComponent("Contents/MacOS/VMPaneAppHost")
        process.arguments = ["--socket", socketPath]
        guard let port = HostPorts.makePort() else { return }
        var registered = [port]
        mach_ports_register(mach_task_self_, &registered, 1)
        defer { mach_ports_register(mach_task_self_, nil, 0) }
        do {
            try process.run()
        } catch {
            hostLog.error("app host for \(host.app, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return
        }
        host.process = process
        host.port = port
        awaitPort(of: host)
        hostLog.notice("app host for \(host.app, privacy: .public): pid \(process.processIdentifier)")
    }

    /// Waits for the port the process gives back, then sends it the surfaces.
    private func awaitPort(of host: Host) {
        let port = host.port
        Thread.detachNewThread {
            guard let reply = HostPorts.receive(on: port), let remote = reply.ports.first, remote != MACH_PORT_NULL else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    host.remote = remote
                    self.sendSurfaces(to: host)
                }
            }
        }
    }

    static var template: URL? {
        // VMPane.app/Contents/Helpers/VMPaneVM.app (this helper) → VMPane.app/Contents/Helpers/VMPaneAppHost.app.
        let helpers = Bundle.main.bundleURL.deletingLastPathComponent()
        let url = helpers.appendingPathComponent("VMPaneAppHost.app")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

}

// MARK: Socket

extension SeamlessAppHosts {

    private func connected(_ fd: Int32) {
        // Only a process this helper started may talk here.
        var peer: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0,
            hosts.values.contains(where: { $0.process?.processIdentifier == peer })
        else {
            close(fd)
            return
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        pending.append(handle)
        var buffer = Data()
        handle.readabilityHandler = { [weak self] reader in
            let data = reader.availableData
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if data.isEmpty {
                        reader.readabilityHandler = nil
                        return
                    }
                    buffer.append(data)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<newline]
                        buffer.removeSubrange(buffer.startIndex...newline)
                        if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                            self.received(message, from: reader)
                        }
                    }
                }
            }
        }
    }

    private func received(_ message: [String: Any], from handle: FileHandle) {
        let id = (message["id"] as? NSNumber)?.uint64Value
        switch message["t"] as? String {
        case "hello":
            hello(message, from: handle)
        case "event":
            if let id { crops?.forward(id, message) }
        case "text":
            if let id, let text = message["text"] as? String { crops?.forwardText(id, text) }
        case "key":
            crops?.forwardKey(id)
        case "unkey":
            crops?.forwardKey(nil)
        case "restore":
            if let id { crops?.onActivate?(id) }
        case "reopen", "quitapp":
            appRequest(message["t"] as? String, from: handle)
        default:
            hostLog.debug("app host says \(String(describing: message), privacy: .public)")
        }
    }

    /// A process introduced itself (its pid names it): it gets the pointer, its windows and the newest frame.
    private func hello(_ message: [String: Any], from handle: FileHandle) {
        let pid = message["pid"] as? Int32 ?? (message["pid"] as? Int).map(Int32.init) ?? 0
        guard let host = hosts.values.first(where: { $0.process?.processIdentifier == pid }) else { return }
        host.handle = handle
        pending.removeAll { $0 === handle }
        if let lastCursor { send(lastCursor, to: host) }
        if let list = lastLists[host.app] { send(["t": "windows", "list": list], to: host) }
        send(["t": "frame", "i": frame], to: host)
    }

    /// `reopen`: its Dock tile clicked while it runs (the app's front window comes forward in the guest too);
    /// `quitapp`: Quit from its Dock tile or ⌘-Tab (the app's windows are asked to close).
    private func appRequest(_ request: String?, from handle: FileHandle) {
        guard let host = hosts.values.first(where: { $0.handle === handle }) else { return }
        let ids = (lastLists[host.app] ?? []).compactMap { ($0["id"] as? NSNumber)?.uint64Value }
        if request == "reopen" {
            if let first = ids.first { crops?.forwardKey(first) }
        } else {
            for id in ids { crops?.onClose?(id) }
        }
    }

    private func send(_ message: [String: Any], to host: Host) {
        guard let handle = host.handle, let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        handle.write(data + Data([0x0A]))
    }
}
