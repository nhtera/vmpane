//! `tray.list` / `tray.click` (Windows guests, session helper): the notification area's app icons (the system
//! tray), for the Mac's menu bar in seamless mode, where the taskbar is hidden. Read and clicked through UI
//! Automation on the taskbar, which Windows only fills while it shows: it shows for the call (on the guest's
//! display only, never on the Mac) and hides again. Nothing is hooked or injected.

// The rules are used by the Windows build only, and tested everywhere.
#![cfg_attr(not(windows), allow(dead_code))]

use vmpane_agent_proto::jsonrpc::ErrorObject;
use vmpane_agent_proto::limits::{MAX_TRAY_ITEMS, WINDOW_MAX_TITLE};
use vmpane_agent_proto::methods::{TrayClickParams, TrayItem, TrayList};

use crate::connection::Reply;

/// Whether this build serves the tray ([`vmpane_agent_proto::methods::cap::TRAY`]).
pub const SUPPORTED: bool = cfg!(windows);

/// An icon as UI Automation has it: its tooltip and where it is (display pixels).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Icon {
    pub name: String,
    pub rect: [i32; 4],
}

/// The icons as listed: at most [`MAX_TRAY_ITEMS`], names cleaned and cut.
pub fn items(icons: &[Icon], pictures: impl Fn(&Icon) -> Option<String>) -> TrayList {
    TrayList {
        items: icons
            .iter()
            .take(MAX_TRAY_ITEMS)
            .enumerate()
            .map(|(index, icon)| TrayItem {
                index: index as u32,
                name: clean(&icon.name),
                png: pictures(icon),
            })
            .collect(),
    }
}

/// Which icon a click means: the one at `index` if it still has that name, else the first with it.
pub fn chosen(icons: &[Icon], click: &TrayClickParams) -> Option<usize> {
    let index = click.index as usize;
    if icons
        .get(index)
        .is_some_and(|icon| clean(&icon.name) == click.name)
    {
        return Some(index);
    }
    icons
        .iter()
        .position(|icon| clean(&icon.name) == click.name)
}

/// A tooltip as one line: line breaks as " - ", control characters dropped, at most [`WINDOW_MAX_TITLE`].
fn clean(name: &str) -> String {
    let line = name
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" - ");
    line.chars()
        .filter(|c| !c.is_control())
        .take(WINDOW_MAX_TITLE)
        .collect()
}

/// The icon's picture: the centre square of its button (the button is wider than its icon), the taskbar's colour
/// (the corners') made transparent. `bgra`: the button's pixels, `width` × `height`, top row first.
pub fn icon_square(width: usize, height: usize, bgra: &[u8]) -> Option<(usize, Vec<u8>)> {
    let side = width.min(height) / 2;
    if side == 0 || bgra.len() != width * height * 4 {
        return None;
    }
    let (left, top) = ((width - side) / 2, (height - side) / 2);
    let background = [bgra[0], bgra[1], bgra[2]];
    let near = |px: &[u8]| (0..3).all(|i| px[i].abs_diff(background[i]) <= 12);
    let mut out = Vec::with_capacity(side * side * 4);
    for y in top..top + side {
        for x in left..left + side {
            let at = (y * width + x) * 4;
            let px = &bgra[at..at + 4];
            if near(px) {
                out.extend_from_slice(&[0, 0, 0, 0]);
            } else {
                out.extend_from_slice(&[px[0], px[1], px[2], 255]);
            }
        }
    }
    Some((side, out))
}

/// Session helper: `tray.list`.
pub async fn list() -> Result<Reply, ErrorObject> {
    #[cfg(windows)]
    {
        let list = tokio::task::spawn_blocking(crate::os::tray::list)
            .await
            .map_err(|_| internal("reading the tray failed"))?
            .map_err(|err| crate::dispatch::io_error("cannot read the tray", &err))?;
        Reply::ok(&list)
    }
    #[cfg(not(windows))]
    {
        Err(unsupported("tray.list"))
    }
}

/// Session helper: `tray.click`.
pub async fn click(params: TrayClickParams) -> Result<Reply, ErrorObject> {
    #[cfg(windows)]
    {
        tokio::task::spawn_blocking(move || crate::os::tray::click(&params))
            .await
            .map_err(|_| internal("clicking the tray failed"))?
            .map_err(|err| crate::dispatch::io_error("cannot click the tray icon", &err))?;
        Reply::ok(&vmpane_agent_proto::methods::Empty {})
    }
    #[cfg(not(windows))]
    {
        let _ = params;
        Err(unsupported("tray.click"))
    }
}

#[cfg(windows)]
fn internal(what: &str) -> ErrorObject {
    ErrorObject::new(vmpane_agent_proto::error::ErrorCode::InternalError, what)
}

#[cfg(not(windows))]
fn unsupported(what: &str) -> ErrorObject {
    ErrorObject::new(
        vmpane_agent_proto::error::ErrorCode::CapUnsupported,
        format!("{what} is not served on this system"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use vmpane_agent_proto::methods::TrayButton;

    fn icon(name: &str) -> Icon {
        Icon {
            name: name.into(),
            rect: [0, 0, 64, 96],
        }
    }

    #[test]
    fn icons_are_listed_with_one_line_names() {
        let list = items(
            &[
                icon("OneDrive - Personal\r\nNot signed in"),
                icon("Security"),
            ],
            |_| None,
        );
        assert_eq!(list.items[0].name, "OneDrive - Personal - Not signed in");
        assert_eq!(list.items[1].index, 1);
        assert_eq!(
            items(&vec![icon("x"); MAX_TRAY_ITEMS + 5], |_| None)
                .items
                .len(),
            MAX_TRAY_ITEMS
        );
    }

    #[test]
    fn a_click_finds_its_icon_by_place_and_name() {
        let icons = [icon("A"), icon("B"), icon("B")];
        let click = |index, name: &str| TrayClickParams {
            index,
            name: name.into(),
            button: TrayButton::Right,
        };
        assert_eq!(chosen(&icons, &click(2, "B")), Some(2));
        // Icons moved: found by name.
        assert_eq!(chosen(&icons, &click(0, "B")), Some(1));
        assert_eq!(chosen(&icons, &click(0, "C")), None);
    }

    #[test]
    fn the_picture_is_the_buttons_centre_without_the_taskbar() {
        // 4×6 button of colour (10, 20, 30); a red pixel in the middle.
        let mut bgra = [10u8, 20, 30, 255].repeat(24);
        let at = (3 * 4 + 1) * 4;
        bgra[at..at + 4].copy_from_slice(&[0, 0, 255, 255]);
        let (side, square) = icon_square(4, 6, &bgra).expect("a square");
        assert_eq!(side, 2);
        // The centre square is x 1..3, y 2..4: the red pixel is its bottom-left one.
        assert_eq!(&square[8..12], &[0, 0, 255, 255]);
        assert_eq!(&square[0..4], &[0, 0, 0, 0]);
        assert!(icon_square(0, 6, &[]).is_none());
    }
}
