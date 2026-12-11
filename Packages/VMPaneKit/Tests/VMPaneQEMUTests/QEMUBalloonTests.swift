import Testing

@testable import VMPaneQEMU

/// Before an idle suspend the balloon takes three quarters of what the guest has free, never past the floor, and only
/// when that frees enough to matter.
@Test func theBalloonTakesMostOfTheFreeMemory() {
    #expect(QEMUBalloon.target(actualMiB: 8192, freeMiB: 4096) == 5120)
    #expect(QEMUBalloon.target(actualMiB: 2048, freeMiB: 1900) == 1024)  // the floor
    #expect(QEMUBalloon.target(actualMiB: 8192, freeMiB: 600) == nil)  // 450 MiB: not worth the wait
    #expect(QEMUBalloon.target(actualMiB: 1024, freeMiB: 900) == nil)  // already at the floor
    #expect(QEMUBalloon.target(actualMiB: 8192, freeMiB: 0) == nil)  // no statistics
}
