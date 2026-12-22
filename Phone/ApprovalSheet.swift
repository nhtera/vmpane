import SwiftUI
import VMPaneRemote

/// An agent's whole request, to deny or allow once.
struct ApprovalSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let waiting: PhoneModel.Waiting
    @State private var answering = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(waiting.question.title).font(.title2.bold())
                    Text("On \(waiting.macName)").foregroundStyle(.secondary)
                    Text(waiting.question.detail)
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(24)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let link = model.link(waiting.mac) {
                        HStack(spacing: 4) {
                            Text("Denied in")
                            TimeLeft(until: link.local(waiting.question.expires))
                        }
                        .font(.subheadline).foregroundStyle(.secondary).fixedSize()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Later") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button {
                        answer(false)
                    } label: {
                        Text("Deny").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                    Button {
                        answer(true)
                    } label: {
                        Text("Allow Once").frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                }
                .controlSize(.large).disabled(answering)
                .padding(.horizontal, 24).padding(.vertical, 12).background(Color(.systemBackground))
            }
        }
        .presentationDetents([.medium, .large])
        // Solid: what is behind must not blur into the words to judge.
        .presentationBackground(Color(.systemBackground))
        .sensoryFeedback(.warning, trigger: waiting.id, condition: { _, _ in true })
    }

    private func answer(_ allow: Bool) {
        answering = true
        Task {
            if await model.answer(waiting, allow: allow) { dismiss() }
            answering = false
        }
    }
}
