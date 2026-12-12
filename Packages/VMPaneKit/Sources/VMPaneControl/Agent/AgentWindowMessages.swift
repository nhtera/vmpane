import CoreGraphics
import Foundation
import VMPaneCore

/// Seamless mode's methods (Windows guests).
extension AgentMethod {
    /// The guest's app windows, top to bottom (`AgentCap.windows`). The first call on a connection starts
    /// `windowsChanged` on it.
    public static let windowsList = "windows.list"
    /// Guest → host: windows that came, changed or went since the last list or change.
    public static let windowsChanged = "windows.changed"
    public static let windowActivate = "window.activate"
    public static let windowClose = "window.close"
    /// Minimizes a window (agents from 2026-12-11 on).
    public static let windowMinimize = "window.minimize"
    /// Puts a window at the bottom of the z-order (agents from 2026-12-11 on).
    public static let windowLower = "window.lower"
    /// Readies the guest desktop for seamless mode or puts it back (`AgentCap.windows`).
    public static let shellSeamless = "shell.seamless"
    /// Types text into the guest as characters (`AgentCap.inputText`): what a Mac input method composed.
    public static let inputText = "input.text"
    /// What part of a window a guest pixel is (`AgentCap.windows`): `client`, `caption`, `border`, `button`, `nowhere`.
    public static let windowHitTest = "window.hitTest"
    /// Moves a guest window's drawn frame to a rectangle (`AgentCap.windows`).
    public static let windowMove = "window.move"
    /// The apps the signed-in user can start, an app's icon, starting one (`AgentCap.apps`, Windows guests).
    public static let appsList = "apps.list"
    public static let appsIcon = "apps.icon"
    public static let appsLaunch = "apps.launch"
    /// Starts `notifications.shown` on the connection (`AgentCap.notifications`, Windows guests).
    public static let notificationsWatch = "notifications.watch"
    /// guest → host: a toast Windows showed, at most 30 a minute.
    public static let notificationsShown = "notifications.shown"
}

/// Seamless mode's caps (Windows guests).
extension AgentCap {
    /// `windows.list`, `windows.changed`, `window.activate`, `window.close` (Windows guests): seamless mode.
    public static let windows = "windows"
    /// `input.text` (Windows guests).
    public static let inputText = "input.text"
    /// `apps.list`, `apps.icon`, `apps.launch` (Windows guests).
    public static let apps = "apps"
    /// `notifications.watch`, `notifications.shown` (Windows guests).
    public static let notifications = "notifications"
}

/// A toast Windows showed. Every string is the guest's: untrusted, cleaned and capped.
public struct AgentGuestNotification: Codable, Equatable, Sendable {
    /// The app that sent it, by its AppUserModelID (an `apps.list` id).
    public var app: String
    public var title: String
    public var body: String

    public init(app: String, title: String, body: String = "") {
        self.app = app
        self.title = title
        self.body = body
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        app = GuestText.clean(try values.decodeIfPresent(String.self, forKey: .app) ?? "", maxLength: 1024)
        title = GuestText.clean(try values.decodeIfPresent(String.self, forKey: .title) ?? "", maxLength: 512)
        // Line breaks kept between the body's lines, each line cleaned.
        let body = try values.decodeIfPresent(String.self, forKey: .body) ?? ""
        self.body = String(
            body.split(separator: "\n", omittingEmptySubsequences: false).prefix(16)
                .map { GuestText.clean(String($0), maxLength: 512) }.joined(separator: "\n").prefix(1024))
    }
}

// MARK: display (seamless mode sets it)

/// What `display.set` left the guest with: the driver's closest mode, and the text scale Windows took (nil: unchanged).
public struct AgentDisplaySetResult: Codable, Equatable, Sendable {
    public var widthPx: UInt32
    public var heightPx: UInt32
    public var scalePercent: UInt32?

    public init(widthPx: UInt32, heightPx: UInt32, scalePercent: UInt32? = nil) {
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.scalePercent = scalePercent
    }
}

public struct AgentDisplaySetParams: Codable, Equatable, Sendable {
    public var widthPx: UInt32
    public var heightPx: UInt32
    public var scale: Double

    public init(widthPx: UInt32, heightPx: UInt32, scale: Double = 1) {
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.scale = scale
    }
}

// MARK: windows (seamless mode)

