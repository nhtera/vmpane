import CoreGraphics
import Foundation
import Testing
import VMPaneControl

@testable import VMPaneHost

private func window(_ id: UInt64, _ rect: [Int32] = [10, 20, 300, 200], state: AgentGuestWindow.State = .normal) -> AgentGuestWindow {
    AgentGuestWindow(id: id, app: "notepad.exe", title: "W\(id)", rect: rect, state: state)
}

@Test func aListShowsItsWindowsTopToBottomWithoutMinimizedOrEmptyOnes() {
    var model = SeamlessModel()
    model.reset(
        AgentWindowsList(
            seq: 4, windows: [window(1), window(2, state: .minimized), window(3, [0, 0, 0, 10]), window(4), window(5, [1, 2])],
            foreground: 4))
    #expect(model.shown.map(\.id) == [1, 4])
    #expect(model.foreground == 4)
    #expect(model.seq == 4)
}

@Test func changesApplyInOrderAndAGapAsksForAList() {
    var model = SeamlessModel()
    #expect(model.apply(AgentWindowsChanged(seq: 1)) == .needsList)
    model.reset(AgentWindowsList(seq: 1, windows: [window(1), window(2)], foreground: 1))

    let moved = window(2, [50, 60, 300, 200])
    #expect(model.apply(AgentWindowsChanged(seq: 2, upserts: [moved], foreground: 1)) == .applied)
    #expect(model.windows[2]?.rect == [50, 60, 300, 200])
    #expect(model.shown.map(\.id) == [1, 2])

    #expect(model.apply(AgentWindowsChanged(seq: 3, upserts: [window(3)], removed: [1], order: [3, 2], foreground: 3)) == .applied)
    #expect(model.shown.map(\.id) == [3, 2])
    #expect(model.foreground == 3)

    // seq 4 never came: nothing of seq 5 is applied.
    #expect(model.apply(AgentWindowsChanged(seq: 5, removed: [3], foreground: nil)) == .needsList)
    #expect(model.shown.map(\.id) == [3, 2])
}

@Test func theGuestCannotMakeTheModelNameWindowsItDoesNotHave() {
    var model = SeamlessModel()
    model.reset(AgentWindowsList(seq: 1, windows: [window(1), window(1), window(2)], foreground: 99))
    #expect(model.order == [1, 2])
    #expect(model.foreground == nil)
    // An order with unknown and repeated ids, and a new window it forgot: the model keeps only what it has.
    #expect(model.apply(AgentWindowsChanged(seq: 2, upserts: [window(3)], order: [2, 77, 2, 1], foreground: 77)) == .applied)
    #expect(model.order == [3, 2, 1])
    #expect(model.foreground == nil)
}

