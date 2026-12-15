//! Seamless mode on Windows (session helper): reading the desktop's top-level windows, hearing when they change
//! (out-of-context WinEvent hooks: no DLL goes into other processes), activating and closing them, and setting
//! the display's size and text scale. The rules about which windows count are in `crate::wintrack`.

use std::collections::HashMap;
use std::sync::{LazyLock, Mutex, OnceLock};

use vmpane_agent_proto::methods::DisplaySetResult;
use windows::Win32::Foundation::{CloseHandle, HWND, LPARAM, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{
    DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS, DwmGetWindowAttribute,
};
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
use windows::Win32::System::Threading::{
    OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW,
};
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook};
use windows::Win32::UI::WindowsAndMessaging::{
    DispatchMessageW, EnumWindows, GA_ROOT, GW_OWNER, GWL_EXSTYLE, GWL_STYLE, GetAncestor,
    GetClassNameW, GetDesktopWindow, GetForegroundWindow, GetMessageW, GetWindow, GetWindowLongW,
    GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindow, IsWindowVisible, IsZoomed, MSG,
    PostMessageW, SC_MINIMIZE, SW_RESTORE, SetForegroundWindow, ShowWindow, TranslateMessage,
    WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS, WM_CLOSE, WM_SYSCOMMAND,
};
use windows::core::{BOOL, PWSTR};

use crate::wintrack::RawWindow;

/// The desktop's top-level windows, top to bottom, and the one in the foreground.
pub fn read_windows() -> (Vec<RawWindow>, Option<u64>) {
    let mut handles: Vec<HWND> = Vec::new();
    // SAFETY: the callback only pushes to the Vec behind `lparam`, which outlives the call.
    unsafe {
        let _ = EnumWindows(
            Some(collect),
            LPARAM(std::ptr::from_mut(&mut handles) as isize),
        );
    }
    let mut names = PROCESS_NAMES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut aumids = AUMIDS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    // Forget processes no listed window belongs to any more (pids are reused), and windows that are gone.
    let mut seen = HashMap::new();
    let mut seen_windows = HashMap::new();
    // The property stores are COM objects: COM on this (pool) thread for the look, undone after it, as
    // `apps` does, so the thread is left as it was found (a thread kept in another mode breaks the next user).
    // SAFETY: no pointers; a success is balanced by the uninitialize below.
    let com = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.is_ok();
    let windows = handles
        .into_iter()
        .map(|hwnd| {
            let mut window = read_window(hwnd, &mut names);
            if com && window.visible && !window.cloaked {
                window.aumid = aumid(hwnd, &mut aumids);
            }
            seen.insert(window.pid, ());
            seen_windows.insert(window.id, ());
            window
        })
        .collect();
    names.retain(|pid, _| seen.contains_key(pid));
    aumids.retain(|window, _| seen_windows.contains_key(window));
    if com {
        // SAFETY: balances the initialize above, on this thread; nothing COM made outlives the look.
        unsafe { CoUninitialize() };
    }
    // SAFETY: no arguments.
    let foreground = unsafe { GetForegroundWindow() };
    (windows, (!foreground.is_invalid()).then(|| id(foreground)))
}

static PROCESS_NAMES: LazyLock<Mutex<HashMap<u32, String>>> = LazyLock::new(Mutex::default);

/// Windows' AppUserModelIDs as last read, and when: one that has none yet is asked again a little later (a Store
/// app's frame gets its id once the app is up).
static AUMIDS: LazyLock<Mutex<HashMap<u64, ReadAumid>>> = LazyLock::new(Mutex::default);

/// A window's AppUserModelID (none yet) and when it was read.
type ReadAumid = (Option<String>, std::time::Instant);

fn aumid(hwnd: HWND, known: &mut HashMap<u64, ReadAumid>) -> Option<String> {
    let now = std::time::Instant::now();
    match known.get(&id(hwnd)) {
        Some((Some(found), _)) => return Some(found.clone()),
        Some((None, when)) if now.duration_since(*when) < std::time::Duration::from_secs(2) => {
            return None;
        }
        _ => {}
    }
    // A packaged app's windows (Notepad, Terminal) often have none of their own: their process's is theirs.
    let found = read_aumid(hwnd).or_else(|| {
        let mut pid = 0u32;
        // SAFETY: the handle by value, the pid into a local.
        unsafe { GetWindowThreadProcessId(hwnd, Some(&mut pid)) };
        process_aumid(pid)
    });
    known.insert(id(hwnd), (found.clone(), now));
    found
}