/// One of the guest's top-level windows. Every string is the guest's: untrusted.
public struct AgentGuestWindow: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case normal, dialog, popup, menu, tooltip
        /// A kind this host does not know (a newer agent): shown as a normal window.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public enum State: String, Codable, Sendable {
        case normal, minimized, maximized, unknown

        public init(from decoder: Decoder) throws {
            self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public var id: UInt64
    public var pid: UInt32
    /// The program's file name, lowercase (`notepad.exe`).
    public var app: String
    public var title: String
    public var `class`: String
    /// `[x, y, width, height]` in guest display pixels, origin top left.
    public var rect: [Int32]
    public var kind: Kind
    public var state: State
    public var owner: UInt64?
    public var topmost: Bool
    /// The AppUserModelID the taskbar knows it by (a Store app's, or one a program set): which app it is.
    public var aumid: String?

    public init(
        id: UInt64, pid: UInt32 = 0, app: String = "", title: String = "", class: String = "", rect: [Int32],
        kind: Kind = .normal, state: State = .normal, owner: UInt64? = nil, topmost: Bool = false, aumid: String? = nil
    ) {
        self.id = id
        self.pid = pid
        self.app = app
        self.title = title
        self.class = `class`
        self.rect = rect
        self.kind = kind
        self.state = state
        self.owner = owner
        self.topmost = topmost
        self.aumid = aumid
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UInt64.self, forKey: .id)
        pid = try values.decodeIfPresent(UInt32.self, forKey: .pid) ?? 0
        app = try values.decodeIfPresent(String.self, forKey: .app) ?? ""
        // Shown as a Mac window's title (Window menu, Mission Control, VoiceOver): untrusted, so cleaned and capped.
        title = GuestText.clean(try values.decodeIfPresent(String.self, forKey: .title) ?? "", maxLength: AgentLimits.windowMaxTitle)
        `class` = try values.decodeIfPresent(String.self, forKey: .class) ?? ""
        rect = try values.decode([Int32].self, forKey: .rect)
        kind = try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .normal
        state = try values.decodeIfPresent(State.self, forKey: .state) ?? .normal
        owner = try values.decodeIfPresent(UInt64.self, forKey: .owner)
        topmost = try values.decodeIfPresent(Bool.self, forKey: .topmost) ?? false
        aumid = try values.decodeIfPresent(String.self, forKey: .aumid).map { GuestText.clean($0, maxLength: AgentLimits.windowMaxTitle) }
    }

    /// Whether it is a window of `apps.list`'s app `appID`: the app's id is the window's AppUserModelID (a Store app,
    /// a browser), or a program's path ending in the window's program file name.
    public func belongs(toApp appID: String) -> Bool {
        if let aumid, !aumid.isEmpty, aumid.caseInsensitiveCompare(appID) == .orderedSame { return true }
        let id = appID.lowercased()
        guard id.hasSuffix(".exe"), !app.isEmpty else { return false }
        let file = id.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? id
        return file == app.lowercased()
    }

    /// The rectangle, or nil when it is none any Windows display has: not four numbers, inside out, or past ±32767.
    public var frame: CGRect? { AgentGuestWindow.frame(rect) }

    /// `[x, y, width, height]` as a rectangle, or nil when no Windows display has it.
    public static func frame(_ rect: [Int32]) -> CGRect? {
        guard rect.count == 4, rect[2] >= 0, rect[3] >= 0, rect.allSatisfy({ abs(Int($0)) <= 32767 }),
            Int(rect[0]) + Int(rect[2]) <= 32767, Int(rect[1]) + Int(rect[3]) <= 32767
        else { return nil }
        return CGRect(x: Int(rect[0]), y: Int(rect[1]), width: Int(rect[2]), height: Int(rect[3]))
    }
}

public struct AgentWindowsList: Codable, Equatable, Sendable {
    public var seq: UInt64
    /// Top to bottom.
    public var windows: [AgentGuestWindow]
    public var foreground: UInt64?
    /// Unlisted windows (the taskbar, a notification) above a listed one that cross it: `[x, y, width, height]`.
    public var covers: [[Int32]]
    /// The secure desktop has the screen (a UAC prompt, Ctrl-Alt-Del): only the whole display shows it.
    public var secureDesktop: Bool

    public init(
        seq: UInt64, windows: [AgentGuestWindow], foreground: UInt64? = nil, covers: [[Int32]] = [], secureDesktop: Bool = false
    ) {
        self.seq = seq
        self.windows = windows
        self.foreground = foreground
        self.covers = covers
        self.secureDesktop = secureDesktop
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        seq = try values.decode(UInt64.self, forKey: .seq)
        windows = try values.decode([AgentGuestWindow].self, forKey: .windows)
        foreground = try values.decodeIfPresent(UInt64.self, forKey: .foreground)
        covers = try values.decodeIfPresent([[Int32]].self, forKey: .covers) ?? []
        secureDesktop = try values.decodeIfPresent(Bool.self, forKey: .secureDesktop) ?? false
    }
}