@Test func windowsDecodeLeniently() throws {
    let json = Data(
        #"{"seq":3,"upserts":[{"id":12,"rect":[1,2,3,4],"kind":"sheet","state":"fullscreen","extra":true}],"foreground":12}"#.utf8)
    let changed = try JSONDecoder().decode(AgentWindowsChanged.self, from: json)
    #expect(changed.upserts.first?.kind == .unknown)
    #expect(changed.upserts.first?.state == .unknown)
    #expect(changed.upserts.first?.frame == CGRect(x: 1, y: 2, width: 3, height: 4))
    #expect(changed.removed.isEmpty && changed.order == nil)
}

@Test func rectanglesNoWindowsDisplayHasAreNotShown() {
    var model = SeamlessModel()
    model.reset(
        AgentWindowsList(
            seq: 1,
            windows: [window(1, [0, 0, -5, 10]), window(2, [40000, 0, 10, 10]), window(3, [32000, 0, 1000, 10]), window(4)],
            covers: [[0, 1040, 1920, 40], [1, 2, 3], [0, 0, 0, 0]]))
    #expect(model.shown.map(\.id) == [4])
    #expect(model.covers == [CGRect(x: 0, y: 1040, width: 1920, height: 40)])
    #expect(model.apply(AgentWindowsChanged(seq: 2, covers: [])) == .applied)
    #expect(model.covers.isEmpty)
    #expect(model.apply(AgentWindowsChanged(seq: 3)) == .applied)
    #expect(model.covers.isEmpty)
}

@Test func anAppLaunchNeedsNoFiles() throws {
    let launch = try JSONDecoder().decode(AgentAppLaunchParams.self, from: Data(#"{"id":"Microsoft.Paint_8wekyb3d8bbwe!App"}"#.utf8))
    #expect(launch.files.isEmpty)
}

/// A guest window's title becomes a Mac window's title: what the guest sends is cleaned (no control or bidirectional
/// formatting characters) and capped, whatever the agent did.
@Test func aGuestWindowTitleIsCleanedAndCapped() throws {
    let long = String(repeating: "a", count: 1000)
    let json = #"{"id": 1, "rect": [0, 0, 10, 10], "title": "evil‮txt.exe\n\u0007\#(long)"}"#
    let decoded = try JSONDecoder().decode(AgentGuestWindow.self, from: Data(json.utf8))
    #expect(decoded.title.hasPrefix("eviltxt.exe aaa"))
    #expect(decoded.title.count == AgentLimits.windowMaxTitle)
    #expect(!decoded.title.unicodeScalars.contains { $0.value == 0x202E || $0.value == 7 || $0 == "\n" })
}

/// The Dock menu's windows: minimized ones stay (with the taskbar hidden, the menu is their way back); menus,
/// tooltips and untitled windows do not.
@Test func appWindowsKeepMinimizedOnesForTheDockMenu() {
    var model = SeamlessModel()
    let minimized = AgentGuestWindow(id: 2, title: "Notes", rect: [-32000, -32000, 160, 28], state: .minimized)
    let menu = AgentGuestWindow(id: 3, title: "Context", rect: [10, 10, 100, 100], kind: .menu)
    let untitled = AgentGuestWindow(id: 4, rect: [10, 10, 100, 100])
    model.reset(AgentWindowsList(seq: 1, windows: [window(1), minimized, menu, untitled], foreground: 1))
    #expect(model.appWindows.map(\.id) == [1, 2])
    #expect(model.shown.map(\.id) == [1, 3, 4])
}

/// An app opened again comes forward: its windows are found by the program's file name or the AppUserModelID.
@Test func anAppsWindowsAreFoundByProgramOrAppUserModelID() throws {
    let notepad = AgentGuestWindow(id: 1, app: "notepad.exe", title: "Untitled - Notepad", rect: [0, 0, 100, 100])
    let calculator = AgentGuestWindow(
        id: 2, app: "applicationframehost.exe", title: "Calculator", rect: [0, 0, 100, 100],
        aumid: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App")
    let minimized = AgentGuestWindow(id: 3, app: "notepad.exe", title: "notes.txt - Notepad", rect: [0, 0, 1, 1], state: .minimized)
    let menu = AgentGuestWindow(id: 4, app: "notepad.exe", title: "", rect: [0, 0, 10, 10], kind: .menu)
    var model = SeamlessModel()
    model.reset(AgentWindowsList(seq: 1, windows: [menu, calculator, minimized, notepad]))

    #expect(model.windows(ofApp: "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\notepad.exe").map(\.id) == [3, 1])
    #expect(model.windows(ofApp: "C:\\Windows\\NOTEPAD.EXE").map(\.id) == [3, 1])
    #expect(model.windows(ofApp: "microsoft.windowscalculator_8wekyb3d8bbwe!app").map(\.id) == [2])
    #expect(model.windows(ofApp: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App").isEmpty)
    #expect(model.windows(ofApp: "pad.exe").isEmpty)

    // The id is the guest's: cleaned like a title.
    let decoded = try JSONDecoder().decode(
        AgentGuestWindow.self, from: Data(#"{"id":5,"rect":[0,0,1,1],"aumid":"App\u0007!Id"}"#.utf8))
    #expect(decoded.aumid == "App!Id")
}

/// A UAC prompt (the secure desktop) is in the list and comes and goes in changes.
@Test func theSecureDesktopFollowsListsAndChanges() {
    var model = SeamlessModel()
    model.reset(AgentWindowsList(seq: 1, windows: [window(1)], secureDesktop: true))
    #expect(model.secureDesktop)
    #expect(model.apply(AgentWindowsChanged(seq: 2, foreground: 1)) == .applied)
    #expect(model.secureDesktop)  // not named: as it was
    #expect(model.apply(AgentWindowsChanged(seq: 3, foreground: 1, secureDesktop: false)) == .applied)
    #expect(!model.secureDesktop)
}

/// A Windows toast as the Mac shows it: the guest's texts cleaned and capped, the app named when it has no Mac app.
@Test func aGuestNotificationIsCleanedAndNamed() throws {
    let json = #"{"app":"Microsoft.WindowsCalculator_8wekyb3d8bbwe!App","title":"Done\u0007","body":"line one\nline\u0001 two"}"#
    let shown = try JSONDecoder().decode(AgentGuestNotification.self, from: Data(json.utf8))
    #expect(shown.title == "Done")
    #expect(shown.body == "line one\nline two")
    #expect(AppStubWriter.displayName(ofAppID: shown.app) == "Microsoft.WindowsCalculator")
    #expect(
        AppStubWriter.displayName(ofAppID: #"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe"#) == "powershell"
    )
}

/// A notification-area icon from the guest: its name cleaned, a picture kept only when it is a PNG.
@Test func aTrayIconKeepsOnlyAPNGPicture() throws {
    let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2]).base64EncodedString()
    let list = try JSONDecoder().decode(
        AgentTrayList.self,
        from: Data(#"{"items":[{"index":0,"name":"OneDrive\u0007","png":"\#(png)"},{"index":1,"name":"Bad","png":"aGVsbG8="}]}"#.utf8))
    #expect(list.items[0].name == "OneDrive")
    #expect(list.items[0].png?.count == 6)
    #expect(list.items[1].png == nil)
}

/// Windows needing a restart, or nearly out of disk space, is said once when it starts and again a day later.
@Test func windowsNeedsAreSaidWhenTheyStartAndDaily() {
    var attention = SeamlessAttention()
    let start = ContinuousClock.now
    let total: UInt64 = 64 << 30
    let fine = AgentSystemStatus(rebootPending: false, diskFreeBytes: 30 << 30, diskTotalBytes: total)
    #expect(attention.observe(fine, at: start).isEmpty)
    let restart = AgentSystemStatus(rebootPending: true, diskFreeBytes: 30 << 30, diskTotalBytes: total)
    #expect(attention.observe(restart, at: start) == [.restartForUpdates])
    #expect(attention.observe(restart, at: start + .seconds(600)).isEmpty)
    #expect(attention.observe(restart, at: start + .seconds(25 * 3600)) == [.restartForUpdates])
    // 64 GiB drive: low below 3.2 GiB (5 %), not at 4 GiB.
    #expect(attention.observe(AgentSystemStatus(rebootPending: false, diskFreeBytes: 4 << 30, diskTotalBytes: total), at: start).isEmpty)
    #expect(
        attention.observe(AgentSystemStatus(rebootPending: false, diskFreeBytes: 3 << 30, diskTotalBytes: total), at: start)
            == [.lowDisk(freeBytes: 3 << 30)])
    // Solved, then back: said again at once.
    #expect(attention.observe(fine, at: start).isEmpty)
    #expect(attention.observe(restart, at: start + .seconds(60)) == [.restartForUpdates])
}
