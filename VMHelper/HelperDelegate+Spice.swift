import AppKit
import VMPaneControl
import VMPaneCore
import VMPaneHost
import VMPaneQEMU
import VMPaneSpice

extension HelperDelegate {
    /// Windows VMs: the SPICE display, connected while the VM runs (QEMU restarts on resume and restore), its
    /// window shown at start (unless headless) and on `vm.display.show`. Needs the SPICE client libraries
    /// (weak-linked; they come with the QEMU bundle).
    func observeSpiceDisplay(_ controller: HelperController, backend: QEMUBackend, config: VMConfigV1) {
        guard SpiceLibraries.available else {
            Self.log.error("SPICE client libraries missing: the VM has no display window")
            return
        }
        let size = CGSize(width: max(config.display.widthPx / 2, 640), height: max(config.display.heightPx / 2, 400))
        let display = SpiceDisplay(socket: backend.displaySocket, title: config.name, size: size)
        display.dragOut = SpiceDragOut(
            probe: { await controller.dragOutProbe().map { SpiceDragOut.Item(path: $0.path, folder: $0.folder ?? false) } },
            copy: { try await controller.dragOutCopy($0, to: $1) })
        // Seamless mode: the Windows desktop, asked for (the Dock menu, the menu bar's Show Windows Desktop).
        showWindow = { [weak self] in
            if display.isSeamless { self?.showSeamlessDesktop(display, because: .asked) } else { display.show() }
        }
        Task { await controller.setDisplaySource(display) }
        dressSpice(display, config: config)
        let headless = arguments.headless
        let capture = ProcessInfo.processInfo.environment["VMPANE_TEST_SPICE_CAPTURE"].map { URL(fileURLWithPath: $0) }
        Task { await backend.setBeforeQuit { await display.disconnectAndWait() } }
        Task { @MainActor in
            var shown = false
            for await state in controller.stateChanges {
                await self.followSeamlessMode(controller, display: display, state: state)
                switch state {
                case .running, .paused:
                    if state == .running {
                        let current = await controller.currentConfig
                        display.configure(
                            display: current.display.fields, clipboard: current.clipboard.fields.mode, audio: current.audio.fields)
                    }
                    display.connect(afterStart: state == .running)
                    if state == .running, !(await controller.startedHeadless), !shown, !display.isSeamless {
                        shown = true
                        display.show()
                    }
                    if let capture { Task { await Self.captureSpice(display, to: capture) } }
                case .stopped, .error:
                    display.disconnect()
                default:
                    break
                }
            }
        }
        Task { @MainActor in
            for await _ in controller.displayRequests { self.showWindow?() }
        }
        if Self.wantsSeamless(config) { startSeamless(controller, display: display) }
    }

    /// Integration-test hook: rewrites what the SPICE client has, as PNG, every 2 s for 2 minutes after a start.
    @MainActor static func captureSpice(_ display: SpiceDisplay, to output: URL) async {
        for _ in 0..<60 {
            try? await Task.sleep(for: .seconds(2))
            if let png = await display.capturePNG() { try? png.write(to: output, options: .atomic) }
        }
    }

    /// The SPICE window as a VM window (toolbar, HUD, close action) once the model is there; in seamless mode closing
    /// it only puts the Windows desktop away.
    @MainActor private func dressSpice(_ display: SpiceDisplay, config: VMConfigV1) {
        Task { @MainActor in
            // The model connects right after the control socket is up; the SPICE window exists from launch.
            for _ in 0..<50 where windowModel == nil { try? await Task.sleep(for: .milliseconds(100)) }
            dress(
                display.window, display: display.displayView, captureKeys: { display.captureWindowsKey($0) },
                captureStyle: .windowsKey,
                hide: { [weak self] in
                    guard display.isSeamless else { return display.window.orderOut(nil) }
                    self?.seamlessDesktopReason = nil
                    display.showDesktop(false, title: config.name)
                    self?.desktopHidden()
                },
                onlyHides: { display.isSeamless })
        }
    }
}