public struct AgentWindowsChanged: Codable, Equatable, Sendable {
    public var seq: UInt64
    public var upserts: [AgentGuestWindow]
    public var removed: [UInt64]
    /// All windows' ids top to bottom, when the order changed.
    public var order: [UInt64]?
    public var foreground: UInt64?
    /// The covers (`AgentWindowsList.covers`), when they changed.
    public var covers: [[Int32]]?
    /// `AgentWindowsList.secureDesktop`, when it changed.
    public var secureDesktop: Bool?

    public init(
        seq: UInt64, upserts: [AgentGuestWindow] = [], removed: [UInt64] = [], order: [UInt64]? = nil, foreground: UInt64? = nil,
        covers: [[Int32]]? = nil, secureDesktop: Bool? = nil
    ) {
        self.seq = seq
        self.upserts = upserts
        self.removed = removed
        self.order = order
        self.foreground = foreground
        self.covers = covers
        self.secureDesktop = secureDesktop
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        seq = try values.decode(UInt64.self, forKey: .seq)
        upserts = try values.decodeIfPresent([AgentGuestWindow].self, forKey: .upserts) ?? []
        removed = try values.decodeIfPresent([UInt64].self, forKey: .removed) ?? []
        order = try values.decodeIfPresent([UInt64].self, forKey: .order)
        foreground = try values.decodeIfPresent(UInt64.self, forKey: .foreground)
        covers = try values.decodeIfPresent([[Int32]].self, forKey: .covers)
        secureDesktop = try values.decodeIfPresent(Bool.self, forKey: .secureDesktop)
    }
}

public struct AgentWindowIDParams: Codable, Equatable, Sendable {
    public var id: UInt64

    public init(id: UInt64) { self.id = id }
}

/// `shell.seamless`: on hides the taskbar, sets the work area (guest pixels) and turns transparency effects off; off
/// puts back what on found.
public struct AgentShellSeamlessParams: Codable, Equatable, Sendable {
    /// `on` in the protocol.
    public var enabled: Bool
    public var workArea: [Int32]?

    public init(enabled: Bool, workArea: [Int32]? = nil) {
        self.enabled = enabled
        self.workArea = workArea
    }

    enum CodingKeys: String, CodingKey {
        case enabled = "on"
        case workArea
    }
}

/// `input.text` params.
public struct AgentInputTextParams: Codable, Equatable, Sendable {
    public var text: String
    /// Backspaces pressed first: an input method's composing text is typed, then replaced as it changes.
    public var erase: UInt32

    public init(text: String, erase: UInt32 = 0) {
        self.text = text
        self.erase = erase
    }
}

/// `window.hitTest` params: a guest display pixel.
public struct AgentWindowHitTestParams: Codable, Equatable, Sendable {
    public var id: UInt64
    public var x: Int32
    public var y: Int32

    public init(id: UInt64, x: Int32, y: Int32) {
        self.id = id
        self.x = x
        self.y = y
    }
}

/// `window.hitTest` result: `client`, `caption`, `border`, `button` or `nowhere` (anything else: treat as client).
public struct AgentWindowHitTestResult: Codable, Equatable, Sendable {
    public var area: String
}

/// `window.move` params (and result: `rect` where Windows put the frame).
public struct AgentWindowMoveParams: Codable, Equatable, Sendable {
    public var id: UInt64
    public var rect: [Int32]

    public init(id: UInt64, rect: [Int32]) {
        self.id = id
        self.rect = rect
    }
}

// MARK: apps (seamless mode's Mac apps)

/// One app the guest's user can start. Every string is the guest's: untrusted.
public struct AgentGuestApp: Codable, Equatable, Sendable {
    /// Its AppUserModelID or path in the Start menu's apps folder (what `apps.icon` and `apps.launch` take).
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct AgentAppsList: Codable, Equatable, Sendable {
    public var apps: [AgentGuestApp]

    public init(apps: [AgentGuestApp]) { self.apps = apps }
}

public struct AgentAppIconParams: Codable, Equatable, Sendable {
    public var id: String
    /// Pixels, 16 to 256.
    public var size: UInt32

    public init(id: String, size: UInt32) {
        self.id = id
        self.size = size
    }
}

/// A PNG, base64.
public struct AgentAppIcon: Codable, Equatable, Sendable {
    public var png: String
}

public struct AgentAppLaunchParams: Codable, Equatable, Sendable {
    public var id: String
    /// Guest paths of files to open.
    public var files: [String]

    public init(id: String, files: [String] = []) {
        self.id = id
        self.files = files
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        files = try values.decodeIfPresent([String].self, forKey: .files) ?? []
    }
}