/// The window's `System.AppUserModel.ID`, from its property store.
fn read_aumid(hwnd: HWND) -> Option<String> {
    use windows::Win32::Foundation::PROPERTYKEY;
    use windows::Win32::System::Com::CoTaskMemFree;
    use windows::Win32::System::Com::StructuredStorage::PropVariantToStringAlloc;
    use windows::Win32::UI::Shell::PropertiesSystem::{
        IPropertyStore, SHGetPropertyStoreForWindow,
    };
    // propkey.h: PKEY_AppUserModel_ID.
    const APP_USER_MODEL_ID: PROPERTYKEY = PROPERTYKEY {
        fmtid: windows_core::GUID::from_u128(0x9f4c2855_9f79_4b39_a8d0_e1d42de1d5f3),
        pid: 5,
    };
    // SAFETY: the handle is passed by value; the returned string is the caller's to free, freed here.
    unsafe {
        let store: IPropertyStore = SHGetPropertyStoreForWindow(hwnd).ok()?;
        let value = store.GetValue(&APP_USER_MODEL_ID).ok()?;
        let text = PropVariantToStringAlloc(&value).ok()?;
        let found = text.to_string().ok();
        CoTaskMemFree(Some(text.0 as *const std::ffi::c_void));
        found.filter(|aumid| !aumid.is_empty() && aumid.len() <= 1024)
    }
}

unsafe extern "system" fn collect(hwnd: HWND, lparam: LPARAM) -> BOOL {
    // SAFETY: `lparam` is the `&mut Vec<HWND>` read_windows passed, alive during EnumWindows.
    let handles = unsafe { &mut *(lparam.0 as *mut Vec<HWND>) };
    handles.push(hwnd);
    true.into()
}

fn id(hwnd: HWND) -> u64 {
    hwnd.0 as usize as u64
}

fn hwnd(id: u64) -> HWND {
    HWND(id as usize as *mut std::ffi::c_void)
}

fn read_window(hwnd: HWND, names: &mut HashMap<u32, String>) -> RawWindow {
    let mut pid = 0u32;
    // SAFETY: every call takes the handle by value and writes only into the locals given; a window that is gone
    // by now just reads as empty.
    unsafe {
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        let mut cloaked = 0u32;
        let _ = DwmGetWindowAttribute(
            hwnd,
            DWMWA_CLOAKED,
            std::ptr::from_mut(&mut cloaked).cast(),
            std::mem::size_of::<u32>() as u32,
        );
        let mut frame = RECT::default();
        let _ = DwmGetWindowAttribute(
            hwnd,
            DWMWA_EXTENDED_FRAME_BOUNDS,
            std::ptr::from_mut(&mut frame).cast(),
            std::mem::size_of::<RECT>() as u32,
        );
        let owner = GetWindow(hwnd, GW_OWNER).ok().filter(|o| !o.is_invalid());
        RawWindow {
            id: id(hwnd),
            pid,
            app: names
                .entry(pid)
                .or_insert_with(|| process_name(pid))
                .clone(),
            title: text(|buf| GetWindowTextW(hwnd, buf)),
            class: text(|buf| GetClassNameW(hwnd, buf)),
            rect: [
                frame.left,
                frame.top,
                frame.right - frame.left,
                frame.bottom - frame.top,
            ],
            visible: IsWindowVisible(hwnd).as_bool(),
            cloaked: cloaked != 0,
            minimized: IsIconic(hwnd).as_bool(),
            maximized: IsZoomed(hwnd).as_bool(),
            style: GetWindowLongW(hwnd, GWL_STYLE) as u32,
            ex_style: GetWindowLongW(hwnd, GWL_EXSTYLE) as u32,
            owner: owner.map(id),
            alpha: layered_alpha(hwnd),
            aumid: None,
        }
    }
}

/// A layered window's constant opacity, when it is layered with one (`SetLayeredWindowAttributes` with LWA_ALPHA).
fn layered_alpha(hwnd: HWND) -> Option<u8> {
    use windows::Win32::UI::WindowsAndMessaging::{
        GetLayeredWindowAttributes, LAYERED_WINDOW_ATTRIBUTES_FLAGS, LWA_ALPHA, WS_EX_LAYERED,
    };
    // SAFETY: reads into locals; fails harmlessly for a window that is not layered or is gone.
    unsafe {
        if GetWindowLongW(hwnd, GWL_EXSTYLE) as u32 & WS_EX_LAYERED.0 == 0 {
            return None;
        }
        let (mut alpha, mut flags) = (0u8, LAYERED_WINDOW_ATTRIBUTES_FLAGS(0));
        GetLayeredWindowAttributes(hwnd, None, Some(&mut alpha), Some(&mut flags)).ok()?;
        (flags.0 & LWA_ALPHA.0 != 0).then_some(alpha)
    }
}

fn text(read: impl FnOnce(&mut [u16]) -> i32) -> String {
    let mut buf = [0u16; 512];
    let len = read(&mut buf).clamp(0, buf.len() as i32) as usize;
    String::from_utf16_lossy(&buf[..len])
}

/// A packaged process's AppUserModelID (`GetApplicationUserModelId`); none for a plain desktop program.
fn process_aumid(pid: u32) -> Option<String> {
    use windows::Win32::Foundation::ERROR_SUCCESS;
    use windows::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
    // SAFETY: the handle is closed once; the buffer is valid for the length passed.
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 1024];
        let mut len = buf.len() as u32;
        let read = GetApplicationUserModelId(process, &mut len, Some(PWSTR(buf.as_mut_ptr())));
        let _ = CloseHandle(process);
        // The length counts the terminating null.
        (read == ERROR_SUCCESS && len > 1)
            .then(|| String::from_utf16_lossy(&buf[..(len as usize - 1).min(buf.len())]))
    }
}

