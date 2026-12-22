import SwiftUI
import UIKit
import VMPaneRemote
import VisionKit

/// Pairing with a Mac: scan its code, then compare the number both show while the person allows it at the Mac.
struct PairingView: View {
    private enum Step {
        case scan
        /// Opened from the Camera app: nothing is sent until the person says so.
        case ask(PairingOffer)
        case connecting(PairingOffer)
        case compare(PairingOffer, code: String)
        case failed(String)
    }

    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var step: Step
    @State private var pairing: Task<Void, Never>?

    init(start: PhoneModel.PairingStart) {
        switch start {
        case .scan: _step = State(initialValue: .scan)
        case .offered(let offer): _step = State(initialValue: .ask(offer))
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) { content }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .onDisappear { pairing?.cancel() }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .scan:
            Text("Connect to your Mac").font(.title.bold())
            Text("On the Mac, open VMPane, then Settings, then iPhone, and choose Pair an iPhone. Point your camera at the code it shows.")
                .foregroundStyle(.secondary)
            if DataScannerViewController.isSupported {
                CodeScanner { text in
                    if let offer = PairingOffer(text) { pair(offer) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                Text("This iPhone's camera cannot scan codes in VMPane. Use the Camera app instead.").foregroundStyle(.secondary)
            }
        case .ask(let offer):
            Spacer()
            Image(systemName: "desktopcomputer").font(.system(size: 56)).foregroundStyle(.tint)
            Text("Connect to \(offer.macName)?").font(.title.bold())
            Text("Continue only if you just scanned the code on your own Mac.").foregroundStyle(.secondary)
            Spacer()
            Button {
                pair(offer)
            } label: {
                Text("Connect").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large)
        case .connecting(let offer):
            ProgressView("Connecting to \(offer.macName)…")
        case .compare(let offer, let code):
            Spacer()
            Text("Is this the number on \(offer.macName)?").font(.title.bold())
            Text(code).font(.system(size: 48, weight: .semibold, design: .monospaced))
                .minimumScaleFactor(0.5).lineLimit(1)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
            Text(
                "If it is, choose Allow This iPhone on the Mac. If the numbers differ, another device is answering: cancel and scan again."
            )
            .foregroundStyle(.secondary)
            Spacer()
            ProgressView("Waiting for your Mac…")
        case .failed(let why):
            ContentUnavailableView {
                Label("Not Connected", systemImage: "exclamationmark.triangle")
            } description: {
                Text(why)
            } actions: {
                Button("Scan Again") { step = .scan }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func pair(_ offer: PairingOffer) {
        guard pairing == nil else { return }
        step = .connecting(offer)
        // The Mac knows this iPhone again by the id it had, so pairing twice does not list it twice.
        let deviceID = model.link(offer.macID)?.mac.deviceID ?? UUID()
        let name = UIDevice.current.name
        pairing = Task {
            defer { pairing = nil }
            do {
                let mac = try await RemoteSession.pair(offer, deviceID: deviceID, deviceName: name) { code in
                    await MainActor.run { step = .compare(offer, code: code) }
                }
                model.add(mac)
                dismiss()
            } catch {
                if !Task.isCancelled { step = .failed(error.localizedDescription) }
            }
        }
    }
}

/// The camera, looking for QR codes.
private struct CodeScanner: UIViewControllerRepresentable {
    let found: @MainActor (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        context.coordinator.reading = Task { [weak scanner] in
            guard let items = scanner?.recognizedItems else { return }
            for await items in items {
                for case .barcode(let code) in items {
                    if let text = code.payloadStringValue { found(text) }
                }
            }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        try? scanner.startScanning()
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.reading?.cancel()
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        var reading: Task<Void, Never>?
    }
}
