import Foundation
import VMPaneControl
import VMPaneCore

/// What seamless mode hears from the agent connection.
enum SeamlessEvent: Sendable {
    /// An agent with the `windows` cap connected.
    case connected
    case changed(AgentWindowsChanged)
    case disconnected
    /// Time passed (lists are retried, and repeated when nothing changes for a while).
    case tick
}

/// Seamless mode (Windows guests; spike S15): the guest's app windows as a `SeamlessModel`, the guest display sized to
/// the Mac screen, and the window calls the Mac side makes.
extension HelperController {
    /// The guest display size and text scale seamless mode asks for (the Mac screen's pixels and backing scale).
    public struct SeamlessDisplay: Sendable, Equatable {
        public var widthPx: UInt32
        public var heightPx: UInt32
        public var scale: Double
        /// Where maximized guest windows go, in guest pixels: the Mac screen's visible part (no menu bar or Dock).
        public var workArea: CGRect?

        public init(widthPx: UInt32, heightPx: UInt32, scale: Double, workArea: CGRect? = nil) {
            self.widthPx = widthPx
            self.heightPx = heightPx
            self.scale = scale
            self.workArea = workArea
        }
    }

    /// How often the windows are listed again without a change: a new session helper in the guest (sign-out and back)
    /// sends no changes until it is asked for the list.
    static let seamlessRelist: Duration = .seconds(6)
    static let seamlessTick: Duration = .seconds(2)
    /// How often the guest's apps are listed again for their Mac apps (an app installed or removed meanwhile).
    static let seamlessAppsRefresh: Duration = .seconds(300)

    /// Runs seamless mode until cancelled: on each agent connection sets the display (`display`, when given), lists the
    /// windows, then applies their changes, calling `update` with the model after each (an empty one while no agent
    /// is connected). `needsYou` hears whether Windows waits for the person where no app window shows it (its lock or
    /// sign-in screen, a UAC prompt), on each change. Call it once.
    public func runSeamless(
        display: SeamlessDisplay?, update: @escaping @Sendable (SeamlessModel, AgentDisplaySetResult?) async -> Void,
        needsYou: @escaping @Sendable (Bool) async -> Void = { _ in }
    ) async {
        var shownDisplay: AgentDisplaySetResult?
        var connected = await agentHub.status.peer?.hello.caps?.contains(AgentCap.windows) == true
        var listed = false
        var quietTicks = 0
        var idle = SeamlessIdle(limit: .seconds(60 * (config.ui.fields.idleSuspendMinutes ?? 15)))
        var chores = SeamlessChores()
        var locked = false
        var needed = false
        let ticker = seamlessTicker()
        defer {
            ticker.cancel()
            seamlessWindows = SeamlessModel()
        }
        for await event in seamlessEvents.stream {
            switch event {
            case .connected:
                connected = true
                listed = false
                shownDisplay = nil
            case .disconnected:
                connected = false
                listed = false
                locked = false
                seamlessWindows = SeamlessModel()
                await update(seamlessWindows, nil)
            case .changed(let changed):
                quietTicks = 0
                if seamlessWindows.apply(changed) == .applied {
                    await update(seamlessWindows, shownDisplay)
                } else {
                    listed = false
                }
            case .tick:
                quietTicks += 1
                if Self.seamlessTick * quietTicks >= Self.seamlessRelist { listed = false }
                await seamlessIdleCheck(&idle, windows: connected ? seamlessWindows.shown.count : 0)
                if connected, shownDisplay != nil { await seamlessChores(&chores) }
                if connected { locked = await seamlessLocked() }
            }
            needed = await tell(needsYou, locked || seamlessWindows.secureDesktop, was: needed)
            guard connected, !listed else { continue }
            if let wanted = seamlessWanted ?? display, shownDisplay == nil { shownDisplay = await seamlessPrepare(wanted) }
            if let list = await seamlessList() {
                seamlessWindows.reset(list)
                listed = true
                quietTicks = 0
                await update(seamlessWindows, shownDisplay)
            }
        }
    }

    /// Calls `needsYou` when `now` differs from what it was told (`was`); answers `now`.
    private func tell(_ needsYou: @Sendable (Bool) async -> Void, _ now: Bool, was: Bool) async -> Bool {
        if now != was { await needsYou(now) }
        return now
    }

    /// Whether the guest shows its lock or sign-in screen (its root service says so; false when it cannot tell).
    private func seamlessLocked() async -> Bool {
        guard let agent = await agentHub.connection, await agentHub.status.peer?.hello.caps?.contains(AgentCap.sessionState) == true,
            let state = try? await Self.sessionState(agent)
        else { return false }
        return state == .greeter || state == .locked
    }