/// `notepad.exe` for a pid, or empty when Windows will not say (a protected process).
fn process_name(pid: u32) -> String {
    // SAFETY: the handle is closed once; the buffer is valid for its length.
    unsafe {
        let Ok(process) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return String::new();
        };
        let mut buf = [0u16; 1024];
        let mut len = buf.len() as u32;
        let read = QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            PWSTR(buf.as_mut_ptr()),
            &mut len,
        );
        let _ = CloseHandle(process);
        if read.is_err() {
            return String::new();
        }
        let path = String::from_utf16_lossy(&buf[..len as usize]);
        path.rsplit('\\').next().unwrap_or_default().to_owned()
    }
}

/// Window events that can change what the tracker reports (winuser.h).
const EVENT_SYSTEM_FOREGROUND: u32 = 0x0003;
const EVENT_SYSTEM_MINIMIZEEND: u32 = 0x0017;
const EVENT_OBJECT_CREATE: u32 = 0x8000;
const EVENT_OBJECT_NAMECHANGE: u32 = 0x800C;
const EVENT_OBJECT_CLOAKED: u32 = 0x8017;
const EVENT_OBJECT_UNCLOAKED: u32 = 0x8018;

static WAKE: OnceLock<&'static tokio::sync::Notify> = OnceLock::new();

/// Wakes `wake` whenever a top-level window may have changed: created, destroyed, shown, hidden, moved, renamed,
/// raised, minimized, restored, cloaked. The hooks live on a thread of their own with a message loop (out-of-context
/// hooks are called through it), for the process's lifetime; a second call does nothing.
pub fn start_hooks(wake: &'static tokio::sync::Notify) {
    if WAKE.set(wake).is_err() {
        return;
    }
    let started = std::thread::Builder::new()
        .name("window-events".into())
        .spawn(|| {
            let flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
            // SAFETY: the hooks call `event`, a plain function; this thread pumps the messages they arrive by and
            // never ends, so they never outlive it.
            unsafe {
                let ranges = [
                    (EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_MINIMIZEEND),
                    (EVENT_OBJECT_CREATE, EVENT_OBJECT_NAMECHANGE),
                    (EVENT_OBJECT_CLOAKED, EVENT_OBJECT_UNCLOAKED),
                ];
                for (min, max) in ranges {
                    if SetWinEventHook(min, max, None, Some(event), 0, 0, flags).is_invalid() {
                        tracing::warn!(min, max, "cannot hook window events");
                    }
                }
                let mut msg = MSG::default();
                while GetMessageW(&mut msg, None, 0, 0).as_bool() {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
        });
    if let Err(err) = started {
        tracing::warn!(%err, "cannot start the window event thread");
    }
}

unsafe extern "system" fn event(
    _hook: HWINEVENTHOOK,
    event: u32,
    hwnd: HWND,
    object: i32,
    child: i32,
    _thread: u32,
    _time: u32,
) {
    if hwnd.is_invalid() {
        return;
    }
    // SAFETY: both take any handle; a stale one answers with another window or none, which only skips a wake-up.
    let (is_root, is_desktop) = unsafe {
        (
            GetAncestor(hwnd, GA_ROOT) == hwnd,
            GetDesktopWindow() == hwnd,
        )
    };
    if crate::wintrack::wakes(event, object, child, is_root, is_desktop)
        && let Some(wake) = WAKE.get()
    {
        wake.notify_one();
    }
}

/// Brings the window forward with the keyboard, restored first when minimized. Windows lets only the process the
/// person last used take the foreground; an Alt press of our own makes us that process (the long-standing way
/// around it), so the second try succeeds.
pub fn activate(id: u64) -> std::io::Result<()> {
    let hwnd = live(id)?;
    // SAFETY: the handle was just checked; the calls take it by value.
    unsafe {
        if IsIconic(hwnd).as_bool() {
            let _ = ShowWindow(hwnd, SW_RESTORE);
        }
        if SetForegroundWindow(hwnd).as_bool() {
            return Ok(());
        }
        tap_alt();
        if SetForegroundWindow(hwnd).as_bool() {
            Ok(())
        } else {
            Err(std::io::Error::other(
                "Windows kept another window in front",
            ))
        }
    }
}

fn tap_alt() {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        INPUT, INPUT_0, INPUT_KEYBOARD, KEYBD_EVENT_FLAGS, KEYBDINPUT, KEYEVENTF_KEYUP, SendInput,
        VK_MENU,
    };
    let key = |flags: KEYBD_EVENT_FLAGS| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VK_MENU,
                dwFlags: flags,
                ..Default::default()
            },
        },
    };
    // SAFETY: two plain keyboard inputs of the size given.
    unsafe {
        SendInput(
            &[key(KEYBD_EVENT_FLAGS(0)), key(KEYEVENTF_KEYUP)],
            std::mem::size_of::<INPUT>() as i32,
        );
    }
}

