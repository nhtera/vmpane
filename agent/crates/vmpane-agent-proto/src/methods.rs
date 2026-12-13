//! Method names, parameters and results. These types are the schema source: `proto/schema` is generated from
//! them (see [`crate::schema`]).
//!
//! Forward compatibility: unknown fields are ignored and optional fields default. A new field that changes
//! what the agent is allowed to do must come with a new cap, and the host sends it only to agents that
//! advertise that cap, so an old agent never silently ignores a restriction.

use std::collections::BTreeMap;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

/// Method and notification names (agent protocol, not the host's control protocol).
pub mod method {
    /// guest → host, first message on every connection.
    pub const HELLO: &str = "hello";
    pub const AGENT_INFO: &str = "agent.info";
    pub const AGENT_PING: &str = "agent.ping";
    /// guest → host notification every few seconds: a write on a connection the host no longer has (after a
    /// VZ snapshot restore the guest's vsock socket survives, the host's does not) fails, so the agent reconnects.
    pub const AGENT_HEARTBEAT: &str = "agent.heartbeat";
    /// host → guest notification `{bytes}`: how many bytes the host has received on this connection, sent to
    /// agents with [`cap::ACK`]. They keep at most a window of unacknowledged bytes in flight.
    pub const TRANSPORT_ACK: &str = "transport.ack";
    pub const EXEC_START: &str = "exec.start";
    pub const EXEC_SIGNAL: &str = "exec.signal";
    /// guest → host notification.
    pub const EXEC_EXITED: &str = "exec.exited";
    pub const FILE_PUSH: &str = "file.push";
    pub const FILE_PULL: &str = "file.pull";
    pub const FILE_STAT: &str = "file.stat";
    pub const FILE_MKDIR_TEMP: &str = "file.mkdirTemp";
    pub const SESSION_REVEAL: &str = "session.reveal";
    pub const CLIPBOARD_GET: &str = "clipboard.get";
    pub const CLIPBOARD_SET: &str = "clipboard.set";
    /// guest → host notification.
    pub const CLIPBOARD_CHANGED: &str = "clipboard.changed";
    pub const DISPLAY_SET: &str = "display.set";
    pub const TIME_SET: &str = "time.set";
    pub const POWER_SHUTDOWN: &str = "power.shutdown";
    pub const NET_ADDRS: &str = "net.addrs";
    pub const PORTS_LISTENING: &str = "ports.listening";
    pub const FS_FREEZE: &str = "fs.freeze";
    pub const FS_THAW: &str = "fs.thaw";
    /// The controls in the user's foreground window, served by the session helper ([`cap::SCREEN`]).
    pub const SCREEN_ELEMENTS: &str = "screen.elements";
    /// Whether the guest shows its login screen, a locked session or a signed-in desktop, answered by the
    /// daemon from what only the system can set ([`cap::SESSION_STATE`]).
    pub const SESSION_STATE: &str = "session.state";
    /// What the system needs of the person: a restart to finish updates, and the system drive's free space,
    /// answered by the daemon ([`cap::SYSTEM_STATUS`], Windows guests).
    pub const SYSTEM_STATUS: &str = "system.status";
    /// The files a drag going on in the guest carries, while the person drags out of the VM's window
    /// ([`cap::DRAG`], served by the session helper).
    pub const DRAG_PROBE: &str = "drag.probe";
    /// How long ago the signed-in user's session last took input (keys, pointer), served by the session helper
    /// ([`cap::INPUT_IDLE`]): after a pause the host sends a key that does nothing alone, until the guest has it.
    pub const INPUT_IDLE: &str = "input.idle";
    /// The signed-in user's top-level windows, top to bottom, served by the session helper ([`cap::WINDOWS`]). The
    /// first call on a connection also starts `windows.changed` on it: an agent never sends that notification to a
    /// host that did not ask, so older hosts never see it.
    pub const WINDOWS_LIST: &str = "windows.list";
    /// guest → host notification: what changed since the last `windows.list` or `windows.changed`, at most
    /// [`crate::limits::MAX_WINDOWS_CHANGED_PER_SECOND`] a second.
    pub const WINDOWS_CHANGED: &str = "windows.changed";
    /// Brings a window to the front and gives it the keyboard, restoring it when minimized ([`cap::WINDOWS`]).
    pub const WINDOW_ACTIVATE: &str = "window.activate";
    /// Asks a window to close, as its close button does (the app may still ask to save) ([`cap::WINDOWS`]).
    pub const WINDOW_CLOSE: &str = "window.close";
    /// Minimizes a window, as its minimize button does ([`cap::WINDOWS`]; agents from 2026-12-11 on: an older one
    /// answers `methodNotFound`).
    pub const WINDOW_MINIMIZE: &str = "window.minimize";
    /// Puts a window at the bottom of the z-order without activating it ([`cap::WINDOWS`]; agents from 2026-12-11
    /// on): seamless mode lowers windows whose Mac windows are on another Space, so they cover nothing shown.
    pub const WINDOW_LOWER: &str = "window.lower";
    /// Readies the desktop for seamless mode, or puts it back ([`cap::WINDOWS`]): the taskbar hidden, the work area
    /// where maximized windows go, transparency effects off (Mica draws the wallpaper into windows).
    pub const SHELL_SEAMLESS: &str = "shell.seamless";
    /// What part of a window a display pixel is (`WM_NCHITTEST`): its title bar, a border, a caption button or its
    /// contents ([`cap::WINDOWS`]). The host moves windows itself when a press lands on a title bar.
    pub const WINDOW_HIT_TEST: &str = "window.hitTest";
    /// Moves (and sizes) a window to a rectangle in display pixels as drawn; answers where Windows put it
    /// ([`cap::WINDOWS`]).
    pub const WINDOW_MOVE: &str = "window.move";
    /// The apps the signed-in user can start (the Start menu's All apps: desktop programs and Store apps), served by
    /// the session helper ([`cap::APPS`]).
    pub const APPS_LIST: &str = "apps.list";
    /// Starts `notifications.shown` on this connection (and no other): the notifications Windows shows from now on
    /// ([`cap::NOTIFICATIONS`]).
    pub const NOTIFICATIONS_WATCH: &str = "notifications.watch";
    /// The notification area's app icons (the system tray), with a picture of each ([`cap::TRAY`]).
    pub const TRAY_LIST: &str = "tray.list";
    /// Clicks a notification-area icon, as the person would there: left (its window or menu) or right (its
    /// menu) ([`cap::TRAY`]).
    pub const TRAY_CLICK: &str = "tray.click";
    /// guest → host notification: a notification Windows showed (a toast), at most
    /// [`crate::limits::MAX_NOTIFICATIONS_PER_MINUTE`] a minute, only to a host that asked.
    pub const NOTIFICATIONS_SHOWN: &str = "notifications.shown";
    /// An app's icon as PNG ([`cap::APPS`]).
    pub const APPS_ICON: &str = "apps.icon";
    /// Starts an app, optionally opening files with it ([`cap::APPS`]).
    pub const APPS_LAUNCH: &str = "apps.launch";
    /// Types text into the window with the keyboard, as Unicode characters (what a Mac input method composed:
    /// Vietnamese Telex, Pinyin, the emoji picker), served by the session helper ([`cap::INPUT_TEXT`]).
    pub const INPUT_TEXT: &str = "input.text";
}

