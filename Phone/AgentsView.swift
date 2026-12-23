import SwiftUI
import VMPaneRemote

/// What AI agents ask for, where they work, and stopping them all.
struct AgentsView: View {
    @Environment(PhoneModel.self) private var model
    @State private var confirmStop = false

    var body: some View {
        NavigationStack {
            List {
                Section("Waiting for you") {
                    ForEach(model.waiting) { WaitingRow(waiting: $0) }
                    if model.waiting.isEmpty {
                        Text("Nothing to answer. Requests show here while VMPane is open.").foregroundStyle(.secondary)
                    }
                }
                Section("Working now") {
                    ForEach(working, id: \.place) { item in
                        NavigationLink(value: item.place) {
                            HStack(spacing: 12) {
                                ScreenPicture(link: item.link, machine: item.machine, maxEdge: 320).frame(width: 92)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.agent.name).font(.headline)
                                    Text(item.machine.name).font(.subheadline).foregroundStyle(.secondary)
                                    Text(item.agent.takenOver ? "You took over" : (item.agent.current ?? "working"))
                                        .font(.footnote).foregroundStyle(item.agent.takenOver ? Color.orange : .accentColor)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    if working.isEmpty {
                        Text(allStopped ? "AI agents are stopped. They stay stopped until you let them act again." : "No agent is working.")
                            .foregroundStyle(.secondary)
                    }
                    if reachable {
                        if allStopped {
                            Button("Let AI Agents Act Again") { Task { await model.setAgentsStopped(false) } }
                        } else {
                            Button("Stop All AI Agents", role: .destructive) { confirmStop = true }
                                .confirmationDialog("Stop all AI agents?", isPresented: $confirmStop, titleVisibility: .visible) {
                                    Button("Stop All", role: .destructive) { Task { await model.setAgentsStopped(true) } }
                                } message: {
                                    Text(
                                        "Everything they are doing on your connected Macs ends now. "
                                            + "They stay stopped until you let them act again.")
                                }
                        }
                    }
                }
                if !answered.isEmpty {
                    Section("Answered") {
                        ForEach(answered) { answer in
                            LabeledContent {
                                Text(answer.allowed ? "Allowed" : "Denied").foregroundStyle(answer.allowed ? .green : .secondary)
                            } label: {
                                Text(answer.title)
                                Text(answer.detail).lineLimit(1)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Agents")
            .navigationDestination(for: MachinePlace.self) { MachineView(place: $0) }
        }
    }

    private struct Working {
        let place: MachinePlace
        let link: MacLink
        let machine: RemoteMachine
        let agent: RemoteAgent
    }

    private var working: [Working] {
        model.links.filter(\.isConnected).flatMap { link in
            link.machines.compactMap { machine in
                guard let agent = machine.agent, agent.acting || agent.takenOver else { return nil }
                return Working(place: MachinePlace(mac: link.id, vm: machine.id), link: link, machine: machine, agent: agent)
            }
        }
    }

    private var reachable: Bool { model.links.contains(where: \.isConnected) }
    private var allStopped: Bool { reachable && model.links.filter(\.isConnected).allSatisfy { $0.state?.agentsStopped == true } }
    private var answered: [RemoteAnswer] { model.links.flatMap { $0.state?.answered ?? [] }.sorted { $0.when > $1.when } }
}