    /// `.tick` every `seamlessTick`, the first at once, until cancelled.
    private func seamlessTicker() -> Task<Void, Never> {
        let continuation = seamlessEvents.continuation
        continuation.yield(.tick)
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.seamlessTick)
                continuation.yield(.tick)
            }
        }
    }

    /// When the apps were last listed and Windows last asked what it needs (the first ask a minute in).
    struct SeamlessChores {
        var appsListed = ContinuousClock.now
        var systemChecked = ContinuousClock.now - HelperController.seamlessSystemCheck + .seconds(60)
    }

    private func seamlessChores(_ chores: inout SeamlessChores) async {
        chores.appsListed = seamlessRefreshApps(listedAt: chores.appsListed)
        chores.systemChecked = await seamlessCheckSystem(checkedAt: chores.systemChecked)
    }

    /// How often Windows is asked what it needs of the person (`system.status`).
    static let seamlessSystemCheck: Duration = .seconds(
        Int64(ProcessInfo.processInfo.environment["VMPANE_SEAMLESS_SYSTEM_CHECK_S"].flatMap(Int64.init) ?? 600))

    /// Every `seamlessSystemCheck`: a restart waiting for updates, a nearly full drive, as notices. Answers when it
    /// last asked.
    private func seamlessCheckSystem(checkedAt last: ContinuousClock.Instant) async -> ContinuousClock.Instant {
        guard ContinuousClock.now - last >= Self.seamlessSystemCheck, let connection = await agentHub.connection,
            await agentHub.status.peer?.hello.caps?.contains(AgentCap.systemStatus) == true
        else { return last }
        if let call = try? await connection.call(AgentMethod.systemStatus, [:], timeout: .seconds(10)),
            let status = try? RPCParams.decode(AgentSystemStatus.self, from: call.result).get()
        {
            for notice in seamlessAttention.observe(status, at: .now) { attentionNotices.continuation.yield(notice) }
        }
        return .now
    }

    /// Apps installed or removed in the guest get or lose their Mac app: the apps are listed again every
    /// `seamlessAppsRefresh`. Answers when they were last listed.
    private func seamlessRefreshApps(listedAt last: ContinuousClock.Instant) -> ContinuousClock.Instant {
        guard ContinuousClock.now - last >= Self.seamlessAppsRefresh else { return last }
        Task { await self.refreshAppStubs() }
        return .now
    }

    /// Suspends the VM once nothing was shown or at work in it for the idle limit (`ui.idleSuspendMinutes`, 0: never):
    /// never while the agent is away (a VM still starting) or anything uses the guest (an AI agent's request, a
    /// command, a transfer, typing).
    private func seamlessIdleCheck(_ idle: inout SeamlessIdle, windows: Int) async {
        guard state == .running else {
            idle.reset()
            return
        }
        let lastChange = activity.recent.first { !Self.readOnlyMethods.contains($0.method) }
        let recentlyActing = lastChange.map { Date().timeIntervalSince($0.when) < Double(idle.limit.components.seconds) } ?? false
        let commands = await agentExecs.runsCommands
        let agentGone = await agentHub.connection == nil
        let busy =
            recentlyActing || agentRequestsInFlight > 0 || dropTask != nil || inputsInFlight > 0 || signingIn || commands
            || agentGone
        guard idle.observe(windows: windows, busy: busy, at: .now) else { return }
        let limit = idle.limit
        Self.log.notice("seamless mode: no Windows app for \(limit, privacy: .public): suspending the VM")
        await backend?.trimMemory()
        if case .failure(let error) = await lifecycle(ControlMethod.vmSuspend.rawValue, nil) {
            Self.log.error("idle suspend failed: \(error.message, privacy: .public)")
            await backend?.releaseMemory()  // still running: its memory back
        }
    }

    /// A new agent connection's desktop: the display sized, the shell readied, and (once per connection) the guest's
    /// apps as Mac apps (Launchpad, Spotlight, the Dock). Nil when the display could not be set yet (nobody signed in).
    private func seamlessPrepare(_ display: SeamlessDisplay) async -> AgentDisplaySetResult? {
        guard let shown = await seamlessSetDisplay(display) else { return nil }
        await seamlessShell(enabled: true, workArea: display.workArea)
        Task { await self.refreshAppStubs() }
        await seamlessWatchNotifications()
        return shown
    }

    /// A guest notification's params as `T`, or nil when they are not one.
    static func decoded<T: Decodable>(_ notice: RPCRequest) -> T? {
        try? RPCParams.decode(T.self, from: notice.params).get()
    }

    /// The notification area's icons (`tray.list`), none without the cap; at most 64.
    public func seamlessTrayItems() async -> [AgentTrayItem] {
        guard let connection = await agentHub.connection, await agentHub.status.peer?.hello.caps?.contains(AgentCap.tray) == true
        else { return [] }
        do {
            let call = try await connection.call(AgentMethod.trayList, [:], timeout: .seconds(10))
            let list = try RPCParams.decode(AgentTrayList.self, from: call.result).get()
            Self.log.notice("tray.list: \(list.items.count) icons")
            return Array(list.items.prefix(64))
        } catch {
            Self.log.notice("tray.list failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// Whether the agent can show the notification area (`AgentCap.tray`).
    public var seamlessHasTray: Bool {
        get async { await agentHub.status.peer?.hello.caps?.contains(AgentCap.tray) == true }
    }

    /// Clicks a notification-area icon (left: as a click there; right: its menu).
    public func seamlessTrayClick(_ item: AgentTrayItem, right: Bool) async {
        guard let connection = await agentHub.connection else { return }
        let params: JSONValue = .object([
            "index": .int(Int64(item.index)), "name": .string(item.name), "button": .string(right ? "right" : "left"),
        ])
        do {
            _ = try await connection.call(AgentMethod.trayClick, params, timeout: .seconds(10))
        } catch {
            Self.log.notice("tray.click failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Asks the agent for the toasts Windows shows from now on (`notifications.watch`), unless the VM keeps them in
    /// Windows (`ui.windowsNotifications` false) or the agent cannot.
    private func seamlessWatchNotifications() async {
        guard config.ui.fields.windowsNotifications != false, let connection = await agentHub.connection,
            await agentHub.status.peer?.hello.caps?.contains(AgentCap.notifications) == true
        else { return }
        do {
            _ = try await connection.call(AgentMethod.notificationsWatch, [:], timeout: .seconds(10))
        } catch {
            Self.log.notice("notifications.watch failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// `windows.list`, or nil without an agent, a signed-in user or the cap.
    func seamlessList() async -> AgentWindowsList? {
        guard let connection = await agentHub.connection else { return nil }
        do {
            let call = try await connection.call(AgentMethod.windowsList, [:], timeout: .seconds(5))
            return try RPCParams.decode(AgentWindowsList.self, from: call.result).get()
        } catch {
            Self.log.debug("windows.list failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    public func seamlessSetDisplay(_ display: SeamlessDisplay) async -> AgentDisplaySetResult? {
        guard let connection = await agentHub.connection else { return nil }
        let params = AgentDisplaySetParams(widthPx: display.widthPx, heightPx: display.heightPx, scale: display.scale)
        do {
            let call = try await connection.call(AgentMethod.displaySet, RPCParams.encode(params).get(), timeout: .seconds(20))
            let result = try RPCParams.decode(AgentDisplaySetResult.self, from: call.result).get()
            let scale = result.scalePercent.map { "\($0)%" } ?? "an unchanged scale"
            Self.log.notice("seamless display \(result.widthPx)x\(result.heightPx) at \(scale, privacy: .public)")
            return result
        } catch {
            Self.log.error("display.set failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Seamless mode's display: virtio-gpu (only it changes mode), and the VM's display size the Mac screen's pixels,
    /// which virtio-gpu offers the guest as its preferred mode. Saved in the config; true when a change waits for the
    /// next start (the VM runs).
    public func seamlessPrepareConfig(widthPx: Int, heightPx: Int) async -> Bool {
        guard config.backend == .qemu else { return false }
        let gpuChange = config.qemu?.fields.gpu != .virtio
        let sizeChange = config.display.fields.widthPx != widthPx || config.display.fields.heightPx != heightPx
        guard gpuChange || sizeChange else { return false }
        let patch: JSONValue = .object([
            "display": .object(["widthPx": .int(Int64(widthPx)), "heightPx": .int(Int64(heightPx))]),
            "qemu": .object(["gpu": .string(QEMUConfig.GPU.virtio.rawValue)]),
        ])
        let running = [.running, .paused].contains(state)
        if case .failure(let error) = await applySettings(.object(["patch": patch])) {
            Self.log.error("seamless mode cannot set the VM's display: \(error.message, privacy: .public)")
            return false
        }
        Self.log.notice("seamless display \(widthPx)x\(heightPx) on virtio-gpu\(running ? " from the next start" : "", privacy: .public)")
        return running
    }

    /// The Mac's displays changed: the guest display wanted from now on (also after a resume), set now when an
    /// agent is connected.
    public func seamlessWant(_ display: SeamlessDisplay) async {
        seamlessWanted = display
        _ = await seamlessPrepareConfig(widthPx: Int(display.widthPx), heightPx: Int(display.heightPx))
        guard await agentHub.connection != nil else { return }
        _ = await seamlessSetDisplay(display)
        await seamlessShell(enabled: true, workArea: display.workArea)
    }

    /// Readies the guest desktop (taskbar hidden, the work area, transparency off), or puts it back.
    public func seamlessShell(enabled: Bool, workArea: CGRect? = nil) async {
        guard let connection = await agentHub.connection else { return }
        let area = workArea.map { [Int32($0.minX), Int32($0.minY), Int32($0.width), Int32($0.height)] }
        do {
            let params = try RPCParams.encode(AgentShellSeamlessParams(enabled: enabled, workArea: area)).get()
            _ = try await connection.call(AgentMethod.shellSeamless, params, timeout: .seconds(10))
        } catch {
            Self.log.notice("shell.seamless failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Types what a Mac input method composed into the guest window with the keyboard, as characters.
    public func seamlessType(_ text: String, erasing erase: Int = 0) async {
        guard let connection = await agentHub.connection,
            await agentHub.status.peer?.hello.caps?.contains(AgentCap.inputText) == true
        else { return }
        do {
            let params = try RPCParams.encode(
                AgentInputTextParams(text: String(text.prefix(4096)), erase: UInt32(min(max(erase, 0), 4096)))
            ).get()
            let started = ContinuousClock.now
            _ = try await connection.call(AgentMethod.inputText, params, timeout: .seconds(5))
            Self.log.debug("input.text: \(text.count) characters, \(erase) erased, \(ContinuousClock.now - started, privacy: .public)")
        } catch {
            Self.log.notice("input.text failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Whether a guest pixel is the title bar of window `id` (false when the guest cannot say in time: a press then
    /// stays the guest's).
    public func seamlessIsTitleBar(_ id: UInt64, x: Int, y: Int) async -> Bool {
        guard let connection = await agentHub.connection, abs(x) <= 32767, abs(y) <= 32767 else { return false }
        do {
            let params = try RPCParams.encode(AgentWindowHitTestParams(id: id, x: Int32(x), y: Int32(y))).get()
            let call = try await connection.call(AgentMethod.windowHitTest, params, timeout: .milliseconds(500))
            return try RPCParams.decode(AgentWindowHitTestResult.self, from: call.result).get().area == "caption"
        } catch {
            return false
        }
    }

    /// Moves guest window `id`'s frame to `rect` (guest pixels), where its Mac window was dragged.
    public func seamlessMove(_ id: UInt64, to rect: CGRect) async {
        guard let connection = await agentHub.connection, rect.width > 0, rect.height > 0 else { return }
        let values = [rect.minX, rect.minY, rect.width, rect.height].map { Int32(max(min($0.rounded(), 32767), -32767)) }
        do {
            let params = try RPCParams.encode(AgentWindowMoveParams(id: id, rect: values)).get()
            _ = try await connection.call(AgentMethod.windowMove, params, timeout: .seconds(2))
        } catch {
            Self.log.notice("window.move failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Brings a guest window to the front with the keyboard (a Mac window of it became key).
    public func seamlessActivate(_ id: UInt64) async {
        await seamlessWindowCall(AgentMethod.windowActivate, id)
    }

    /// Asks a guest window to close (its Mac window's close).
    public func seamlessClose(_ id: UInt64) async {
        await seamlessWindowCall(AgentMethod.windowClose, id)
    }

    /// Minimizes a guest window (⌘M in its Mac window).
    public func seamlessMinimize(_ id: UInt64) async {
        await seamlessWindowCall(AgentMethod.windowMinimize, id)
    }

    /// Puts a guest window at the bottom of the guest's z-order (its Mac window is on another Space).
    public func seamlessLower(_ id: UInt64) async {
        await seamlessWindowCall(AgentMethod.windowLower, id)
    }

    /// Closes every window of guest process `pid` (⌘Q, Quit in its app menu), as quitting a Mac app closes its windows.
    public func seamlessQuit(pid: UInt32) async {
        guard pid != 0 else { return }
        for window in seamlessWindows.appWindows where window.pid == pid { await seamlessClose(window.id) }
    }

    private func seamlessWindowCall(_ method: String, _ id: UInt64) async {
        guard let connection = await agentHub.connection else { return }
        do {
            _ = try await connection.call(method, RPCParams.encode(AgentWindowIDParams(id: id)).get(), timeout: .seconds(5))
        } catch {
            Self.log.notice("\(method, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }
}