/// Capabilities an agent advertises in `hello`. A method whose cap is missing answers `capUnsupported`.
pub mod cap {
    pub const EXEC: &str = "exec";
    pub const FILE: &str = "file";
    /// Text, image and file clipboard (macOS guests).
    pub const CLIPBOARD: &str = "clipboard";
    /// File lists only (Linux, Windows: text and images go through spice-vdagent).
    pub const CLIPBOARD_FILES: &str = "clipboard.files";
    /// The clipboard also carries formatted text (`html`, `rtf`); older agents refuse those types.
    pub const CLIPBOARD_RICH: &str = "clipboard.rich";
    pub const TIME: &str = "time";
    pub const POWER: &str = "power";
    pub const NET: &str = "net";
    pub const PORTS: &str = "ports";
    pub const DISPLAY: &str = "display";
    pub const FREEZE: &str = "freeze";
    pub const REVEAL: &str = "reveal";
    /// The agent wants `transport.ack` (macOS guests: their vsock stalls with too much in flight).
    pub const ACK: &str = "ack";
    /// `screen.elements`: UI Automation (Windows) or the accessibility tree (macOS, once the user has granted
    /// the agent Accessibility; until then it answers `permissionDenied`).
    pub const SCREEN: &str = "screen";
    /// `exec.start` takes `desktop: true`: the program opens on the logged-in user's desktop, detached.
    pub const DESKTOP: &str = "desktop";
    /// `session.state`.
    pub const SESSION_STATE: &str = "session.state";
    /// `drag.probe` (Windows guests).
    pub const DRAG: &str = "drag";
    /// `input.idle` (Windows guests).
    pub const INPUT_IDLE: &str = "input.idle";
    /// `windows.list`, `windows.changed`, `window.activate`, `window.close` (Windows guests): the guest's app
    /// windows, for showing each as a window of its own on the Mac.
    pub const WINDOWS: &str = "windows";
    /// `input.text` (Windows guests).
    pub const INPUT_TEXT: &str = "input.text";
    /// `apps.list`, `apps.icon`, `apps.launch` (Windows guests).
    pub const APPS: &str = "apps";
    /// `notifications.watch`, `notifications.shown` (Windows guests): the signed-in user's toasts.
    pub const NOTIFICATIONS: &str = "notifications";
    /// `tray.list`, `tray.click` (Windows guests): the notification area's icons.
    pub const TRAY: &str = "tray";
    /// `system.status` (Windows guests).
    pub const SYSTEM_STATUS: &str = "system.status";
}