/// Asks the window to close, as its close button does.
pub fn close(id: u64) -> std::io::Result<()> {
    let hwnd = live(id)?;
    // SAFETY: a posted message carries no pointers.
    unsafe { PostMessageW(Some(hwnd), WM_CLOSE, WPARAM(0), LPARAM(0)) }
        .map_err(std::io::Error::other)
}

/// Whether the secure desktop has the screen (a UAC prompt, Ctrl-Alt-Del, the lock screen): the user's session
/// cannot open the input desktop then (`Winlogon` is not theirs).
pub fn secure_desktop() -> bool {
    use windows::Win32::System::StationsAndDesktops::{
        CloseDesktop, DESKTOP_CONTROL_FLAGS, DESKTOP_READOBJECTS, OpenInputDesktop,
    };
    // SAFETY: no pointers; the handle is closed here.
    unsafe {
        match OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS) {
            Ok(desktop) => {
                let _ = CloseDesktop(desktop);
                false
            }
            Err(_) => true,
        }
    }
}

/// Minimizes the window, as its minimize button does (the app hears `SC_MINIMIZE` and may refuse, as it may there).
pub fn minimize(id: u64) -> std::io::Result<()> {
    let hwnd = live(id)?;
    // SAFETY: a posted message carries no pointers.
    unsafe {
        PostMessageW(
            Some(hwnd),
            WM_SYSCOMMAND,
            WPARAM(SC_MINIMIZE as usize),
            LPARAM(0),
        )
    }
    .map_err(std::io::Error::other)
}

/// Puts the window at the bottom of the z-order, where it covers nothing, without activating, moving or sizing it.
pub fn lower(id: u64) -> std::io::Result<()> {
    use windows::Win32::UI::WindowsAndMessaging::{
        HWND_BOTTOM, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SetWindowPos,
    };
    let hwnd = live(id)?;
    // SAFETY: the handle was just checked; no pointers.
    unsafe {
        SetWindowPos(
            hwnd,
            Some(HWND_BOTTOM),
            0,
            0,
            0,
            0,
            SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE,
        )
    }
    .map_err(std::io::Error::other)
}

fn live(id: u64) -> std::io::Result<HWND> {
    let hwnd = hwnd(id);
    // SAFETY: IsWindow accepts any value.
    if id == 0 || !unsafe { IsWindow(Some(hwnd)) }.as_bool() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "no such window",
        ));
    }
    Ok(hwnd)
}

/// Sets the primary display to `width`×`height` pixels, or the closest mode the driver offers (the largest that
/// fits, else the smallest), and its text scale to `scale`×100 % when Windows allows it.
pub fn set_display(width: u32, height: u32, scale: f64) -> std::io::Result<DisplaySetResult> {
    use windows::Win32::Graphics::Gdi::{
        CDS_UPDATEREGISTRY, ChangeDisplaySettingsExW, DEVMODEW, DISP_CHANGE_SUCCESSFUL,
        DM_PELSHEIGHT, DM_PELSWIDTH, ENUM_CURRENT_SETTINGS, ENUM_DISPLAY_SETTINGS_MODE,
        EnumDisplaySettingsW,
    };
    let mut modes = Vec::new();
    let mut current = (0, 0);
    // SAFETY: each DEVMODEW is initialized with its size, as the calls require.
    unsafe {
        let mut mode = DEVMODEW {
            dmSize: std::mem::size_of::<DEVMODEW>() as u16,
            ..Default::default()
        };
        if EnumDisplaySettingsW(None, ENUM_CURRENT_SETTINGS, &mut mode).as_bool() {
            current = (mode.dmPelsWidth, mode.dmPelsHeight);
        }
        let mut index = 0;
        while EnumDisplaySettingsW(None, ENUM_DISPLAY_SETTINGS_MODE(index), &mut mode).as_bool() {
            modes.push((mode.dmPelsWidth, mode.dmPelsHeight));
            index += 1;
        }
    }
    let (w, h) = crate::wintrack::closest_mode(&modes, (width, height)).unwrap_or(current);
    if (w, h) != current {
        let mode = DEVMODEW {
            dmSize: std::mem::size_of::<DEVMODEW>() as u16,
            dmFields: DM_PELSWIDTH | DM_PELSHEIGHT,
            dmPelsWidth: w,
            dmPelsHeight: h,
            ..Default::default()
        };
        // SAFETY: the mode lives across the call.
        let changed =
            unsafe { ChangeDisplaySettingsExW(None, Some(&mode), None, CDS_UPDATEREGISTRY, None) };
        if changed != DISP_CHANGE_SUCCESSFUL {
            return Err(std::io::Error::other(format!(
                "Windows refused {w}×{h} (code {})",
                changed.0
            )));
        }
    }
    let wanted = (scale * 100.0).round() as u32;
    let scale_percent = match dpi::set_scale(wanted) {
        Ok(percent) => Some(percent),
        Err(err) => {
            tracing::warn!(%err, wanted, "cannot set the display's text scale");
            None
        }
    };
    Ok(DisplaySetResult {
        width_px: w,
        height_px: h,
        scale_percent,
    })
}

