import SwiftUI
import VMPaneRemote

extension RemoteMachine.RunState {
    var label: String {
        switch self {
        case .stopped: "Stopped"
        case .suspended: "Suspended"
        case .starting: "Starting"
        case .running: "Running"
        case .paused: "Paused"
        case .suspending: "Suspending"
        case .stopping: "Stopping"
        case .error: "Error"
        case .unknown: "Unknown"
        }
    }

    var color: Color {
        switch self {
        case .running: .green
        case .suspended: .blue
        case .starting, .paused, .suspending, .stopping: .orange
        case .error: .red
        case .stopped, .unknown: .gray
        }
    }

    var isOn: Bool { self == .running || self == .paused }
}

/// A VM's state as a coloured dot and a word.
struct StateDot: View {
    let state: RemoteMachine.RunState

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(state.color).frame(width: 7, height: 7)
            Text(state.label).foregroundStyle(Color.secondary).lineLimit(1)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
        .layoutPriority(1)
    }
}

extension RemoteAgent {
    /// "Claude Code is typing".
    var line: String {
        if takenOver { return "You took over from \(name)" }
        guard acting else { return "\(name) is idle" }
        return "\(name) is \(current ?? "working")"
    }
}

/// The VM's screen, as last seen.
struct ScreenPicture: View {
    let link: MacLink
    let machine: RemoteMachine
    let maxEdge: Int
    /// Fetches again this often while the VM runs; nil: only when the Mac has a new picture.
    var every: Duration?

    var body: some View {
        ZStack {
            Rectangle().fill(.black)
            if let picture = link.pictures[machine.id] {
                Image(uiImage: picture).resizable().scaledToFit().opacity(machine.state.isOn ? 1 : 0.45)
                    // The rounded corners would cover what is in the guest screen's own corners.
                    .padding(maxEdge > 400 ? 8 : 0)
            } else {
                Image(systemName: "display").font(.title2).foregroundStyle(.gray)
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .overlay {
            if let agent = machine.agent, agent.acting || agent.takenOver {
                shape.strokeBorder(agent.takenOver ? Color.orange : .accentColor, lineWidth: 2)
            }
        }
        .clipShape(shape)
        .accessibilityHidden(true)
        .task(id: Trigger(connected: link.isConnected, state: machine.state, date: machine.thumbnailDate)) {
            guard link.isConnected else { return }
            await link.refreshPicture(machine.id, maxEdge: maxEdge)
            guard let every else { return }
            while machine.state == .running, !Task.isCancelled {
                try? await Task.sleep(for: every)
                await link.refreshPicture(machine.id, maxEdge: maxEdge)
            }
        }
    }

    private var shape: RoundedRectangle {
        // A list cuts its rows to its own corners, rounder since iOS 26: the frame follows them.
        let page: CGFloat = if #available(iOS 26, *) { 26 } else { 16 }
        return RoundedRectangle(cornerRadius: maxEdge > 400 ? page : 6, style: .continuous)
    }

    private struct Trigger: Equatable {
        let connected: Bool
        let state: RemoteMachine.RunState
        let date: Date?
    }
}

/// The time left to answer, on a clock that counts down.
struct TimeLeft: View {
    let until: Date

    var body: some View {
        Text(timerInterval: min(Date(), until)...until, countsDown: true).monospacedDigit()
    }
}