/// `system.status` result.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SystemStatus {
    /// Updates wait for a restart (Windows Update or servicing says so).
    pub reboot_pending: bool,
    /// The system drive's free and total bytes (for the user, quotas included).
    pub disk_free_bytes: u64,
    pub disk_total_bytes: u64,
}

/// Who sends a method.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub enum Direction {
    HostToGuest,
    GuestToHost,
}

/// An empty object: `{}` as params or result.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct Empty {}

// MARK: hello

/// guest → host, first on every connection. The host answers with the highest version in
/// `[max(minProto, hostMin), min(proto, hostMax)]`, or `protoUnsupported`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct HelloParams {
    /// Newest protocol version the agent speaks.
    pub proto: u32,
    /// Oldest protocol version the agent speaks.
    pub min_proto: u32,
    pub agent_version: String,
    /// `macos`, `linux` or `windows`.
    pub os: String,
    pub arch: String,
    #[serde(default)]
    pub os_version: String,
    #[serde(default)]
    pub caps: Vec<String>,
    /// A logged-in user's session helper is connected to the daemon.
    #[serde(default)]
    pub session: bool,
    /// Per-VM secret from the tools medium; required on TCP, absent on vsock and virtio-serial.
    #[serde(default)]
    pub token: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct HelloResult {
    /// The version both sides use from now on.
    pub proto: u32,
    pub host_version: String,
}

// MARK: agent

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct AgentInfo {
    pub agent_version: String,
    pub proto: u32,
    pub os: String,
    pub arch: String,
    #[serde(default)]
    pub os_version: String,
    #[serde(default)]
    pub caps: Vec<String>,
    #[serde(default)]
    pub session: bool,
    #[serde(default)]
    pub uptime_ms: u64,
}

// MARK: exec

/// Which guest identity runs a command: the logged-in user (through the session helper) or root / LocalSystem
/// (the daemon).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum RunAs {
    #[default]
    User,
    Admin,
}

/// Starts a process. Exactly one of `argv` (run directly) and `shell` (a command line for `/bin/sh -c` or
/// `cmd.exe /c`). Output streams start at once; the end is reported by `exec.exited` after both output
/// streams ended.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ExecStartParams {
    #[serde(default)]
    pub argv: Vec<String>,
    #[serde(default)]
    pub shell: Option<String>,
    /// Added to (and overriding) the identity's environment.
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default, rename = "as")]
    pub run_as: RunAs,
    /// Open a stdin stream (host → guest); otherwise stdin is empty.
    #[serde(default)]
    pub stdin: bool,
    /// Kill the process tree after this long.
    #[serde(default)]
    pub timeout_ms: Option<u64>,
    /// Open it on the logged-in user's desktop (agents with [`cap::DESKTOP`]; `as` must be `user`): started
    /// with the desktop's environment, without output streams, and left running when the host goes away. The
    /// result is [`DesktopStarted`]; `exec.exited` comes once it and everything it started ended, and
    /// `exec.signal` ends them all (a Windows job; a process group elsewhere). On macOS an app bundle's path as
    /// `argv[0]` opens a new instance of the app through LaunchServices (macOS refuses its own apps started any
    /// other way), and the launch follows that app; apps a plain `open` starts are macOS's.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub desktop: bool,
}