/// The display's scale ("Make everything bigger" in Settings). Windows has no documented call for it: Settings
/// uses DisplayConfig packets -3 (get) and -4 (set), relative to the display's recommended scale, which many tools
/// use too. It takes effect at once for apps that follow per-monitor DPI changes (most of Windows' own).
mod dpi {
    use windows::Win32::Devices::Display::{
        DISPLAYCONFIG_DEVICE_INFO_HEADER, DISPLAYCONFIG_DEVICE_INFO_TYPE, DISPLAYCONFIG_MODE_INFO,
        DISPLAYCONFIG_PATH_INFO, DisplayConfigGetDeviceInfo, DisplayConfigSetDeviceInfo,
        GetDisplayConfigBufferSizes, QDC_ONLY_ACTIVE_PATHS, QueryDisplayConfig,
    };

    /// The steps Settings offers, in percent.
    const STEPS: [u32; 12] = [100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500];

    #[repr(C)]
    struct ScaleGet {
        header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
        min_rel: i32,
        cur_rel: i32,
        max_rel: i32,
    }

    #[repr(C)]
    struct ScaleSet {
        header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
        rel: i32,
    }

    /// Sets the primary path's scale to the step closest to `percent` within what the display allows; returns
    /// the step it has now.
    pub fn set_scale(percent: u32) -> std::io::Result<u32> {
        let header = primary_source()?;
        let mut get = ScaleGet {
            header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                r#type: DISPLAYCONFIG_DEVICE_INFO_TYPE(-3),
                size: std::mem::size_of::<ScaleGet>() as u32,
                ..header
            },
            min_rel: 0,
            cur_rel: 0,
            max_rel: 0,
        };
        // SAFETY: the packet starts with its header, sized as the call reads it.
        let read = unsafe { DisplayConfigGetDeviceInfo(&mut get.header) };
        if read != 0 {
            return Err(std::io::Error::other(format!(
                "reading the scale failed ({read})"
            )));
        }
        // Relative steps count from the recommended one, which is `-min_rel` steps above 100 %.
        let recommended = -get.min_rel;
        let wanted = STEPS
            .iter()
            .enumerate()
            .min_by_key(|(_, step)| step.abs_diff(percent))
            .map_or(0, |(index, _)| index as i32);
        let rel = (wanted - recommended).clamp(get.min_rel, get.max_rel);
        if rel != get.cur_rel {
            let set = ScaleSet {
                header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                    r#type: DISPLAYCONFIG_DEVICE_INFO_TYPE(-4),
                    size: std::mem::size_of::<ScaleSet>() as u32,
                    ..header
                },
                rel,
            };
            // SAFETY: as above.
            let written = unsafe { DisplayConfigSetDeviceInfo(&set.header) };
            if written != 0 {
                return Err(std::io::Error::other(format!(
                    "setting the scale failed ({written})"
                )));
            }
        }
        let index = usize::try_from(recommended + rel)
            .unwrap_or(0)
            .min(STEPS.len() - 1);
        Ok(STEPS[index])
    }

    /// The header naming the first active path's source (the primary display of a one-display VM).
    fn primary_source() -> std::io::Result<DISPLAYCONFIG_DEVICE_INFO_HEADER> {
        let (mut paths_len, mut modes_len) = (0u32, 0u32);
        // SAFETY: the buffers are sized from the first call and live across the second.
        unsafe {
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut paths_len, &mut modes_len)
                .ok()
                .map_err(std::io::Error::other)?;
            let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); paths_len as usize];
            let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); modes_len as usize];
            QueryDisplayConfig(
                QDC_ONLY_ACTIVE_PATHS,
                &mut paths_len,
                paths.as_mut_ptr(),
                &mut modes_len,
                modes.as_mut_ptr(),
                None,
            )
            .ok()
            .map_err(std::io::Error::other)?;
            let path = paths
                .first()
                .ok_or_else(|| std::io::Error::other("no active display"))?;
            Ok(DISPLAYCONFIG_DEVICE_INFO_HEADER {
                adapterId: path.sourceInfo.adapterId,
                id: path.sourceInfo.id,
                ..Default::default()
            })
        }
    }
}

/// Runs `op` with the taskbar shown (seamless mode hides it: the notification area's icons are in UI Automation only
/// while it shows), then hides it again and puts back the work area. Outside seamless mode, just `op`.
pub fn with_taskbar<T>(op: impl FnOnce() -> T) -> T {
    use windows::Win32::UI::WindowsAndMessaging::{
        SPI_SETWORKAREA, SPIF_SENDCHANGE, SystemParametersInfoW,
    };
    let mut before = SHELL_BEFORE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(state) = before.as_mut() else {
        drop(before);
        return op();
    };
    state.promoted.extend(crate::os::tray::promote_all());
    taskbar(true);
    std::thread::sleep(std::time::Duration::from_millis(600));
    let result = op();
    taskbar(false);
    let mut area = state.current;
    // SAFETY: SPI_SETWORKAREA reads one RECT.
    let _ = unsafe {
        SystemParametersInfoW(
            SPI_SETWORKAREA,
            0,
            Some(std::ptr::from_mut(&mut area).cast()),
            SPIF_SENDCHANGE,
        )
    };
    result
}

