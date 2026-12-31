import Testing

@testable import VMPaneHost

/// One look: seconds after the start, windows shown, whether something is at work.
private struct Look {
    let second: Int
    let windows: Int
    var busy = false
}

private func run(_ idle: inout SeamlessIdle, _ looks: [Look]) -> [Bool] {
    let start = ContinuousClock.now
    return looks.map { idle.observe(windows: $0.windows, busy: $0.busy, at: start + .seconds($0.second)) }
}

@Test func theVMSuspendsOnlyAfterTheLimitWithNoWindowAndNothingAtWork() {
    var idle = SeamlessIdle(limit: .seconds(900))
    // It starts over after a suspend.
    let said = run(
        &idle, [Look(second: 0, windows: 0), Look(second: 899, windows: 0), Look(second: 900, windows: 0), Look(second: 901, windows: 0)])
    #expect(said == [false, false, true, false])
}

@Test func aWindowOrWorkStartsTheWaitOver() {
    var idle = SeamlessIdle(limit: .seconds(60))
    let said = run(
        &idle,
        [
            Look(second: 0, windows: 0), Look(second: 30, windows: 1), Look(second: 40, windows: 0), Look(second: 99, windows: 0),
            Look(second: 100, windows: 0, busy: true), Look(second: 101, windows: 0), Look(second: 161, windows: 0),
        ])
    #expect(said == [false, false, false, false, false, false, true])
}

@Test func recentWorkInTheGuestDelaysTheSuspendButNotByASecondLimit() {
    var idle = SeamlessIdle(limit: .seconds(60))
    let start = ContinuousClock.now
    // No window from 0 s; a command ran at 20 s: suspended at 80 s (60 s after it), not at 60 s nor at 140 s.
    let said = [0, 20, 60, 79, 80].map { second in
        idle.observe(windows: 0, busy: false, lastWork: second < 20 ? nil : .seconds(second - 20), at: start + .seconds(second))
    }
    #expect(said == [false, false, false, false, true])
}

@Test func aZeroLimitNeverSuspends() {
    var idle = SeamlessIdle(limit: .zero)
    #expect(run(&idle, [Look(second: 0, windows: 0), Look(second: 100_000, windows: 0)]) == [false, false])
}
