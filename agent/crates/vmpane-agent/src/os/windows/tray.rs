//! The notification area through UI Automation (`tray.list`, `tray.click`): its app icons are the taskbar's buttons
//! with the automation id `NotifyItemIcon`. Every icon is promoted to the taskbar itself (`NotifyIconSettings`'
//! `IsPromoted`), so none waits behind "Show hidden icons".

use std::io;
use std::time::Duration;

use vmpane_agent_proto::methods::{TrayButton, TrayClickParams, TrayList};
use windows::Win32::Foundation::RECT;
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoUninitialize};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{
    IUIAutomationElement, IUIAutomationInvokePattern, TreeScope_Descendants,
    UIA_AutomationIdPropertyId, UIA_InvokePatternId,
};
use windows::Win32::UI::WindowsAndMessaging::FindWindowW;
use windows::core::w;

use crate::tray::{Icon, chosen, icon_square, items};

const NOTIFY_ICONS: &str = r"Control Panel\NotifyIconSettings";

pub fn list() -> io::Result<TrayList> {
    super::wintrack::with_taskbar(|| {
        with_com(|| {
            let icons: Vec<Icon> = settled()?.into_iter().map(|(icon, _)| icon).collect();
            Ok(items(&icons, picture))
        })
    })
}

pub fn click(params: &TrayClickParams) -> io::Result<()> {
    super::wintrack::with_taskbar(|| {
        with_com(|| {
            let found = settled()?;
            let icons: Vec<Icon> = found.iter().map(|(icon, _)| icon.clone()).collect();
            let index = chosen(&icons, params).ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    "no such icon in the notification area",
                )
            })?;
            let (icon, element) = &found[index];
            match params.button {
                // SAFETY: an element of this call's UI Automation, on this thread.
                TrayButton::Left => unsafe {
                    let invoke: IUIAutomationInvokePattern = element
                        .GetCurrentPatternAs(UIA_InvokePatternId)
                        .map_err(io::Error::other)?;
                    invoke.Invoke().map_err(io::Error::other)?;
                },
                TrayButton::Right => right_click(icon.rect),
            }
            // What it opens (its menu, a window) opens before the taskbar hides again: a menu then stays.
            std::thread::sleep(Duration::from_millis(500));
            Ok(())
        })
    })
}

fn with_com<T>(body: impl FnOnce() -> io::Result<T>) -> io::Result<T> {
    // SAFETY: initialized and uninitialized on this thread around the body; its interfaces are dropped inside.
    unsafe {
        CoInitializeEx(None, COINIT_MULTITHREADED)
            .ok()
            .map_err(io::Error::other)?;
        let result = body();
        CoUninitialize();
        result
    }
}

/// The icons once the taskbar has laid them out: an icon just promoted out of "Show hidden icons", or a taskbar just
/// shown, can take a few seconds to have any.
fn settled() -> io::Result<Vec<(Icon, IUIAutomationElement)>> {
    for _ in 0..5 {
        let icons = found()?;
        if !icons.is_empty() {
            return Ok(icons);
        }
        std::thread::sleep(Duration::from_millis(700));
    }
    found()
}

/// The icons, left to right, with their elements.
fn found() -> io::Result<Vec<(Icon, IUIAutomationElement)>> {
    // SAFETY: COM is initialized by the caller; the interfaces live within this call.
    unsafe {
        let automation = super::uia::automation().map_err(io::Error::other)?;
        let bar = FindWindowW(w!("Shell_TrayWnd"), None).map_err(io::Error::other)?;
        let root = automation
            .ElementFromHandle(bar)
            .map_err(io::Error::other)?;
        let condition = automation
            .CreatePropertyCondition(UIA_AutomationIdPropertyId, &VARIANT::from("NotifyItemIcon"))
            .map_err(io::Error::other)?;
        let all = root
            .FindAll(TreeScope_Descendants, &condition)
            .map_err(io::Error::other)?;
        let mut icons = Vec::new();
        for index in 0..all.Length().map_err(io::Error::other)? {
            let element = all.GetElement(index).map_err(io::Error::other)?;
            let RECT {
                left,
                top,
                right,
                bottom,
            } = element
                .CurrentBoundingRectangle()
                .map_err(io::Error::other)?;
            if right <= left || bottom <= top {
                continue;
            }
            let name = element
                .CurrentName()
                .map(|n| n.to_string())
                .unwrap_or_default();
            icons.push((
                Icon {
                    name,
                    rect: [left, top, right - left, bottom - top],
                },
                element,
            ));
        }
        icons.sort_by_key(|(icon, _)| icon.rect[0]);
        Ok(icons)
    }
}

