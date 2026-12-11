import Foundation
import VMPaneControl

/// Seamless mode's picture of the guest's app windows, kept from `windows.list` and the `windows.changed` that follow
/// it. Pure: the helper feeds it the agent's messages and shows `shown` as Mac windows.
public struct SeamlessModel: Equatable, Sendable {
    public private(set) var windows: [UInt64: AgentGuestWindow] = [:]
    /// Window ids, top to bottom.
    public private(set) var order: [UInt64] = []
    /// The window with the guest's keyboard, when it is a listed one.
    public private(set) var foreground: UInt64?
    /// The last list's or change's sequence number; nil before the first list.
    public private(set) var seq: UInt64?
    /// Where unlisted guest windows (the taskbar, a notification) lie over listed ones, in guest pixels: the shown
    /// windows' pictures hold their pixels there.
    public private(set) var covers: [CGRect] = []
    /// The secure desktop has the screen (a UAC prompt): no app window takes input until it is answered.
    public private(set) var secureDesktop = false

    public init() {}

    /// What `apply` did with a change.
    public enum Outcome: Equatable, Sendable {
        case applied
        /// A change was missed (or nothing was listed yet): nothing was applied; list again.
        case needsList
    }

    /// Starts over from a whole list.
    public mutating func reset(_ list: AgentWindowsList) {
        let windows = Array(list.windows.prefix(AgentLimits.maxWindows))
        self.windows = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        order = windows.map(\.id).uniqued()
        foreground = list.foreground.flatMap { self.windows[$0] == nil ? nil : $0 }
        covers = Self.rects(list.covers)
        secureDesktop = list.secureDesktop
        seq = list.seq
    }

    private static func rects(_ covers: [[Int32]]) -> [CGRect] {
        covers.prefix(AgentLimits.maxWindows).compactMap(AgentGuestWindow.frame).filter { !$0.isEmpty }
    }

    public mutating func apply(_ changed: AgentWindowsChanged) -> Outcome {
        guard let seq, changed.seq == seq &+ 1 else { return .needsList }
        for id in changed.removed { windows[id] = nil }
        for window in changed.upserts { windows[window.id] = window }
        if windows.count > AgentLimits.maxWindows { return .needsList }
        if let newOrder = changed.order {
            order = newOrder.uniqued().filter { windows[$0] != nil }
        } else {
            order.removeAll { windows[$0] == nil }
        }
        // A window the order does not name (a guest that sent none with a new window) goes on top.
        let unordered = windows.keys.filter { !order.contains($0) }.sorted()
        order.insert(contentsOf: unordered, at: 0)
        foreground = changed.foreground.flatMap { windows[$0] == nil ? nil : $0 }
        if let newCovers = changed.covers { covers = Self.rects(newCovers) }
        if let secure = changed.secureDesktop { secureDesktop = secure }
        self.seq = changed.seq
        return .applied
    }

    /// The windows to show on the Mac, top to bottom: not minimized, with a usable rectangle.
    public var shown: [AgentGuestWindow] {
        order.compactMap { windows[$0] }.filter { window in
            guard window.state != .minimized, let frame = window.frame else { return false }
            return frame.width > 0 && frame.height > 0
        }
    }

    /// App `appID`'s windows (`AgentGuestWindow.belongs(toApp:)`), top to bottom, minimized ones too.
    public func windows(ofApp appID: String) -> [AgentGuestWindow] {
        appWindows.filter { $0.belongs(toApp: appID) }
    }

    /// The app windows the person can pick (the Dock menu), top to bottom: minimized ones too, no menus, tooltips or
    /// untitled windows.
    public var appWindows: [AgentGuestWindow] {
        order.compactMap { windows[$0] }.filter { [.normal, .dialog, .unknown].contains($0.kind) && !$0.title.isEmpty }
    }
}

extension Array where Element: Hashable {
    fileprivate func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