/// `exec.start {desktop: true}` result.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct DesktopStarted {
    pub exec_id: u32,
    pub pid: u32,
}

/// Stream ids are guest-allocated (even), `stdin` included: the host sends on it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ExecStartResult {
    pub exec_id: u32,
    pub stdout: u32,
    pub stderr: u32,
    #[serde(default)]
    pub stdin: Option<u32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Signal {
    /// Ctrl-C (`SIGINT`, `CTRL_BREAK_EVENT`).
    Int,
    /// Ask to stop (`SIGTERM`; Windows: same as kill).
    Term,
    /// Kill the whole process tree.
    Kill,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ExecSignalParams {
    pub exec_id: u32,
    pub signal: Signal,
}

/// guest → host notification, once per `exec.start`, after the output streams ended.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ExecExited {
    pub exec_id: u32,
    /// Exit code; None when a signal ended the process.
    #[serde(default)]
    pub code: Option<i32>,
    #[serde(default)]
    pub signal: Option<String>,
    /// The agent killed it because `timeoutMs` passed.
    #[serde(default)]
    pub timed_out: bool,
}

// MARK: files

/// Writes a guest file from a host stream (host-allocated, odd id). The host sends the chunks right after
/// the request; the agent writes to a temporary file beside `path`, checks `size` and `sha256`, then renames.
/// The response comes after the stream ended. An early error response means the agent drops the rest.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FilePushParams {
    /// Absolute guest path; the parent directory must exist.
    pub path: String,
    /// Unix permission bits; ignored on Windows.
    #[serde(default)]
    pub mode: Option<u32>,
    pub size: u64,
    /// Lowercase hex SHA-256 of the whole file.
    pub sha256: String,
    pub stream: u32,
    /// Replace an existing file.
    #[serde(default)]
    pub overwrite: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FilePushResult {
    pub size: u64,
    pub sha256: String,
}

/// Reads a guest file onto a guest-allocated stream. `tooLarge` when the file is bigger than `maxBytes`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FilePullParams {
    pub path: String,
    pub max_bytes: u64,
}

/// The data follows on `stream`; the host checks it received exactly `size` bytes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FilePullResult {
    pub size: u64,
    pub stream: u32,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PathParams {
    pub path: String,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum FileKind {
    #[default]
    File,
    Dir,
    Symlink,
    Other,
}

/// `file.stat` result; does not follow a final symlink.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FileStat {
    pub kind: FileKind,
    pub size: u64,
    /// Unix permission bits; 0 on Windows.
    #[serde(default)]
    pub mode: u32,
    #[serde(default)]
    pub mtime_unix_nanos: i64,
}

/// Creates a new private directory under the user's temp directory (the drag-and-drop drop folder).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct MkdirTempParams {
    #[serde(default)]
    pub prefix: String,
}

// MARK: clipboard

#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema,
)]
#[serde(rename_all = "lowercase")]
pub enum ClipboardType {
    /// UTF-8 text, on a stream.
    Text,
    /// PNG image, on a stream.
    Png,
    /// Absolute guest paths, inline.
    Files,
    /// Formatted text as an HTML document (UTF-8), on a stream; agents with [`cap::CLIPBOARD_RICH`].
    Html,
    /// Formatted text as RTF, on a stream; agents with [`cap::CLIPBOARD_RICH`].
    Rtf,
}

/// One clipboard representation. `text`, `png`, `html` and `rtf` carry `stream` and `size` (≤ 32 MiB); `files`
/// carries `files`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardItem {
    #[serde(rename = "type")]
    pub kind: ClipboardType,
    #[serde(default)]
    pub stream: Option<u32>,
    #[serde(default)]
    pub size: Option<u64>,
    #[serde(default)]
    pub files: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardGetParams {
    pub types: Vec<ClipboardType>,
}

/// `clipboard.get` result (guest-allocated streams) and `clipboard.set` params (host-allocated streams; the
/// response comes after every stream ended).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardContents {
    pub items: Vec<ClipboardItem>,
}

/// guest → host notification when the guest clipboard changes (rate-limited by the host).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardChanged {
    pub types: Vec<ClipboardType>,
    pub seq: u64,
}

/// host → guest notification to agents with [`cap::ACK`]: the host has read `bytes` on this connection.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TransportAck {
    pub bytes: u64,
}

// MARK: display, time, power

