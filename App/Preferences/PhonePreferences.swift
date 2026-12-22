import CoreImage.CIFilterBuiltins
import SwiftUI
import VMPaneGateway
import VMPaneUI

/// VMPane ▸ Settings ▸ iPhone: whether paired iPhones may connect, pairing one, and the ones paired.
struct PhonePreferences: View {
    let access: RemoteAccess
    @State private var pairing = false
    @State private var removing: GatewayStatus.Phone?

    var body: some View {
        let status = access.status
        Form {
            Section {
                Toggle("Let paired iPhones connect", isOn: Binding(get: { status.enabled }, set: { access.setEnabled($0) }))
                if let problem = status.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } footer: {
                Text(
                    "See your VMs and answer AI agents' requests in VMPane for iPhone. It connects straight to this Mac "
                        + "while VMPane is open: on the same network, or anywhere through your own VPN, such as Tailscale."
                )
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Your iPhones") {
                ForEach(status.phones) { phone in
                    LabeledContent {
                        Button("Remove…") { removing = phone }
                    } label: {
                        Text(phone.name)
                        Text(Self.seen(phone))
                    }
                }
                Button("Pair an iPhone…") {
                    access.beginPairing()
                    pairing = true
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $pairing) { PairPhoneSheet(access: access) }
        .confirmationDialog(
            "Remove \(removing?.name ?? "this iPhone")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { phone in
            Button("Remove", role: .destructive) { access.remove(phone.id) }
        } message: { _ in
            Text("It can no longer see or control your VMs. To use it again, pair it again.")
        }
    }

    private static func seen(_ phone: GatewayStatus.Phone) -> String {
        if phone.connected { return "Connected" }
        guard let last = phone.lastSeen else { return "Paired, not connected yet" }
        return "Last connected \(last.formatted(.relative(presentation: .named)))"
    }
}

/// The QR code for the iPhone to scan, then the number both screens show, for the person to allow.
private struct PairPhoneSheet: View {
    let access: RemoteAccess
    @Environment(\.dismiss) private var dismiss
    @State private var before: Set<UUID>?

    private var paired: GatewayStatus.Phone? {
        guard let before else { return nil }
        return access.status.phones.first { !before.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 16) {
            if let ask = access.status.asking {
                asking(ask)
            } else if let paired {
                Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
                Text("\(paired.name) is paired").font(.headline)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                scanning
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(width: 380)
        .onAppear { before = Set(access.status.phones.map(\.id)) }
        .onDisappear { access.cancelPairing() }
    }

    private func asking(_ ask: GatewayStatus.PairingAsk) -> some View {
        Group {
            Text("Does \(ask.name) show this number?").font(.headline)
            Text(ask.code).font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                .accessibilityLabel(ask.code.map(String.init).joined(separator: " "))
            Text(
                "It will see your VMs' screens, start and shut them down, and answer AI agents' requests for you. "
                    + "If the numbers differ, deny it."
            )
            .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Deny", role: .cancel) {
                    access.answerPairing(ask.id, allow: false)
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Allow This iPhone") { access.answerPairing(ask.id, allow: true) }
            }
        }
    }

    @ViewBuilder private var scanning: some View {
        Text("Pair an iPhone").font(.headline)
        if let url = access.status.offer?.url, let code = Self.qrCode(url.absoluteString) {
            Image(decorative: code, scale: 1).interpolation(.none).resizable().scaledToFit().frame(width: 240, height: 240)
                .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityElement().accessibilityLabel("Pairing code").accessibilityAddTraits(.isImage)
            Text(
                "In VMPane on your iPhone, choose Connect a Mac and point the camera at this code. "
                    + "It works for five minutes, for one iPhone."
            )
            .font(.callout).foregroundStyle(.secondary)
        } else if let problem = access.status.problem {
            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else if access.status.offerExpires == nil, before != nil, access.status.enabled {
            Text("This code is no longer valid.").foregroundStyle(.secondary)
            Button("Show a New Code") { access.beginPairing() }
        } else {
            ProgressView().controlSize(.small)
        }
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
    }

    private static func qrCode(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
