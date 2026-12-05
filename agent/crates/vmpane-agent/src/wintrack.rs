//! The window tracker of seamless mode (`windows.list`, `windows.changed`, `window.*`; Windows guests): which of
//! the signed-in user's top-level windows the Mac shows as windows of their own, and what changed between two
//! looks at them. The rules here are plain functions over what Windows reports ([`RawWindow`]), so they are tested
//! on any host; `os::windows::wintrack` reads the windows and acts on them.
//!
//! The session helper serves these; the daemon relays the requests to it and its `windows.changed` to the host.
//! The first `windows.list` on a connection starts the notifications on it, so a host that never asks gets none.

// The rules are used by the Windows build only, and tested everywhere.
#![cfg_attr(not(windows), allow(dead_code))]

use std::collections::HashMap;
use std::sync::Arc;

use vmpane_agent_proto::error::ErrorCode;
use vmpane_agent_proto::jsonrpc::ErrorObject;
use vmpane_agent_proto::limits::{MAX_WINDOWS, WINDOW_MAX_TITLE};
use vmpane_agent_proto::methods::{
    DisplaySetParams, GuestWindow, WindowIdParams, WindowKind, WindowState, WindowsChanged,
    WindowsList,
};

use crate::connection::{Conn, Reply};

/// Whether this build tracks windows and sets the display ([`vmpane_agent_proto::methods::cap::WINDOWS`],
/// [`vmpane_agent_proto::methods::cap::DISPLAY`]).
pub const SUPPORTED: bool = cfg!(windows);

/// Window styles the rules read (winuser.h).
pub mod style {
    pub const WS_POPUP: u32 = 0x8000_0000;
    pub const WS_CAPTION: u32 = 0x00C0_0000;
    pub const WS_EX_TOPMOST: u32 = 0x0000_0008;
    pub const WS_EX_TRANSPARENT: u32 = 0x0000_0020;
    pub const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
}

/// A top-level window as Windows reports it, before any rule.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RawWindow {
    pub id: u64,
    pub pid: u32,
    /// The program's file name, any case.
    pub app: String,
    pub title: String,
    pub class: String,
    /// The extended frame bounds: `[x, y, width, height]` in display pixels.
    pub rect: [i32; 4],
    pub visible: bool,
    /// Hidden by DWM though "visible": suspended UWP apps, windows of other virtual desktops.
    pub cloaked: bool,
    pub minimized: bool,
    pub maximized: bool,
    pub style: u32,
    pub ex_style: u32,
    pub owner: Option<u64>,
}

/// The shell's own windows: the taskbar, the desktop, and the Start menu, search and notification flyouts. The Mac
/// shows none of them.
const SHELL_CLASSES: [&str; 5] = [
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "Progman",
    "WorkerW",
    "NotifyIconOverflowWindow",
];
const SHELL_APPS: [&str; 4] = [
    "startmenuexperiencehost.exe",
    "searchhost.exe",
    "searchapp.exe",
    "shellexperiencehost.exe",
];

/// What the Mac should show of `raw`, if anything. `own_pid` is the agent's own process: its windows (the
/// drag probe's nearly invisible overlay) are never an app's.
pub fn classify(raw: &RawWindow, own_pid: u32) -> Option<GuestWindow> {
    let app = raw.app.to_lowercase();
    let shell = SHELL_CLASSES.contains(&raw.class.as_str()) || SHELL_APPS.contains(&app.as_str());
    // Click-through windows (shadows, overlays) are decoration, never something to show or click.
    let decoration = raw.ex_style & style::WS_EX_TRANSPARENT != 0;
    let empty = !raw.minimized && (raw.rect[2] <= 0 || raw.rect[3] <= 0);
    if !raw.visible || raw.cloaked || raw.pid == own_pid || shell || decoration || empty {
        return None;
    }
    let captioned = raw.style & style::WS_CAPTION == style::WS_CAPTION;
    let tool = raw.ex_style & style::WS_EX_TOOLWINDOW != 0;
    let kind = if raw.class == "#32768" {
        WindowKind::Menu
    } else if raw.class == "tooltips_class32" || raw.class.ends_with("ToolTip") {
        WindowKind::Tooltip
    } else if captioned && raw.owner.is_some() {
        WindowKind::Dialog
    } else if !captioned && raw.style & style::WS_POPUP != 0 && (raw.owner.is_some() || tool) {
        WindowKind::Popup
    } else {
        WindowKind::Normal
    };
    let state = if raw.minimized {
        WindowState::Minimized
    } else if raw.maximized {
        WindowState::Maximized
    } else {
        WindowState::Normal
    };
    Some(GuestWindow {
        id: raw.id,
        pid: raw.pid,
        app,
        title: cut(&raw.title),
        class: cut(&raw.class),
        rect: raw.rect,
        kind,
        state,
        owner: raw.owner,
        topmost: raw.ex_style & style::WS_EX_TOPMOST != 0,
    })
}

