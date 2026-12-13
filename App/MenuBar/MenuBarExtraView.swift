import SwiftUI
import VMPaneHost
import VMPaneUI

/// The menu bar extra: running VMs with their quick actions, and the way back to the library.
struct MenuBarExtraView: View {
    let store: LibraryStore
    let killSwitch: AgentKillSwitch
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let running = store.rows.filter(\.isRunning)
        if running.isEmpty {
            Text("No VMs running")
        } else {
            ForEach(running) { row in
                Menu("\(row.name) — \(StateDot.label(row.state))") {
                    Button("Show Window") { act(.showWindow, row) }
                    if row.state == .paused {
                        Button("Resume") { act(.resume, row) }
                    } else {
                        Button("Pause") { act(.pause, row) }
                    }
                    Button("Shut Down") { act(.stop(force: false), row) }
                }
            }
        }
        WindowsAppsMenus(store: store)
        Divider()
        AgentKillSwitchMenu(killSwitch: killSwitch)
        Divider()
        Button("Open VMPane") {
            openWindow(id: "library")
            NSApp.activate()
        }
        Button("Quit VMPane") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func act(_ action: LibraryStore.Action, _ row: LibraryStore.Row) {
        Task { await store.perform(action, on: row.id) }
    }
}

/// Seamless mode: each Windows VM's apps (the Mac apps VMPane made of them), opened in the VM, which starts or resumes
/// first when it is not running.
struct WindowsAppsMenus: View {
    let store: LibraryStore

    var body: some View {
        ForEach(store.rows.filter { $0.os == .windows }) { row in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let apps = AppStubWriter(folder: AppStubWriter.folder(home: home, vmName: row.name, vmID: row.id), vmID: row.id).apps()
            if !apps.isEmpty {
                Menu("\(row.name) Apps") {
                    if let opening = store.openingApps[row.id], !opening.isEmpty {
                        Text("Opening \(opening.joined(separator: ", "))…")
                        Divider()
                    }
                    ForEach(apps, id: \.id) { app in
                        Button(app.name) { Task { await store.openGuestApp(vm: row.id, app: app.id, name: app.name) } }
                    }
                    if row.isRunning {
                        Divider()
                        Button("Show Windows Desktop") { Task { await store.perform(.showWindow, on: row.id) } }
                    }
                }
            }
        }
    }
}

/// VMPane's menu bar icon: filled while an AI agent acts on any VM. A view of its own, so it follows the library (the
/// App's body does not).
struct MenuBarIcon: View {
    let store: LibraryStore

    var body: some View {
        let acting = store.rows.contains(where: \.agentActive)
        // While a Windows app opens (its VM starting or resuming first), an hourglass.
        let opening = !store.openingApps.isEmpty
        Image(systemName: opening ? "hourglass" : acting ? "square.stack.3d.up.fill" : "square.stack.3d.up")
            .accessibilityLabel(opening ? "VMPane, opening a Windows app" : acting ? "VMPane, an AI agent is acting" : "VMPane")
    }
}
