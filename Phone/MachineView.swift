import SwiftUI
import VMPaneRemote

/// One VM: its screen as it is now, its power, and the agent using it.
struct MachineView: View {
    private enum Confirm: Identifiable {
        case shutDown, stopAgent
        var id: Self { self }
    }

    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let place: MachinePlace
    /// What the Mac is doing for this page now.
    @State private var working: String?
    @State private var confirm: Confirm?
    @State private var done: String?

    var body: some View {
        if let link = model.link(place.mac), let machine = link.machines.first(where: { $0.id == place.vm }) {
            page(link, machine)
        } else if model.link(place.mac) == nil {
            // Its Mac was unpaired in Settings.
            Color.clear.onAppear { dismiss() }
        } else {
            ContentUnavailableView("This machine is no longer in your library", systemImage: "display")
        }
    }

    private func page(_ link: MacLink, _ machine: RemoteMachine) -> some View {
        List {
            Section {
                ScreenPicture(link: link, machine: machine, maxEdge: 1200, every: .seconds(2))
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            } footer: {
                HStack {
                    StateDot(state: machine.state)
                    Text("· \(link.name)")
                    if let working { Text("· \(working)…") } else if let done { Text("· \(done)") }
                }
                .font(.subheadline).foregroundStyle(Color.secondary)
            }
            if let note = machine.note { Section { Text(note).foregroundStyle(.secondary) } }
            if !link.isConnected {
                Section { Text("\(link.name) is not connected. Trying again.").foregroundStyle(.secondary) }
            }
            if let question = machine.question {
                Section("Waiting for you") {
                    WaitingRow(
                        waiting: PhoneModel.Waiting(
                            mac: link.id, macName: link.name, vm: machine.id, vmName: machine.name, question: question))
                }
            }
            let ready = working == nil && link.isConnected
            // A list keeps a disabled button's icon in full colour.
            Section { power(machine).opacity(ready ? 1 : 0.4) }.disabled(!ready)
            if let agent = machine.agent { agentSection(link, machine, agent) }
        }
        .navigationTitle(machine.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            confirm == .shutDown ? "Shut down \(machine.name)?" : "Stop agents in \(machine.name)?",
            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm
        ) { confirm in
            switch confirm {
            case .shutDown:
                Button("Shut Down", role: .destructive) { run(.shutDown(vm: machine.id), "Shutting down", "Shut down") }
            case .stopAgent:
                Button("Stop", role: .destructive) { run(.stopAgents(vm: machine.id), "Stopping agents", "Agents stopped") }
            }
        } message: { confirm in
            switch confirm {
            case .shutDown: Text("Unsaved work may be lost.")
            case .stopAgent: Text("Their commands, apps and file copies in it end now. They stay out until you resume them.")
            }
        }
    }

    @ViewBuilder private func power(_ machine: RemoteMachine) -> some View {
        switch machine.state {
        case .running, .paused:
            if machine.state == .paused {
                Button("Resume", systemImage: "play.fill") { run(.start(vm: machine.id), "Resuming", nil) }
            }
            Button("Suspend", systemImage: "moon.fill") { run(.suspend(vm: machine.id), "Suspending", nil) }
            Button("Take Snapshot", systemImage: "camera.fill") { run(.snapshot(vm: machine.id), "Taking a snapshot", "Snapshot taken") }
            Button(role: .destructive) {
                confirm = .shutDown
            } label: {
                redLabel("Shut Down", "power")
            }
        case .stopped, .suspended, .error:
            Button(machine.state == .suspended ? "Resume" : "Start", systemImage: "play.fill") {
                run(.start(vm: machine.id), machine.state == .suspended ? "Resuming" : "Starting", nil)
            }
            if machine.state == .stopped {
                Button("Take Snapshot", systemImage: "camera.fill") {
                    run(.snapshot(vm: machine.id), "Taking a snapshot", "Snapshot taken")
                }
            }
        case .starting, .suspending, .stopping, .unknown:
            Text("\(machine.state.label)…").foregroundStyle(.secondary)
        }
    }

    private func agentSection(_ link: MacLink, _ machine: RemoteMachine, _ agent: RemoteAgent) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(agent.takenOver ? "You took over. It waits for you." : agent.line)
                Text("May: \(agent.level.lowercased())").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(agent.recent.enumerated()), id: \.offset) { _, action in
                LabeledContent {
                    Text(link.local(action.when), style: .time).monospacedDigit()
                } label: {
                    Label {
                        Text(action.what.prefix(1).uppercased() + action.what.dropFirst())
                    } icon: {
                        Image(systemName: action.ok ? "checkmark" : "xmark").foregroundStyle(action.ok ? Color.secondary : .red)
                    }
                }
                .font(.subheadline)
            }
            Group {
                if agent.takenOver {
                    Button("Resume Agent", systemImage: "play.fill") { run(.resumeAgents(vm: machine.id), "Resuming the agent", nil) }
                } else {
                    Button("Take Over", systemImage: "hand.raised.fill") { run(.takeOver(vm: machine.id), "Taking over", nil) }
                    Button(role: .destructive) {
                        confirm = .stopAgent
                    } label: {
                        redLabel("Stop Agent", "stop.fill")
                    }
                }
            }
            .opacity(link.isConnected ? 1 : 0.4)
        } header: {
            Text(agent.name).textCase(nil)
        }
        .disabled(!link.isConnected)
    }

    /// A destructive button's role colours only its words in a list.
    private func redLabel(_ title: String, _ symbol: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.red)
        }
    }

    private func run(_ action: RemoteAction, _ doing: String, _ after: String?) {
        Task {
            working = doing
            done = nil
            if await model.perform(action, on: place.mac) { done = after }
            working = nil
        }
    }
}