fn cut(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control())
        .take(WINDOW_MAX_TITLE)
        .collect()
}

/// The windows to show, top to bottom, from all top-level windows top to bottom: at most [`MAX_WINDOWS`], and
/// an owner kept only when it is shown too.
pub fn snapshot(raw: &[RawWindow], own_pid: u32) -> Vec<GuestWindow> {
    let mut shown: Vec<GuestWindow> = raw
        .iter()
        .filter_map(|w| classify(w, own_pid))
        .take(MAX_WINDOWS)
        .collect();
    let ids: Vec<u64> = shown.iter().map(|w| w.id).collect();
    for window in &mut shown {
        window.owner = window.owner.filter(|owner| ids.contains(owner));
    }
    shown
}

/// What the host was last told, to send it only the differences.
#[derive(Debug, Default)]
pub struct Tracker {
    seq: u64,
    windows: HashMap<u64, GuestWindow>,
    order: Vec<u64>,
    foreground: Option<u64>,
}

impl Tracker {
    /// The whole list (`windows.list`); what follows is told relative to it.
    pub fn list(&mut self, now: Vec<GuestWindow>, foreground: Option<u64>) -> WindowsList {
        self.seq += 1;
        self.order = now.iter().map(|w| w.id).collect();
        self.foreground = foreground.filter(|id| self.order.contains(id));
        self.windows = now.iter().map(|w| (w.id, w.clone())).collect();
        WindowsList {
            seq: self.seq,
            windows: now,
            foreground: self.foreground,
        }
    }

    /// What changed since the last list or change (`windows.changed`), or None when nothing did.
    pub fn update(
        &mut self,
        now: Vec<GuestWindow>,
        foreground: Option<u64>,
    ) -> Option<WindowsChanged> {
        let order: Vec<u64> = now.iter().map(|w| w.id).collect();
        let foreground = foreground.filter(|id| order.contains(id));
        let upserts: Vec<GuestWindow> = now
            .iter()
            .filter(|w| self.windows.get(&w.id) != Some(w))
            .cloned()
            .collect();
        let mut removed: Vec<u64> = self
            .windows
            .keys()
            .filter(|id| !order.contains(id))
            .copied()
            .collect();
        removed.sort_unstable();
        let reordered = order != self.order;
        if upserts.is_empty() && removed.is_empty() && !reordered && foreground == self.foreground {
            return None;
        }
        self.seq += 1;
        self.windows = now.into_iter().map(|w| (w.id, w)).collect();
        self.foreground = foreground;
        let changed = WindowsChanged {
            seq: self.seq,
            upserts,
            removed,
            order: reordered.then(|| order.clone()),
            foreground,
        };
        self.order = order;
        Some(changed)
    }
}

/// The display mode to use for `wanted` among the driver's `modes`: that size when offered, else the largest that
/// fits inside it, else the smallest there is. None without modes.
pub fn closest_mode(modes: &[(u32, u32)], wanted: (u32, u32)) -> Option<(u32, u32)> {
    let area = |(w, h): (u32, u32)| u64::from(w) * u64::from(h);
    if modes.contains(&wanted) {
        return Some(wanted);
    }
    modes
        .iter()
        .copied()
        .filter(|&(w, h)| w <= wanted.0 && h <= wanted.1)
        .max_by_key(|&m| area(m))
        .or_else(|| modes.iter().copied().min_by_key(|&m| area(m)))
}

#[cfg(not(windows))]
fn unsupported(what: &str) -> ErrorObject {
    ErrorObject::new(
        ErrorCode::CapUnsupported,
        format!("{what} is not served on this system"),
    )
}

/// Session helper: `windows.list`. The first call on a connection starts `windows.changed` on it.
pub async fn list(conn: &Arc<Conn>) -> Result<Reply, ErrorObject> {
    #[cfg(windows)]
    {
        serve::list(conn).await
    }
    #[cfg(not(windows))]
    {
        let _ = conn;
        Err(unsupported("windows.list"))
    }
}