/// `display.set` params: the guest display's size in pixels and the text scale to go with it ([`cap::DISPLAY`],
/// Windows guests on virtio-gpu; served by the session helper).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct DisplaySetParams {
    pub width_px: u32,
    pub height_px: u32,
    /// Backing scale of the Mac screen (1 or 2): the guest's text scale follows it (2 is Windows' 200%).
    #[serde(default = "default_scale")]
    pub scale: f64,
}

/// `display.set` result: what the guest now has. The size is the closest mode the display driver offers when it
/// has no mode of the size asked; the scale is what Windows took, or absent when it could not be set.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct DisplaySetResult {
    pub width_px: u32,
    pub height_px: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scale_percent: Option<u32>,
}

fn default_scale() -> f64 {
    1.0
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TimeSetParams {
    pub unix_nanos: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PowerShutdownParams {
    #[serde(default)]
    pub reboot: bool,
    /// Do not wait for applications to close.
    #[serde(default)]
    pub force: bool,
}

// MARK: network

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct NetInterface {
    pub name: String,
    #[serde(default)]
    pub mac: Option<String>,
    #[serde(default)]
    pub ipv4: Vec<String>,
    #[serde(default)]
    pub ipv6: Vec<String>,
}

/// `net.addrs` result. A hint only: the host trusts its own DHCP lease.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct NetAddrs {
    pub interfaces: Vec<NetInterface>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum PortProto {
    Tcp,
    Udp,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ListeningPort {
    pub proto: PortProto,
    /// Bound address (`0.0.0.0`, `::`, `127.0.0.1`, …).
    pub address: String,
    pub port: u16,
    #[serde(default)]
    pub process: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PortsListening {
    pub ports: Vec<ListeningPort>,
}

// MARK: freeze

/// Freezes guest file systems for a disk snapshot. They thaw by themselves after `timeoutMs` (default 10 s,
/// at most 60 s) or when the host disconnects, whichever comes first.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FsFreezeParams {
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

/// Mount points (Linux), volumes (Windows) or nothing (macOS: only a `sync`, not a consistency point).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FsFreezeResult {
    pub frozen: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct FsThawResult {
    pub thawed: Vec<String>,
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::jsonrpc::decode_params;

    #[test]
    fn exec_defaults_to_the_user_and_reads_as() {
        let p: ExecStartParams = decode_params(Some(&json!({"argv": ["id"]}))).unwrap();
        assert_eq!(p.run_as, RunAs::User);
        let p: ExecStartParams =
            decode_params(Some(&json!({"shell": "id", "as": "admin"}))).unwrap();
        assert_eq!(p.run_as, RunAs::Admin);
        assert!(decode_params::<ExecStartParams>(Some(&json!({"as": "root"}))).is_err());
    }

    #[test]
    fn unknown_fields_are_ignored() {
        let p: HelloParams = decode_params(Some(&json!({
            "proto": 2, "minProto": 1, "agentVersion": "1.1", "os": "linux", "arch": "arm64", "future": [1]
        })))
        .unwrap();
        assert_eq!((p.proto, p.min_proto, p.token), (2, 1, None));
    }

    #[test]
    fn clipboard_item_uses_type() {
        let item = ClipboardItem {
            kind: ClipboardType::Text,
            stream: Some(2),
            size: Some(5),
            files: vec![],
        };
        assert_eq!(
            serde_json::to_value(&item).unwrap(),
            json!({"type": "text", "stream": 2, "size": 5, "files": []})
        );
    }
}

// MARK: session state

/// What the guest's screen is, as the system knows it (never from anything the signed-in user can set).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum SessionState {
    /// The login screen: nobody is signed in at the console.
    Greeter,
    /// A signed-in user's session, locked.
    Locked,
    /// A signed-in user's session, unlocked.
    Unlocked,
    /// None of these can be told (no console, or the guest cannot say).
    #[default]
    Unknown,
}

/// `session.state` result.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionStateResult {
    pub state: SessionState,
}

// MARK: input

/// `input.idle` result: milliseconds since the signed-in user's session last took input.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct InputIdleResult {
    pub idle_ms: u64,
}

// MARK: drag

/// `drag.probe` result: what the guest's drag carries now; empty when there is no drag, or not one of files. The
/// guest's drag then ends as a cancelled one once its mouse button goes up (nothing is moved or deleted in it).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct DragProbeResult {
    pub items: Vec<DragItem>,
}

