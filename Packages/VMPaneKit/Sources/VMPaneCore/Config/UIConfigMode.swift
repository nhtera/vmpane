extension UIConfig {
    /// `ui.mode` values: how a Windows VM shows, its desktop in a window (the default) or each app in a Mac window of
    /// its own. Kept as text: a value a later VMPane writes reads as the default here, never as a broken config.
    public enum Mode: String, Sendable { case window, seamless }

    /// `mode` as this VMPane knows it.
    public var showMode: Mode { mode.flatMap(Mode.init(rawValue:)) ?? .window }
}