/// Session helper: `window.activate`.
pub async fn activate(params: WindowIdParams) -> Result<Reply, ErrorObject> {
    #[cfg(windows)]
    {
        serve::blocking(move || crate::os::wintrack::activate(params.id)).await
    }
    #[cfg(not(windows))]
    {
        let _ = params;
        Err(unsupported("window.activate"))
    }
}

/// Session helper: `window.close`.
pub async fn close(params: WindowIdParams) -> Result<Reply, ErrorObject> {
    #[cfg(windows)]
    {
        serve::blocking(move || crate::os::wintrack::close(params.id)).await
    }
    #[cfg(not(windows))]
    {
        let _ = params;
        Err(unsupported("window.close"))
    }
}

/// Session helper: `display.set`.
pub async fn display_set(params: DisplaySetParams) -> Result<Reply, ErrorObject> {
    #[cfg(windows)]
    {
        if params.width_px == 0 || params.height_px == 0 || !(0.5..=5.0).contains(&params.scale) {
            return Err(ErrorObject::new(
                ErrorCode::InvalidParams,
                "no such display size or scale",
            ));
        }
        let result = tokio::task::spawn_blocking(move || {
            crate::os::wintrack::set_display(params.width_px, params.height_px, params.scale)
        })
        .await
        .map_err(|_| ErrorObject::new(ErrorCode::InternalError, "setting the display failed"))?
        .map_err(|err| crate::dispatch::io_error("cannot set the display", &err))?;
        Reply::ok(&result)
    }
    #[cfg(not(windows))]
    {
        let _ = params;
        Err(unsupported("display.set"))
    }
}

#[cfg(windows)]
mod serve {
    use std::sync::{Arc, LazyLock, Mutex, PoisonError, Weak};
    use std::time::Duration;

    use vmpane_agent_proto::error::ErrorCode;
    use vmpane_agent_proto::jsonrpc::ErrorObject;
    use vmpane_agent_proto::limits::MAX_WINDOWS_CHANGED_PER_SECOND;
    use vmpane_agent_proto::methods::{Empty, GuestWindow, method};

    use super::{Tracker, snapshot};
    use crate::connection::{Conn, Reply};

    static TRACKER: LazyLock<Mutex<Tracker>> = LazyLock::new(Mutex::default);
    static WAKE: tokio::sync::Notify = tokio::sync::Notify::const_new();
    /// The connection changes go to, and the task sending them.
    static WATCH: Mutex<Option<(Weak<Conn>, tokio::task::AbortHandle)>> = Mutex::new(None);

    async fn look() -> Result<(Vec<GuestWindow>, Option<u64>), ErrorObject> {
        let (raw, foreground) = tokio::task::spawn_blocking(crate::os::wintrack::read_windows)
            .await
            .map_err(|_| {
                ErrorObject::new(ErrorCode::InternalError, "reading the windows failed")
            })?;
        Ok((snapshot(&raw, std::process::id()), foreground))
    }

    pub async fn list(conn: &Arc<Conn>) -> Result<Reply, ErrorObject> {
        let (now, foreground) = look().await?;
        let list = TRACKER
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .list(now, foreground);
        watch(conn);
        Reply::ok(&list)
    }

    /// Sends this connection the changes from now on (and no other connection any more).
    fn watch(conn: &Arc<Conn>) {
        let mut watch = WATCH.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((current, task)) = watch.as_ref()
            && current.ptr_eq(&Arc::downgrade(conn))
            && !task.is_finished()
        {
            return;
        }
        if let Some((_, task)) = watch.take() {
            task.abort();
        }
        crate::os::wintrack::start_hooks(&WAKE);
        let task = tokio::spawn(changes(Arc::downgrade(conn)));
        *watch = Some((Arc::downgrade(conn), task.abort_handle()));
    }

    /// Looks again after every window event (and once a second, for any Windows did not send), at most
    /// `MAX_WINDOWS_CHANGED_PER_SECOND` times a second: events in between are one look.
    async fn changes(conn: Weak<Conn>) {
        let gap = Duration::from_millis(1000 / u64::from(MAX_WINDOWS_CHANGED_PER_SECOND) + 1);
        loop {
            let _ = tokio::time::timeout(Duration::from_secs(1), WAKE.notified()).await;
            let Some(conn) = conn.upgrade() else { return };
            if let Ok((now, foreground)) = look().await {
                let changed = TRACKER
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .update(now, foreground);
                if let Some(changed) = changed
                    && conn
                        .out
                        .notify(method::WINDOWS_CHANGED, &changed)
                        .await
                        .is_err()
                {
                    return;
                }
            }
            drop(conn);
            tokio::time::sleep(gap).await;
        }
    }