/// What `shell.seamless {on}` changed, to put back at `{on: false}`.
struct ShellBefore {
    work_area: RECT,
    transparency: Option<u32>,
    /// The work area seamless mode set last (put back after the taskbar showed for the tray).
    current: RECT,
    /// Notification-area icons this mode promoted (`NotifyIconSettings` subkeys), demoted again when it ends.
    promoted: Vec<String>,
}

static SHELL_BEFORE: Mutex<Option<ShellBefore>> = Mutex::new(None);

const PERSONALIZE: &str = r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize";

/// Seamless mode's desktop: the taskbar hidden (and set to hide itself, so Explorer does not bring it back over the
/// work area), the work area where maximized windows go, and transparency effects off: with them on, Windows 11
/// draws the wallpaper into windows (Mica), which the Mac would show inside each app. Off puts back what on found.
pub fn shell_seamless(on: bool, work_area: Option<[i32; 4]>) -> std::io::Result<()> {
    use windows::Win32::UI::WindowsAndMessaging::{
        SPI_GETWORKAREA, SPI_SETWORKAREA, SPIF_SENDCHANGE, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS,
        SystemParametersInfoW,
    };
    let mut before = SHELL_BEFORE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if on {
        if before.is_none() {
            let mut area = RECT::default();
            // SAFETY: SPI_GETWORKAREA writes one RECT.
            unsafe {
                SystemParametersInfoW(
                    SPI_GETWORKAREA,
                    0,
                    Some(std::ptr::from_mut(&mut area).cast()),
                    SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
                )
            }
            .map_err(std::io::Error::other)?;
            *before = Some(ShellBefore {
                work_area: area,
                transparency: read_dword(PERSONALIZE, "EnableTransparency"),
                current: area,
                promoted: Vec::new(),
            });
        }
        taskbar(false);
        write_dword(PERSONALIZE, "EnableTransparency", 0)?;
        let mut area = match work_area {
            Some([x, y, w, h]) => RECT {
                left: x,
                top: y,
                right: x + w,
                bottom: y + h,
            },
            None => display_rect(),
        };
        // SAFETY: SPI_SETWORKAREA reads one RECT.
        unsafe {
            SystemParametersInfoW(
                SPI_SETWORKAREA,
                0,
                Some(std::ptr::from_mut(&mut area).cast()),
                SPIF_SENDCHANGE,
            )
        }
        .map_err(std::io::Error::other)?;
        if let Some(state) = before.as_mut() {
            state.current = area;
            let promoted = crate::os::tray::promote_all();
            state.promoted.extend(promoted);
        }
    } else if let Some(mut previous) = before.take() {
        crate::os::tray::demote(&previous.promoted);
        taskbar(true);
        match previous.transparency {
            Some(value) => write_dword(PERSONALIZE, "EnableTransparency", value)?,
            None => write_dword(PERSONALIZE, "EnableTransparency", 1)?,
        }
        // SAFETY: as above.
        unsafe {
            SystemParametersInfoW(
                SPI_SETWORKAREA,
                0,
                Some(std::ptr::from_mut(&mut previous.work_area).cast()),
                SPIF_SENDCHANGE,
            )
        }
        .map_err(std::io::Error::other)?;
    }
    settings_changed("ImmersiveColorSet");
    Ok(())
}

/// The primary display in pixels.
fn display_rect() -> RECT {
    use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};
    // SAFETY: no pointers.
    unsafe {
        RECT {
            left: 0,
            top: 0,
            right: GetSystemMetrics(SM_CXSCREEN),
            bottom: GetSystemMetrics(SM_CYSCREEN),
        }
    }
}

/// Shows or hides every taskbar, and sets it to hide itself while hidden.
fn taskbar(show: bool) {
    use windows::Win32::UI::Shell::{ABM_SETSTATE, APPBARDATA, SHAppBarMessage};
    use windows::Win32::UI::WindowsAndMessaging::{FindWindowW, SW_HIDE, SW_SHOW};
    use windows::core::w;
    const ABS_AUTOHIDE: isize = 0x1;
    const ABS_ALWAYSONTOP: isize = 0x2;
    // SAFETY: the window handles come from FindWindowW; APPBARDATA is sized as the call reads it.
    unsafe {
        for class in [w!("Shell_TrayWnd"), w!("Shell_SecondaryTrayWnd")] {
            let Ok(bar) = FindWindowW(class, None) else {
                continue;
            };
            let mut data = APPBARDATA {
                cbSize: std::mem::size_of::<APPBARDATA>() as u32,
                hWnd: bar,
                lParam: LPARAM(if show { ABS_ALWAYSONTOP } else { ABS_AUTOHIDE }),
                ..Default::default()
            };
            SHAppBarMessage(ABM_SETSTATE, &mut data);
            let _ = ShowWindow(bar, if show { SW_SHOW } else { SW_HIDE });
        }
    }
}

