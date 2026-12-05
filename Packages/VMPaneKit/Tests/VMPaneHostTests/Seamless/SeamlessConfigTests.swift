import Foundation
import Testing
import VMPaneControl
import VMPaneCore

@testable import VMPaneHost

/// Seamless mode puts a Windows VM on virtio-gpu at the Mac screen's pixels, saved for the next start (Harness:
/// HelperLifecycleTests.swift).
@Test func seamlessModeSavesVirtioGPUAtTheScreensPixels() async throws {
    let helper = try await Harness.make(os: .windows) { config in
        config.backend = .qemu
        config.qemu = Extensible(QEMUConfig(tpm: true, secureBoot: true, gpu: .ramfb, storageBus: .nvme, smbiosUUID: UUID()))
    }
    let waits = await helper.controller.seamlessPrepareConfig(widthPx: 3024, heightPx: 1964)
    #expect(!waits)  // stopped: nothing waits for a restart
    let saved = try ConfigStore.load(helper.bundle)
    #expect(saved.qemu?.gpu == .virtio)
    #expect(saved.display.widthPx == 3024 && saved.display.heightPx == 1964)
    // Already so: nothing to save again.
    #expect(await helper.controller.seamlessPrepareConfig(widthPx: 3024, heightPx: 1964) == false)
    await helper.tearDown()
}

@Test func seamlessModeLeavesVZVMsAlone() async throws {
    let helper = try await Harness.make()
    #expect(await helper.controller.seamlessPrepareConfig(widthPx: 3024, heightPx: 1964) == false)
    #expect(try ConfigStore.load(helper.bundle).display.widthPx != 3024)
    await helper.tearDown()
}
