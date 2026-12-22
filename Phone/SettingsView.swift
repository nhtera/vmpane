import SwiftUI
import VMPaneRemote

struct SettingsView: View {
    @Environment(PhoneModel.self) private var model
    @AppStorage(UserDefaults.faceIDKey) private var faceID = true
    @State private var unpairing: MacLink?

    var body: some View {
        NavigationStack {
            Form {
                Section("Your Macs") {
                    ForEach(model.links) { link in
                        LabeledContent {
                            Button("Unpair", role: .destructive) { unpairing = link }.buttonStyle(.borderless)
                        } label: {
                            Text(link.name)
                            Text(link.isConnected ? "Connected" : "Not connected")
                        }
                    }
                    Button(model.links.isEmpty ? "Connect a Mac" : "Connect Another Mac") { model.pairing = .scan }
                }
                Section {
                    Toggle(isOn: Binding(get: { faceID }, set: { setFaceID($0) })) {
                        Text("Face ID to allow")
                        Text("Denying never asks for it")
                    }
                } header: {
                    Text("On this iPhone")
                } footer: {
                    Text(
                        "Your iPhone talks to your Mac directly, on the same network or through your own VPN, such as Tailscale. "
                            + "Deleting machines and changing their settings stay on the Mac.")
                }
            }
            .navigationTitle("Settings")
            .confirmationDialog(
                "Unpair \(unpairing?.name ?? "this Mac")?",
                isPresented: Binding(get: { unpairing != nil }, set: { if !$0 { unpairing = nil } }), titleVisibility: .visible,
                presenting: unpairing
            ) { link in
                Button("Unpair", role: .destructive) { Task { await model.unpair(link) } }
            } message: { _ in
                Text("This iPhone can no longer see or control its machines. The machines keep running.")
            }
        }
    }

    /// Turning the check off is itself for the owner only.
    private func setFaceID(_ enabled: Bool) {
        guard !enabled else {
            faceID = true
            return
        }
        Task { if await PhoneModel.isOwner("Allow agents' requests without Face ID") { faceID = false } }
    }
}