/// Tells every top-level window that a setting changed (`WM_SETTINGCHANGE` with `area`), without waiting long on any.
fn settings_changed(area: &str) {
    use windows::Win32::UI::WindowsAndMessaging::{
        HWND_BROADCAST, SMTO_ABORTIFHUNG, SendMessageTimeoutW, WM_SETTINGCHANGE,
    };
    let text: Vec<u16> = area.encode_utf16().chain([0]).collect();
    // SAFETY: the string outlives the call, which returns at its timeout at the latest.
    unsafe {
        let _ = SendMessageTimeoutW(
            HWND_BROADCAST,
            WM_SETTINGCHANGE,
            WPARAM(0),
            LPARAM(text.as_ptr() as isize),
            SMTO_ABORTIFHUNG,
            500,
            None,
        );
    }
}

pub(super) fn read_dword(key: &str, name: &str) -> Option<u32> {
    use windows::Win32::System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RegGetValueW};
    use windows::core::HSTRING;
    let mut value = 0u32;
    let mut size = std::mem::size_of::<u32>() as u32;
    // SAFETY: the value buffer is a u32 of the size given.
    unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            &HSTRING::from(key),
            &HSTRING::from(name),
            RRF_RT_REG_DWORD,
            None,
            Some(std::ptr::from_mut(&mut value).cast()),
            Some(&mut size),
        )
    }
    .ok()
    .ok()?;
    Some(value)
}

pub(super) fn write_dword(key: &str, name: &str, value: u32) -> std::io::Result<()> {
    use windows::Win32::System::Registry::{HKEY_CURRENT_USER, REG_DWORD, RegSetKeyValueW};
    use windows::core::HSTRING;
    // SAFETY: the data is a u32 of the size given.
    unsafe {
        RegSetKeyValueW(
            HKEY_CURRENT_USER,
            &HSTRING::from(key),
            &HSTRING::from(name),
            REG_DWORD.0,
            Some(std::ptr::from_ref(&value).cast()),
            std::mem::size_of::<u32>() as u32,
        )
    }
    .ok()
    .map_err(std::io::Error::other)
}

/// Types UTF-16 `units` into the window in front with the keyboard, after `erase` backspaces, whatever the guest's
/// keyboard layout: a character a key of the foreground window's layout types (alone or with Shift) as that key, any
/// other (and surrogate pairs) as a Unicode character (`KEYEVENTF_UNICODE`). Keys, not Unicode characters, where
/// they exist: Windows 11's Notepad garbles Unicode characters that follow a Vietnamese one (the rest of the text
/// comes out as spaces), and keeps the same text typed with keys.
pub fn type_text(erase: u32, units: &[u16]) -> std::io::Result<()> {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        GetAsyncKeyState, GetKeyState, GetKeyboardLayout, INPUT, INPUT_0, INPUT_KEYBOARD,
        KEYBD_EVENT_FLAGS, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE, MAPVK_VK_TO_VSC,
        MapVirtualKeyExW, SendInput, VIRTUAL_KEY, VK_BACK, VK_CAPITAL, VK_LCONTROL, VK_LMENU,
        VK_LSHIFT, VK_LWIN, VK_RCONTROL, VK_RMENU, VK_RWIN, VkKeyScanExW,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};
    let vk_input = |vk: VIRTUAL_KEY, scan: u16, flags: KEYBD_EVENT_FLAGS| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: scan,
                dwFlags: flags,
                ..Default::default()
            },
        },
    };
    let unicode = |unit: u16, flags: KEYBD_EVENT_FLAGS| {
        vk_input(VIRTUAL_KEY(0), unit, KEYEVENTF_UNICODE | flags)
    };
    // The layout of the window that takes the keys, and Caps Lock (it turns Shift around for letters).
    // SAFETY: no pointers but the thread id's optional out-parameter, none here.
    let layout =
        unsafe { GetKeyboardLayout(GetWindowThreadProcessId(GetForegroundWindow(), None)) };
    // SAFETY: no pointers.
    let caps = unsafe { GetKeyState(i32::from(VK_CAPITAL.0)) } & 1 != 0;
    let key = |vk: VIRTUAL_KEY, up: bool| {
        // SAFETY: plain values.
        let scan =
            unsafe { MapVirtualKeyExW(u32::from(vk.0), MAPVK_VK_TO_VSC, Some(layout)) } as u16;
        vk_input(
            vk,
            scan,
            if up {
                KEYEVENTF_KEYUP
            } else {
                KEYBD_EVENT_FLAGS(0)
            },
        )
    };
    // Control, Alt or Windows held in the guest would turn the text into shortcuts (Control-Backspace erases whole
    // words): they are let go first.
    let held: Vec<INPUT> = [
        VK_LCONTROL,
        VK_RCONTROL,
        VK_LMENU,
        VK_RMENU,
        VK_LWIN,
        VK_RWIN,
    ]
    .into_iter()
    // SAFETY: no pointers.
    .filter(|vk| unsafe { GetAsyncKeyState(i32::from(vk.0)) } < 0)
    .map(|vk| vk_input(vk, 0, KEYEVENTF_KEYUP))
    .collect();
    let mut inputs = held;
    for _ in 0..erase {
        inputs.extend([key(VK_BACK, false), key(VK_BACK, true)]);
    }
    for &unit in units {
        let surrogate = (0xD800..0xE000).contains(&unit);
        // SAFETY: plain values.
        let scanned = if surrogate {
            -1
        } else {
            unsafe { VkKeyScanExW(unit, layout) }
        };
        let (vk, mods) = ((scanned & 0xFF) as u16, ((scanned >> 8) & 0xFF) as u8);
        // A key alone or with Shift; Control or Alt (AltGr) combinations, and characters no key types, go as Unicode.
        if scanned == -1 || vk == 0xFF || mods & !1 != 0 {
            inputs.extend([
                unicode(unit, KEYBD_EVENT_FLAGS(0)),
                unicode(unit, KEYEVENTF_KEYUP),
            ]);
            continue;
        }
        let letter = char::from_u32(u32::from(unit)).is_some_and(char::is_alphabetic);
        let shift = (mods & 1 != 0) != (caps && letter);
        if shift {
            inputs.push(key(VK_LSHIFT, false));
        }
        inputs.extend([key(VIRTUAL_KEY(vk), false), key(VIRTUAL_KEY(vk), true)]);
        if shift {
            inputs.push(key(VK_LSHIFT, true));
        }
    }
    // SAFETY: plain keyboard inputs of the size given.
    let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) } as usize;
    if sent == inputs.len() {
        Ok(())
    } else {
        Err(std::io::Error::other(format!(
            "Windows took {sent} of {} key events",
            inputs.len()
        )))
    }
}