    pub async fn blocking(
        call: impl FnOnce() -> std::io::Result<()> + Send + 'static,
    ) -> Result<Reply, ErrorObject> {
        tokio::task::spawn_blocking(call)
            .await
            .map_err(|_| ErrorObject::new(ErrorCode::InternalError, "the window call failed"))?
            .map_err(|err| crate::dispatch::io_error("cannot do it", &err))?;
        Reply::ok(&Empty {})
    }
}

#[cfg(test)]
mod tests {
    use super::style::*;
    use super::*;

    fn app(id: u64, title: &str) -> RawWindow {
        RawWindow {
            id,
            pid: 100 + id as u32,
            app: "Notepad.exe".into(),
            title: title.into(),
            class: "Notepad".into(),
            rect: [10, 20, 800, 600],
            visible: true,
            style: WS_CAPTION,
            ..RawWindow::default()
        }
    }

    #[test]
    fn display_modes_prefer_the_size_then_the_largest_that_fits() {
        let modes = [(1024, 768), (1920, 1080), (2560, 1600), (3840, 2160)];
        assert_eq!(closest_mode(&modes, (2560, 1600)), Some((2560, 1600)));
        assert_eq!(closest_mode(&modes, (3024, 1964)), Some((2560, 1600)));
        assert_eq!(closest_mode(&modes, (800, 600)), Some((1024, 768)));
        assert_eq!(closest_mode(&[], (800, 600)), None);
    }

    #[test]
    fn app_windows_are_shown_with_their_program_lowercased() {
        let shown = classify(&app(1, "Untitled - Notepad"), 7).expect("shown");
        assert_eq!(shown.app, "notepad.exe");
        assert_eq!(shown.kind, WindowKind::Normal);
        assert_eq!(shown.state, WindowState::Normal);
        assert_eq!(shown.rect, [10, 20, 800, 600]);
    }

    #[test]
    fn hidden_cloaked_empty_own_and_click_through_windows_are_not() {
        let hidden = RawWindow {
            visible: false,
            ..app(1, "")
        };
        let cloaked = RawWindow {
            cloaked: true,
            ..app(1, "")
        };
        let empty = RawWindow {
            rect: [0, 0, 0, 30],
            ..app(1, "")
        };
        let own = RawWindow {
            pid: 7,
            ..app(1, "")
        };
        let shadow = RawWindow {
            ex_style: WS_EX_TRANSPARENT,
            ..app(1, "")
        };
        for window in [hidden, cloaked, empty, own, shadow] {
            assert_eq!(classify(&window, 7), None, "{window:?}");
        }
    }

    #[test]
    fn a_minimized_window_is_listed_whatever_its_size() {
        let minimized = RawWindow {
            minimized: true,
            rect: [-32000, -32000, 0, 0],
            ..app(1, "")
        };
        assert_eq!(
            classify(&minimized, 7).expect("listed").state,
            WindowState::Minimized
        );
    }

    #[test]
    fn the_shell_is_never_shown() {
        let taskbar = RawWindow {
            class: "Shell_TrayWnd".into(),
            app: "explorer.exe".into(),
            ..app(1, "")
        };
        let start = RawWindow {
            app: "StartMenuExperienceHost.exe".into(),
            ..app(2, "Start")
        };
        assert_eq!(classify(&taskbar, 7), None);
        assert_eq!(classify(&start, 7), None);
        // Explorer's own folder windows are apps.
        let folder = RawWindow {
            class: "CabinetWClass".into(),
            app: "explorer.exe".into(),
            ..app(3, "Documents")
        };
        assert!(classify(&folder, 7).is_some());
    }

    #[test]
    fn kinds_follow_class_styles_and_owner() {
        let menu = RawWindow {
            class: "#32768".into(),
            style: WS_POPUP,
            ..app(1, "")
        };
        let tip = RawWindow {
            class: "tooltips_class32".into(),
            style: WS_POPUP,
            ..app(2, "")
        };
        let dialog = RawWindow {
            owner: Some(9),
            ..app(3, "Save As")
        };
        let dropdown = RawWindow {
            style: WS_POPUP,
            owner: Some(9),
            ..app(4, "")
        };
        let flyout = RawWindow {
            style: WS_POPUP,
            ex_style: WS_EX_TOOLWINDOW,
            ..app(5, "")
        };
        // A frameless app (Electron) is a popup without a caption, owned by nobody: still an app window.
        let frameless = RawWindow {
            style: WS_POPUP,
            ..app(6, "Visual Studio Code")
        };
        let kinds: Vec<WindowKind> = [menu, tip, dialog, dropdown, flyout, frameless]
            .iter()
            .map(|w| classify(w, 7).expect("shown").kind)
            .collect();
        use WindowKind::*;
        assert_eq!(kinds, [Menu, Tooltip, Dialog, Popup, Popup, Normal]);
    }

