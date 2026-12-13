import AppKit
import UserNotifications
import VMPaneControl
import VMPaneHost
import os

private let noticeLog = Logger(subsystem: "app.vmpane.mac.vm", category: "notifications")

/// Seamless mode: the toasts Windows shows, in the Mac's Notification Center under the Windows app's name (its Mac
/// app's); clicking one brings that app's front window forward. macOS asks the person once whether "VMPane VM" may
/// show notifications. `VMPANE_NO_USER_NOTIFICATIONS=1` (integration tests) logs them instead: no question on the
/// Mac's screen.
@MainActor
final class SeamlessNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let controller: HelperController
    private let postsNotifications = ProcessInfo.processInfo.environment["VMPANE_NO_USER_NOTIFICATIONS"] != "1"
    private var asked = false

    /// Shows the Windows desktop (a notice about Windows itself was clicked).
    private let showDesktop: @MainActor () -> Void

    init(controller: HelperController, showDesktop: @escaping @MainActor () -> Void) {
        self.controller = controller
        self.showDesktop = showDesktop
        super.init()
        if postsNotifications { UNUserNotificationCenter.current().delegate = self }
        Task { [weak self] in
            for await notice in controller.notices { await self?.show(notice) }
        }
        Task { [weak self] in
            for await need in controller.needs { await self?.show(need) }
        }
    }

    /// What Windows needs of the person (a restart for updates, disk space): clicked, the Windows desktop shows.
    private func show(_ need: SeamlessAttention.Notice) async {
        let (title, body) = need.text
        noticeLog.notice("Windows needs the person: \(title, privacy: .public)")
        guard postsNotifications else { return }
        await post(title: title, subtitle: "", body: body, app: Self.windowsItself)
    }

    /// The `app` of a notice about Windows itself.
    nonisolated static let windowsItself = "vmpane:windows"

    private func show(_ notice: AgentGuestNotification) async {
        guard await controller.currentConfig.ui.fields.windowsNotifications != false else { return }
        let app = await controller.seamlessAppStub(forApp: notice.app)
        let name = app?.name ?? AppStubWriter.displayName(ofAppID: notice.app)
        noticeLog.notice("Windows notification from \(notice.app, privacy: .public)")
        guard postsNotifications else { return }
        await post(
            title: notice.title.isEmpty ? name : notice.title, subtitle: notice.title.isEmpty ? "" : name, body: notice.body,
            app: notice.app)
    }

    private func post(title: String, subtitle: String, body: String, app: String) async {
        let center = UNUserNotificationCenter.current()
        if !asked {
            asked = true
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        content.userInfo = ["app": app]
        content.threadIdentifier = app
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Shown while VMPane is in front too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Clicked: the app's front window comes forward (restored when minimized).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let app = response.notification.request.content.userInfo["app"] as? String else { return }
        await MainActor.run { NSApp.activate() }
        if app == Self.windowsItself { return await MainActor.run { self.showDesktop() } }
        if let front = await controller.seamlessWindowsOfApp(app).first { await controller.seamlessActivate(front) }
    }
}
