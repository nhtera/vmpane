import AppKit
import VMPaneControl
import VMPaneHost
import VMPaneQEMU
import VMPaneSpice
import os

/// Seamless mode (spike S15, Windows VMs; `VMPANE_SEAMLESS=1`): the guest's app windows as Mac windows of their own
/// instead of the VM window. The guest display is sized to the main screen's pixels at its backing scale, so one guest
/// pixel is one Retina pixel and text reads at Mac size.
private let seamlessLog = Logger(subsystem: "app.vmpane.mac.vm", category: "seamless")

extension HelperDelegate {
    @MainActor func startSeamless(_ controller: HelperController, display: SpiceDisplay) {
        guard let screen = NSScreen.main else { return }
        let scale = screen.backingScaleFactor
        let wanted = HelperController.SeamlessDisplay(
            widthPx: UInt32(screen.frame.width * scale), heightPx: UInt32(screen.frame.height * scale), scale: Double(scale))
        let screenFrame = screen.frame
        let crops = display.beginSeamless()
        crops.onActivate = { id in Task { await controller.seamlessActivate(id) } }
        seamlessLog.notice("seamless mode: asking for \(wanted.widthPx)x\(wanted.heightPx) at \(scale)x")
        Task {
            await controller.runSeamless(display: wanted) { model, _ in
                await MainActor.run {
                    guard let guestSize = display.guestDisplaySize else { return }
                    let geometry = SeamlessGeometry(guestSize: guestSize, screen: screenFrame, backingScale: scale)
                    let shown = model.shown.compactMap { Self.seamlessWindow($0, on: geometry) }
                    crops.show(shown, foreground: model.foreground, geometry: geometry)
                    seamlessLog.debug(
                        "seamless update \(model.seq ?? 0): \(shown.count) windows, guest \(Int(guestSize.width))x\(Int(guestSize.height))")
                }
            }
        }
    }

    /// The Mac side of a guest window: its part on the guest display (none: not shown), its kind.
    nonisolated static func seamlessWindow(_ window: AgentGuestWindow, on geometry: SeamlessGeometry) -> SeamlessWindow? {
        guard let frame = window.frame.flatMap(geometry.visiblePart) else { return nil }
        let kind: SeamlessWindow.Kind =
            switch window.kind {
            case .normal, .unknown: .normal
            case .dialog: .dialog
            case .popup, .menu, .tooltip: .popup
            }
        return SeamlessWindow(id: window.id, rect: frame, title: window.title, kind: kind)
    }
}
