import SwiftUI
import VMPaneRemote

struct SettingsView: View {
    @Environment(PhoneModel.self) private var model
    @AppStorage(UserDefaults.faceIDKey) private var faceID = true
    @State private var unpairing: MacLink.ID?

    var body: some View {
        NavigationStack {
            Form {
                Section("Your Macs") {
                    ForEach(model.links) { link in
                        LabeledContent {
                            Button("Unpair", role: .destructive) { unpairing = link.id }.buttonStyle(.borderless)
                                .confirmationDialog(
                                    "Unpair \(link.name)?",
                                    isPresented: Binding(get: { unpairing == link.id }, set: { if !$0 { unpairing = nil } }),
                                    titleVisibility: .visible
                                ) {
                                    Button("Unpair", role: .destructive) { Task { await model.unpair(link) } }
                                } message: {
                                    Text("This iPhone can no longer see or control its machines. The machines keep running.")
                                }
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