/// One file or folder in a guest drag.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct DragItem {
    /// Absolute guest path.
    pub path: String,
    #[serde(default)]
    pub folder: bool,
}

// MARK: screen

/// `screen.elements` params.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ScreenElementsParams {
    /// At most this many elements (capped at [`crate::limits::SCREEN_MAX_ELEMENTS`]); 0 or absent: that cap.
    #[serde(default)]
    pub max_elements: u32,
}

/// The controls of the foreground window, in reading order, with names cut to
/// [`crate::limits::SCREEN_MAX_NAME`] characters.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ScreenElements {
    pub elements: Vec<ScreenElement>,
    /// More were there than were returned.
    #[serde(default)]
    pub truncated: bool,
    /// The size of the space `rect`s are in when it is not the display's pixels (macOS: the main display in
    /// points); the reader scales them to its image.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub space: Option<[u32; 2]>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ScreenElement {
    /// Lowercase control type: `button`, `edit`, `listitem`, `checkbox`, `menuitem`, `text`, …
    pub role: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    /// `[x, y, width, height]`, origin top left: the display's pixels, or the `space` of the answer.
    pub rect: [i32; 4],
    #[serde(default = "enabled")]
    pub enabled: bool,
    #[serde(default)]
    pub focused: bool,
}

fn enabled() -> bool {
    true
}

// MARK: windows

/// What a guest window is, as its styles tell.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub enum WindowKind {
    /// An app's own window, with a title bar or without one (frameless apps).
    #[default]
    Normal,
    /// A window owned by another, with a title bar: a dialog.
    Dialog,
    /// A borderless pop-up: a drop-down list, a flyout, a splash screen.
    Popup,
    /// A menu (context menus, menu bar menus).
    Menu,
    Tooltip,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub enum WindowState {
    #[default]
    Normal,
    Minimized,
    Maximized,
}

/// One top-level window of the signed-in user's desktop. Every string comes from the guest: untrusted.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct GuestWindow {
    /// The guest's handle for it (an HWND), stable while it exists.
    pub id: u64,
    pub pid: u32,
    /// The program's file name (`notepad.exe`), lowercase.
    pub app: String,
    /// Cut to [`crate::limits::WINDOW_MAX_TITLE`] characters.
    pub title: String,
    /// The window class (`Notepad`, `#32768` for menus), cut like the title.
    pub class: String,
    /// `[x, y, width, height]` in display pixels, origin top left: the window as drawn, without its invisible
    /// resize borders.
    pub rect: [i32; 4],
    pub kind: WindowKind,
    pub state: WindowState,
    /// The window that owns it (a dialog's or a menu's app window), when that is listed too.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<u64>,
    /// Kept above other windows (`WS_EX_TOPMOST`).
    #[serde(default)]
    pub topmost: bool,
    /// The AppUserModelID the taskbar knows the window by (a Store app's, or one a program set for itself), cut
    /// like the title: which of `apps.list`'s apps it belongs to, with the program's file name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub aumid: Option<String>,
}

/// `windows.list` result.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowsList {
    /// Counts up with every change; a `windows.changed` whose `seq` is not one more than the last one seen
    /// means a notification was missed: list again.
    pub seq: u64,
    /// Top to bottom, at most [`crate::limits::MAX_WINDOWS`].
    pub windows: Vec<GuestWindow>,
    /// The window that has the keyboard, when it is one of them.
    #[serde(default)]
    pub foreground: Option<u64>,
    /// `[x, y, width, height]` of other visible windows that are not listed (the taskbar, the Start menu, another
    /// session's notification) but lie above a listed window and cross it: that window's picture shows them there.
    /// At most [`crate::limits::MAX_WINDOWS`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub covers: Vec<[i32; 4]>,
    /// The secure desktop has the screen (a UAC prompt, Ctrl-Alt-Del): no app window takes input until it is
    /// answered, and the tracker cannot see it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub secure_desktop: bool,
}

/// guest → host notification: windows that appeared or changed, windows that went, and the new stacking
/// order when it changed.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowsChanged {
    pub seq: u64,
    #[serde(default)]
    pub upserts: Vec<GuestWindow>,
    #[serde(default)]
    pub removed: Vec<u64>,
    /// All listed windows' ids, top to bottom, when the order changed (or windows came or went).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order: Option<Vec<u64>>,
    /// The window that has the keyboard now, when it is a listed one.
    #[serde(default)]
    pub foreground: Option<u64>,
    /// The unlisted windows that cover listed ones (as in [`WindowsList::covers`]), when they changed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub covers: Option<Vec<[i32; 4]>>,
    /// Whether the secure desktop has the screen ([`WindowsList::secure_desktop`]), when that changed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secure_desktop: Option<bool>,
}