/// The icon as it shows on the taskbar, as a base64 PNG.
fn picture(icon: &Icon) -> Option<String> {
    use windows::Win32::Graphics::Gdi::{
        BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CreateCompatibleDC, CreateDIBSection,
        DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, ReleaseDC, SRCCOPY, SelectObject,
    };
    let [x, y, width, height] = icon.rect;
    if !(1..=512).contains(&width) || !(1..=512).contains(&height) {
        return None;
    }
    // SAFETY: GDI objects made here are released here; the DIB's bits are read while it is selected and alive.
    let bgra = unsafe {
        let screen = GetDC(None);
        let memory = CreateCompatibleDC(Some(screen));
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                biHeight: -height, // top row first
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits = std::ptr::null_mut();
        let bitmap = CreateDIBSection(Some(memory), &info, DIB_RGB_COLORS, &mut bits, None, 0);
        let copied = bitmap.ok().map(|bitmap| {
            let old = SelectObject(memory, bitmap.into());
            let ok = BitBlt(memory, 0, 0, width, height, Some(screen), x, y, SRCCOPY).is_ok();
            let pixels = ok.then(|| {
                std::slice::from_raw_parts(bits.cast::<u8>(), (width * height * 4) as usize)
                    .to_vec()
            });
            SelectObject(memory, old);
            let _ = DeleteObject(bitmap.into());
            pixels
        });
        let _ = DeleteDC(memory);
        ReleaseDC(None, screen);
        copied.flatten()?
    };
    let (side, square) = icon_square(width as usize, height as usize, &bgra)?;
    let png = crate::apps::png(side as u32, side as u32, &square)?;
    Some(crate::apps::base64(&png))
}

fn right_click(rect: [i32; 4]) {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        INPUT, INPUT_0, INPUT_MOUSE, MOUSE_EVENT_FLAGS, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP,
        MOUSEINPUT, SendInput,
    };
    use windows::Win32::UI::WindowsAndMessaging::SetCursorPos;
    let button = |flags: MOUSE_EVENT_FLAGS| INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dwFlags: flags,
                ..Default::default()
            },
        },
    };
    // SAFETY: plain input calls; the inputs are of the size given.
    unsafe {
        let _ = SetCursorPos(rect[0] + rect[2] / 2, rect[1] + rect[3] / 2);
        SendInput(
            &[button(MOUSEEVENTF_RIGHTDOWN), button(MOUSEEVENTF_RIGHTUP)],
            std::mem::size_of::<INPUT>() as i32,
        );
    }
}

/// Promotes every notification-area icon to the taskbar; answers the ones it changed.
pub fn promote_all() -> Vec<String> {
    let mut changed = Vec::new();
    for key in subkeys(NOTIFY_ICONS) {
        let path = format!(r"{NOTIFY_ICONS}\{key}");
        if super::wintrack::read_dword(&path, "IsPromoted") != Some(1)
            && super::wintrack::write_dword(&path, "IsPromoted", 1).is_ok()
        {
            changed.push(key);
        }
    }
    changed
}

/// Puts back the icons `promote_all` promoted.
pub fn demote(keys: &[String]) {
    for key in keys {
        let _ = super::wintrack::write_dword(&format!(r"{NOTIFY_ICONS}\{key}"), "IsPromoted", 0);
    }
}

/// The subkeys' names of `HKCU\<path>`.
fn subkeys(path: &str) -> Vec<String> {
    use windows::Win32::System::Registry::{
        HKEY, HKEY_CURRENT_USER, KEY_READ, RegCloseKey, RegEnumKeyExW, RegOpenKeyExW,
    };
    use windows::core::{HSTRING, PWSTR};
    let mut names = Vec::new();
    // SAFETY: the key is opened and closed here; each name is read into a buffer of the length given.
    unsafe {
        let mut key = HKEY::default();
        if RegOpenKeyExW(
            HKEY_CURRENT_USER,
            &HSTRING::from(path),
            Some(0),
            KEY_READ,
            &mut key,
        )
        .is_err()
        {
            return names;
        }
        for index in 0..512 {
            let mut buf = [0u16; 256];
            let mut len = buf.len() as u32;
            if RegEnumKeyExW(
                key,
                index,
                Some(PWSTR(buf.as_mut_ptr())),
                &mut len,
                None,
                None,
                None,
                None,
            )
            .is_err()
            {
                break;
            }
            names.push(String::from_utf16_lossy(&buf[..len as usize]));
        }
        let _ = RegCloseKey(key);
    }
    names
}
