extension UIConfig {
    /// `ui.mode` values: how a Windows VM shows, its desktop in a window (the default) or each app in a Mac window of
    /// its own. Kept as text: a value a later VMPane writes reads as the default here, never as a broken config.
    public enum Mode: String, Sendable { case window, seamless }

    /// `mode` as this VMPane knows it.
    public var showMode: Mode { mode.flatMap(Mode.init(rawValue:)) ?? .window }
}

public struct UIConfig: ExtensibleFields {
    public enum CloseAction: String, Codable, Sendable { case keepRunning, suspend, stop }
    public var closeAction: CloseAction
    public var icon: String?
    /// `window` or `seamless` (`showMode`); absent or anything else: `window`.
    public var mode: String?
    /// Seamless mode: minutes with no Windows app window before the VM suspends; absent: 15, 0: never.
    public var idleSuspendMinutes: Int?
    /// Seamless mode: programs (`mstsc.exe`) whose windows take ⌘ as the Windows key and every ⌘-shortcut as it
    /// comes, instead of Mac shortcuts; absent: none.
    public var pcKeysApps: [String]?
    /// Seamless mode: Windows' notifications in the Mac's Notification Center; absent: on.
    public var windowsNotifications: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case closeAction, icon, mode, idleSuspendMinutes, pcKeysApps, windowsNotifications
    }
    public static let knownKeys = Set(CodingKeys.allCases.map(\.rawValue))
}