    #[test]
    fn titles_lose_control_characters_and_are_cut() {
        let long = "a\u{7}b".to_owned() + &"x".repeat(1000);
        let shown = classify(&app(1, &long), 7).expect("shown");
        assert!(shown.title.starts_with("abx"));
        assert_eq!(shown.title.chars().count(), WINDOW_MAX_TITLE);
    }

    #[test]
    fn snapshot_drops_owners_it_does_not_show() {
        let owner_hidden = RawWindow {
            visible: false,
            ..app(1, "")
        };
        let dialog = RawWindow {
            owner: Some(1),
            ..app(2, "Dialog")
        };
        let shown_owner = app(3, "Main");
        let child = RawWindow {
            owner: Some(3),
            ..app(4, "Child")
        };
        let shown = snapshot(&[owner_hidden, dialog, shown_owner, child], 7);
        let owners: Vec<(u64, Option<u64>)> = shown.iter().map(|w| (w.id, w.owner)).collect();
        assert_eq!(owners, [(2, None), (3, None), (4, Some(3))]);
    }

    #[test]
    fn snapshot_keeps_at_most_the_limit() {
        let many: Vec<RawWindow> = (1..=(MAX_WINDOWS as u64 + 10))
            .map(|id| app(id, ""))
            .collect();
        assert_eq!(snapshot(&many, 7).len(), MAX_WINDOWS);
    }

    fn shown(raw: &[RawWindow]) -> Vec<GuestWindow> {
        snapshot(raw, 7)
    }

    #[test]
    fn changes_name_only_what_moved_came_or_went() {
        let mut tracker = Tracker::default();
        let list = tracker.list(shown(&[app(1, "A"), app(2, "B")]), Some(1));
        assert_eq!(
            (list.seq, list.windows.len(), list.foreground),
            (1, 2, Some(1))
        );
        assert_eq!(
            tracker.update(shown(&[app(1, "A"), app(2, "B")]), Some(1)),
            None
        );

        let moved = RawWindow {
            rect: [50, 60, 800, 600],
            ..app(2, "B")
        };
        let changed = tracker
            .update(shown(&[app(1, "A"), moved]), Some(1))
            .expect("a change");
        assert_eq!(changed.seq, 2);
        assert_eq!(
            changed.upserts.iter().map(|w| w.id).collect::<Vec<_>>(),
            [2]
        );
        assert_eq!((changed.removed.len(), changed.order.clone()), (0, None));

        let changed = tracker
            .update(shown(&[app(3, "C"), app(1, "A")]), Some(3))
            .expect("a change");
        assert_eq!(
            changed.upserts.iter().map(|w| w.id).collect::<Vec<_>>(),
            [3]
        );
        assert_eq!(changed.removed, [2]);
        assert_eq!(changed.order, Some(vec![3, 1]));
        assert_eq!(changed.foreground, Some(3));
    }

    #[test]
    fn raising_a_window_sends_the_order_and_the_foreground_only() {
        let mut tracker = Tracker::default();
        tracker.list(shown(&[app(1, "A"), app(2, "B")]), Some(1));
        let changed = tracker
            .update(shown(&[app(2, "B"), app(1, "A")]), Some(2))
            .expect("a change");
        assert!(changed.upserts.is_empty());
        assert_eq!(changed.order, Some(vec![2, 1]));
        assert_eq!(changed.foreground, Some(2));
    }

    #[test]
    fn the_foreground_is_told_only_when_it_is_a_listed_window() {
        let mut tracker = Tracker::default();
        let list = tracker.list(shown(&[app(1, "A")]), Some(99));
        assert_eq!(list.foreground, None);
        // The taskbar taking the keyboard: no listed window has it, which is a change.
        tracker
            .update(shown(&[app(1, "A")]), Some(1))
            .expect("to window 1");
        let changed = tracker
            .update(shown(&[app(1, "A")]), Some(99))
            .expect("to the shell");
        assert_eq!(changed.foreground, None);
    }
}