/// `WM_NCHITTEST` for a display pixel, asked of the window itself (custom title bars answer HTCAPTION for their drag
/// regions), without waiting long on a hung app.
pub fn hit_test(id: u64, x: i32, y: i32) -> std::io::Result<isize> {
    use windows::Win32::UI::WindowsAndMessaging::{
        SMTO_ABORTIFHUNG, SendMessageTimeoutW, WM_NCHITTEST,
    };
    let hwnd = live(id)?;
    let point = (((y as u32 & 0xFFFF) << 16) | (x as u32 & 0xFFFF)) as isize;
    let mut answer = 0usize;
    // SAFETY: the message carries no pointers; the answer is written into a local.
    let sent = unsafe {
        SendMessageTimeoutW(
            hwnd,
            WM_NCHITTEST,
            WPARAM(0),
            LPARAM(point),
            SMTO_ABORTIFHUNG,
            200,
            Some(&mut answer),
        )
    };
    if sent.0 == 0 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "the window did not answer",
        ));
    }
    Ok(answer as isize)
}

/// Puts the window's drawn frame at `rect` (display pixels): Windows positions the window rectangle, which includes
/// invisible resize borders, so the borders are added back. Answers the drawn frame Windows gave it.
pub fn move_window(id: u64, rect: [i32; 4]) -> std::io::Result<[i32; 4]> {
    use windows::Win32::UI::WindowsAndMessaging::{
        GetWindowRect, SWP_NOACTIVATE, SWP_NOOWNERZORDER, SWP_NOZORDER, SetWindowPos,
    };
    let hwnd = live(id)?;
    let frame = |hwnd: HWND| -> RECT {
        let mut frame = RECT::default();
        // SAFETY: writes one RECT.
        let _ = unsafe {
            DwmGetWindowAttribute(
                hwnd,
                DWMWA_EXTENDED_FRAME_BOUNDS,
                std::ptr::from_mut(&mut frame).cast(),
                std::mem::size_of::<RECT>() as u32,
            )
        };
        frame
    };
    let mut outer = RECT::default();
    // SAFETY: as above.
    unsafe { GetWindowRect(hwnd, &mut outer) }.map_err(std::io::Error::other)?;
    let drawn = frame(hwnd);
    // The invisible borders: how far the window rectangle reaches past the drawn frame on each side.
    let (left, top) = (drawn.left - outer.left, drawn.top - outer.top);
    let (right, bottom) = (outer.right - drawn.right, outer.bottom - drawn.bottom);
    // SAFETY: the handle was checked; no pointers.
    unsafe {
        SetWindowPos(
            hwnd,
            None,
            rect[0] - left,
            rect[1] - top,
            rect[2] + left + right,
            rect[3] + top + bottom,
            SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOOWNERZORDER,
        )
    }
    .map_err(std::io::Error::other)?;
    let now = frame(hwnd);
    Ok([
        now.left,
        now.top,
        now.right - now.left,
        now.bottom - now.top,
    ])
}
