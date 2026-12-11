import ArgumentParser
import Foundation
import VMPaneControl
import VMPaneCore

/// `vmpane apps`: a Windows VM's apps (seamless mode's Mac apps), through its helper and guest agent.
struct Apps: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List and open a Windows VM's apps (the Start menu's All apps).",
        subcommands: [AppsList.self, AppsLaunch.self, AppsOpen.self])
}

/// A session to the VM's helper with the VM running (started headless when it is not; a suspended VM resumes).
private func runningVM(_ selector: String) async throws -> HelperDiscovery.Session {
    let session = try await CLI.connector.connectLaunching(try CLI.item(selector))
    let info = try await session.client.call(ControlMethod.vmInfo.rawValue)
    if info["state"]?.stringValue != VMRunState.running.rawValue {
        _ = try await session.client.call(ControlMethod.vmStart.rawValue, params: ["headless": true], timeout: .seconds(180))
    }
    return session
}

/// `vm.apps.list`'s apps.
private func list(_ result: JSONValue) -> [JSONValue] {
    guard case .array(let apps)? = result["apps"] else { return [] }
    return apps
}

/// The app's id: given as one, or the one app whose name is `selector` (case and accents ignored).
private func appID(_ selector: String, in session: HelperDiscovery.Session) async throws -> String {
    let apps = list(try await session.client.call(ControlMethod.vmAppsList.rawValue, timeout: .seconds(120)))
    if apps.contains(where: { $0["id"]?.stringValue == selector }) { return selector }
    let named = apps.filter {
        $0["name"]?.stringValue?.compare(selector, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
    guard named.count == 1, let id = named[0]["id"]?.stringValue else {
        throw RPCError(
            .invalidParams,
            named.isEmpty
                ? "the VM has no app \(selector.debugDescription) (see vmpane apps list)"
                : "several apps are named \(selector.debugDescription): use the id")
    }
    return id
}

struct AppsList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list", abstract: "List a Windows VM's apps (starts or resumes the VM when it is not running).")
    @Argument(help: "The VM: its name, id or short id.") var vm: String
    @OptionGroup var output: OutputOptions

    func run() async throws {
        try await CLI.guarded {
            let session = try await runningVM(vm)
            defer { session.client.close() }
            let result = try await session.client.call(ControlMethod.vmAppsList.rawValue, timeout: .seconds(120))
            let apps = list(result)
            CLI.print(result, json: output.json) {
                OutputFormatter.table(["NAME", "ID"], apps.map { app in ["name", "id"].map { app[$0]?.stringValue ?? "" } })
            }
        }
    }
}

struct AppsLaunch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "launch",
        abstract: "Open a Windows app: its windows come forward when it is open already (starts or resumes the VM).")
    @Argument(help: "The VM: its name, id or short id.") var vm: String
    @Argument(help: "The app: its name or id (vmpane apps list).") var app: String
    @OptionGroup var output: OutputOptions

    func run() async throws {
        try await CLI.guarded {
            let session = try await runningVM(vm)
            defer { session.client.close() }
            let id = try await appID(app, in: session)
            let result = try await session.client.call(
                ControlMethod.vmAppsLaunch.rawValue, params: ["id": .string(id)], timeout: .seconds(120))
            CLI.print(result, json: output.json) { result["raised"] == true ? "brought forward" : "opened" }
        }
    }
}

struct AppsOpen: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "open",
        abstract: "Open Mac files in a Windows app: they are copied into the VM first (an operator session only).")
    @Argument(help: "The VM: its name, id or short id.") var vm: String
    @Argument(help: "The app: its name or id (vmpane apps list).") var app: String
    @Argument(help: "Files on this Mac (at most 64).") var files: [String]
    @OptionGroup var output: OutputOptions

    func run() async throws {
        try await CLI.guarded {
            let paths = files.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            guard !paths.isEmpty, paths.count <= 64 else { throw RPCError(.invalidParams, "give 1 to 64 files") }
            for path in paths where !FileManager.default.fileExists(atPath: path) {
                throw RPCError(.invalidParams, "no such file: \(path)")
            }
            let session = try await runningVM(vm)
            defer { session.client.close() }
            let id = try await appID(app, in: session)
            let result = try await session.client.call(
                ControlMethod.vmAppsLaunch.rawValue, params: ["id": .string(id), "hostFiles": .array(paths.map { .string($0) })],
                timeout: .seconds(300))
            CLI.print(result, json: output.json) { "opened \(paths.count) file\(paths.count == 1 ? "" : "s")" }
        }
    }
}
