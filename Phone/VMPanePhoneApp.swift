import SwiftUI
import VMPaneRemote

/// VMPane for iPhone: the VMs of the person's Macs, and what AI agents ask to do in them.
@main
struct VMPanePhoneApp: App {
    @State private var model = PhoneModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onChange(of: phase, initial: true) { _, phase in
                    switch phase {
                    case .active: model.connect()
                    case .background: model.disconnect()
                    default: break
                    }
                }
                .onOpenURL { url in
                    if let offer = PairingOffer(url.absoluteString) { model.pairing = .offered(offer) }
                }
        }
    }
}

private struct RootView: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView {
            Tab("Machines", systemImage: "display") { MachinesView() }
            Tab("Agents", systemImage: "sparkles") { AgentsView() }.badge(model.waiting.count)
            Tab("Settings", systemImage: "slider.horizontal.3") { SettingsView() }
        }
        .sheet(item: $model.reviewing) { waiting in
            ApprovalSheet(waiting: waiting)
        }
        .fullScreenCover(item: $model.pairing) { start in
            PairingView(start: start)
        }
        .alert("That did not work", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.problem ?? "")
        }
    }
}
