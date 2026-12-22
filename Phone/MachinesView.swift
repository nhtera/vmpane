import SwiftUI
import VMPaneRemote

/// Every paired Mac's VMs.
struct MachinesView: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        NavigationStack {
            Group {
                if model.links.isEmpty {
                    ContentUnavailableView {
                        Label("No Mac Yet", systemImage: "desktopcomputer")
                    } description: {
                        Text("See your Mac's virtual machines here, and answer AI agents when they need you.")
                    } actions: {
                        Button("Connect a Mac") { model.pairing = .scan }.buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        if let first = model.waiting.first { Section { WaitingRow(waiting: first) } }
                        ForEach(model.links) { MacSection(link: $0) }
                    }
                }
            }
            .navigationTitle("Machines")
            .navigationDestination(for: MachinePlace.self) { MachineView(place: $0) }
            .toolbar {
                Button("Connect a Mac", systemImage: "plus") { model.pairing = .scan }
            }
        }
    }
}

struct MachinePlace: Hashable {
    let mac: UUID
    let vm: UUID
}

private struct MacSection: View {
    let link: MacLink

    var body: some View {
        Section {
            if link.machines.isEmpty {
                Text(link.state == nil ? note.detail : "This Mac has no virtual machines.").foregroundStyle(.secondary)
            }
            ForEach(link.machines) { machine in
                NavigationLink(value: MachinePlace(mac: link.id, vm: machine.id)) { MachineRow(link: link, machine: machine) }
            }
            .opacity(link.isConnected ? 1 : 0.55)
        } header: {
            HStack {
                Text(link.name)
                Spacer()
                Text(note.short).fontWeight(.regular)
            }
            .font(.subheadline).textCase(nil)
        } footer: {
            if link.state != nil, !link.isConnected { Text(note.detail) }
        }
    }

    private var note: (short: String, detail: String) {
        switch link.status {
        case .connected: ("Connected", "")
        case .connecting: ("Connecting", "Connecting to \(link.name)…")
        case .offline(let why): ("Not connected", why)
        case .refused(let why): ("Not paired", why)
        }
    }
}

private struct MachineRow: View {
    let link: MacLink
    let machine: RemoteMachine

    var body: some View {
        HStack(spacing: 12) {
            ScreenPicture(link: link, machine: machine, maxEdge: 320).frame(width: 92)
            VStack(alignment: .leading, spacing: 4) {
                Text(machine.name).font(.headline).lineLimit(1)
                StateDot(state: machine.state)
                if let agent = machine.agent, agent.acting || agent.takenOver {
                    Text(agent.line).font(.footnote).foregroundStyle(agent.takenOver ? Color.orange : .accentColor).lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// An agent's request, to open.
struct WaitingRow: View {
    @Environment(PhoneModel.self) private var model
    let waiting: PhoneModel.Waiting

    var body: some View {
        Button {
            model.review(waiting)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(waiting.vmName) · \(waiting.macName)")
                    Spacer()
                    if let link = model.link(waiting.mac) { TimeLeft(until: link.local(waiting.question.expires)) }
                }
                .font(.footnote).foregroundStyle(.secondary)
                Text(waiting.question.title).font(.headline)
                Text(waiting.question.detail).font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            .foregroundStyle(.primary)
        }
        .accessibilityHint("Shows the whole request to allow or deny")
    }
}