/// `window.activate` / `window.close` / `window.minimize` / `window.lower` params.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowIdParams {
    pub id: u64,
}

/// `shell.seamless` params.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ShellSeamlessParams {
    /// On: hide the taskbar, set the work area, turn transparency effects off. Off: put back what was there.
    pub on: bool,
    /// `[x, y, width, height]` in display pixels where maximized windows go (the Mac screen's visible part); the
    /// whole display when absent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub work_area: Option<[i32; 4]>,
}

/// A notification-area icon (`tray.list`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TrayItem {
    /// Its place among the icons, left to right (for `tray.click`, with the name).
    pub index: u32,
    /// Its tooltip, cut to [`crate::limits::WINDOW_MAX_TITLE`] characters.
    pub name: String,
    /// What it shows, as a PNG, base64 (the taskbar's background made transparent).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub png: Option<String>,
}

/// `tray.list` result: at most [`crate::limits::MAX_TRAY_ITEMS`] icons.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TrayList {
    pub items: Vec<TrayItem>,
}

/// `tray.click` params: the icon at `index` when it is still named `name`, else the first named `name`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TrayClickParams {
    pub index: u32,
    pub name: String,
    /// `left` (the default) or `right`.
    #[serde(default)]
    pub button: TrayButton,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub enum TrayButton {
    #[default]
    Left,
    Right,
}

/// `notifications.shown` params: one toast, its texts cut to [`crate::limits::NOTIFICATION_MAX_TEXT`] characters.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct GuestNotification {
    /// The app that sent it, by its AppUserModelID (an `apps.list` id).
    pub app: String,
    /// Its first line.
    pub title: String,
    /// The lines after it, joined by line breaks.
    #[serde(default)]
    pub body: String,
}

/// `input.text` params: at most [`crate::limits::INPUT_TEXT_MAX`] characters.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct InputTextParams {
    pub text: String,
    /// Backspaces to press first (at most [`crate::limits::INPUT_TEXT_MAX`]): what an input method shows while it
    /// composes is typed, then erased and typed again as it changes.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub erase: u32,
}

fn is_zero(value: &u32) -> bool {
    *value == 0
}

/// `window.hitTest` params: a display pixel.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowHitTestParams {
    pub id: u64,
    pub x: i32,
    pub y: i32,
}

/// What a window part is, as the window itself says (`WM_NCHITTEST`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub enum WindowArea {
    /// Its contents (anything a press does is the app's).
    #[default]
    Client,
    /// Where a drag moves the window.
    Caption,
    /// A resize border or corner.
    Border,
    /// Minimize, maximize, close, the system menu.
    Button,
    /// Not the window's (transparent there, or outside it).
    Nowhere,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowHitTestResult {
    pub area: WindowArea,
}

/// `window.move` params and result: `[x, y, width, height]` in display pixels, the window as drawn (DWM's extended
/// frame bounds, without invisible resize borders).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowMoveParams {
    pub id: u64,
    pub rect: [i32; 4],
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WindowMoveResult {
    pub rect: [i32; 4],
}

/// One app of `apps.list`. Every string is the guest's: untrusted.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct GuestApp {
    /// What `apps.icon` and `apps.launch` take: the app's AppUserModelID or path in the Start menu's apps folder.
    pub id: String,
    /// The name the Start menu shows, cut to [`crate::limits::WINDOW_MAX_TITLE`] characters.
    pub name: String,
}

/// `apps.list` result: at most [`crate::limits::MAX_APPS`], by name.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct AppsList {
    pub apps: Vec<GuestApp>,
}

/// `apps.icon` params: the app, and the icon's size in pixels (16 to 256).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct AppIconParams {
    pub id: String,
    pub size: u32,
}

/// `apps.icon` result: a PNG, base64 (at most [`crate::limits::MAX_STRING`] characters).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct AppIcon {
    pub png: String,
}

/// `apps.launch` params: the app, and guest paths of files to open (each with its default app for now).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct AppLaunchParams {
    pub id: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<String>,
}
