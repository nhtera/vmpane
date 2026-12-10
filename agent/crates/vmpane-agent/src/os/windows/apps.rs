//! The Start menu's apps through the shell (Windows guests, session helper): the AppsFolder's items, each one's icon
//! from the shell's image factory, and starting one as the Start menu does.

use windows::Win32::Foundation::SIZE;
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, DIB_RGB_COLORS, DeleteDC,
    DeleteObject, GetDIBits, HGDIOBJ,
};
use windows::Win32::System::Com::{
    COINIT_APARTMENTTHREADED, CoInitializeEx, CoTaskMemFree, CoUninitialize,
};
use windows::Win32::UI::Shell::{
    BHID_EnumItems, FOLDERID_AppsFolder, IEnumShellItems, IShellItem, IShellItemImageFactory,
    KF_FLAG_DEFAULT, SHCreateItemFromParsingName, SHGetKnownFolderItem, SIGDN_NORMALDISPLAY,
    SIGDN_PARENTRELATIVEPARSING, SIIGBF_BIGGERSIZEOK, SIIGBF_ICONONLY,
};
use windows::core::{HSTRING, Interface, PWSTR};

/// Runs `body` with COM initialized (single-threaded apartment: the shell's image factory wants one) on this thread.
fn with_com<T>(body: impl FnOnce() -> windows::core::Result<T>) -> std::io::Result<T> {
    // SAFETY: initialized and uninitialized on this thread around the body; everything it makes is dropped inside.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED)
            .ok()
            .map_err(std::io::Error::other)?;
        let result = body();
        CoUninitialize();
        result.map_err(std::io::Error::other)
    }
}

fn name(
    item: &IShellItem,
    kind: windows::Win32::UI::Shell::SIGDN,
) -> windows::core::Result<String> {
    // SAFETY: the string is the shell's, freed once after it was copied.
    unsafe {
        let text: PWSTR = item.GetDisplayName(kind)?;
        let owned = text.to_string().unwrap_or_default();
        CoTaskMemFree(Some(text.0.cast()));
        Ok(owned)
    }
}

/// Every item of the AppsFolder as (parsing name, display name).
pub fn read_apps() -> std::io::Result<Vec<(String, String)>> {
    with_com(|| {
        // SAFETY: COM calls on interfaces owned here.
        unsafe {
            let folder: IShellItem =
                SHGetKnownFolderItem(&FOLDERID_AppsFolder, KF_FLAG_DEFAULT, None)?;
            let items: IEnumShellItems = folder.BindToHandler(None, &BHID_EnumItems)?;
            let mut found = Vec::new();
            loop {
                let mut batch: [Option<IShellItem>; 1] = [None];
                let mut fetched = 0u32;
                if items.Next(&mut batch, Some(&mut fetched)).is_err() || fetched == 0 {
                    break;
                }
                let Some(item) = batch[0].take() else { break };
                if let (Ok(id), Ok(display)) = (
                    name(&item, SIGDN_PARENTRELATIVEPARSING),
                    name(&item, SIGDN_NORMALDISPLAY),
                ) {
                    found.push((id, display));
                }
                if found.len() > 4 * vmpane_agent_proto::limits::MAX_APPS {
                    break;
                }
            }
            Ok(found)
        }
    })
}

fn app_item(id: &str) -> windows::core::Result<IShellItem> {
    // SAFETY: parses a name into a shell item.
    unsafe { SHCreateItemFromParsingName(&HSTRING::from(format!(r"shell:AppsFolder\{id}")), None) }
}

/// The app's icon: `size`×`size` pixels (or the closest the shell has), premultiplied BGRA, top row first.
pub fn read_icon(id: &str, size: u32) -> std::io::Result<(u32, u32, Vec<u8>)> {
    with_com(|| {
        // SAFETY: COM and GDI calls on objects owned here; the bitmap and the DC are deleted once.
        unsafe {
            let factory: IShellItemImageFactory = app_item(id)?.cast()?;
            let side = size as i32;
            let bitmap = factory.GetImage(
                SIZE { cx: side, cy: side },
                SIIGBF_ICONONLY | SIIGBF_BIGGERSIZEOK,
            )?;
            let dc = CreateCompatibleDC(None);
            let mut info = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: side,
                    biHeight: -side, // top row first
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut pixels = vec![0u8; (size * size * 4) as usize];
            let rows = GetDIBits(
                dc,
                bitmap,
                0,
                size,
                Some(pixels.as_mut_ptr().cast()),
                &mut info,
                DIB_RGB_COLORS,
            );
            let _ = DeleteDC(dc);
            let _ = DeleteObject(HGDIOBJ(bitmap.0));
            if rows != side {
                return Err(windows::core::Error::from_thread());
            }
            Ok((size, size, pixels))
        }
    })
}

/// Starts the app as the Start menu does (`explorer shell:AppsFolder\<id>`); with `files`, has that app open them:
/// a Store app through the activation manager, a desktop program with them as its arguments, anything else opens
/// each with its default app.
pub fn start(id: &str, files: &[String]) -> std::io::Result<()> {
    use crate::apps::Opener;
    if files.is_empty() {
        return spawn("explorer.exe", &[format!(r"shell:AppsFolder\{id}")]);
    }
    // Windows' own Open With first: the handler of each file's type that is this app (any kind of app).
    if open_with(id, files).unwrap_or(false) {
        return Ok(());
    }
    match crate::apps::opener(id) {
        Opener::Packaged(aumid) => activate_for_files(aumid, files),
        Opener::KnownFolderExe { folder, rest } => {
            let base = known_folder(folder)?;
            spawn(&format!(r"{base}\{rest}"), files)
        }
        Opener::Exe(exe) => spawn(exe, files),
        Opener::Default => {
            for file in files {
                spawn("explorer.exe", std::slice::from_ref(file))?;
            }
            Ok(())
        }
    }
}

/// Opens each file with the Open With handler of its type that is the app (matched by the name the Start menu
/// shows); false when some file's type has no such handler (nothing was opened then).
fn open_with(id: &str, files: &[String]) -> std::io::Result<bool> {
    use windows::Win32::System::Com::IDataObject;
    use windows::Win32::UI::Shell::{
        ASSOC_FILTER_NONE, BHID_DataObject, IAssocHandler, SHAssocEnumHandlers,
    };
    with_com(|| {
        // SAFETY: COM calls on interfaces owned here; the shell's strings are freed by `name`/`text`.
        unsafe {
            let app_name = name(&app_item(id)?, SIGDN_NORMALDISPLAY)?.to_lowercase();
            let mut plan = Vec::new();
            for file in files {
                let ext = match file.rsplit_once('.') {
                    Some((_, ext)) if !ext.contains('\\') => format!(".{ext}"),
                    _ => return Ok(false),
                };
                let handlers = SHAssocEnumHandlers(&HSTRING::from(ext), ASSOC_FILTER_NONE)?;
                let mut found: Option<IAssocHandler> = None;
                loop {
                    let mut batch: [Option<IAssocHandler>; 1] = [None];
                    let mut fetched = 0u32;
                    if handlers.Next(&mut batch, Some(&mut fetched)).is_err() || fetched == 0 {
                        break;
                    }
                    let Some(handler) = batch[0].take() else {
                        break;
                    };
                    let ui = handler.GetUIName()?;
                    let ui_name = ui.to_string().unwrap_or_default().to_lowercase();
                    CoTaskMemFree(Some(ui.0.cast()));
                    if ui_name == app_name {
                        found = Some(handler);
                        break;
                    }
                }
                let Some(handler) = found else {
                    return Ok(false);
                };
                plan.push((handler, file));
            }
            for (handler, file) in plan {
                let item: IShellItem =
                    SHCreateItemFromParsingName(&HSTRING::from(file.as_str()), None)?;
                let data: IDataObject = item.BindToHandler(None, &BHID_DataObject)?;
                handler.Invoke(&data)?;
            }
            Ok(true)
        }
    })
}

/// Runs `program` with `args`, each quoted (they are paths or a shell: name, never with a quote of their own).
fn spawn(program: &str, args: &[String]) -> std::io::Result<()> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let mut command = std::process::Command::new(program);
    for arg in args {
        command.raw_arg(format!(r#""{arg}""#));
    }
    command.creation_flags(CREATE_NO_WINDOW).spawn()?;
    Ok(())
}

/// A known folder's path from its GUID in braces.
fn known_folder(guid: &str) -> std::io::Result<String> {
    use windows::Win32::UI::Shell::{KF_FLAG_DEFAULT, SHGetKnownFolderPath};
    let id = windows::core::GUID::try_from(guid.trim_matches(|c| c == '{' || c == '}'))
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::NotFound, "no such folder"))?;
    // SAFETY: the returned string is freed once after it was copied.
    unsafe {
        let path =
            SHGetKnownFolderPath(&id, KF_FLAG_DEFAULT, None).map_err(std::io::Error::other)?;
        let owned = path.to_string().map_err(std::io::Error::other);
        CoTaskMemFree(Some(path.0.cast()));
        owned
    }
}

/// A Store app opens the files (`IApplicationActivationManager::ActivateForFile`, one call per file).
fn activate_for_files(aumid: &str, files: &[String]) -> std::io::Result<()> {
    use windows::Win32::System::Com::{CLSCTX_LOCAL_SERVER, CoCreateInstance};
    use windows::Win32::UI::Shell::{
        ACTIVATEOPTIONS, ApplicationActivationManager, IApplicationActivationManager,
        IShellItemArray, SHCreateShellItemArrayFromShellItem,
    };
    with_com(|| {
        // SAFETY: COM calls on interfaces owned here.
        unsafe {
            let manager: IApplicationActivationManager =
                CoCreateInstance(&ApplicationActivationManager, None, CLSCTX_LOCAL_SERVER)?;
            for file in files {
                let item: IShellItem =
                    SHCreateItemFromParsingName(&HSTRING::from(file.as_str()), None)?;
                let array: IShellItemArray = SHCreateShellItemArrayFromShellItem(&item)?;
                manager.ActivateForFile(&HSTRING::from(aumid), &array, &HSTRING::from("open"))?;
            }
            let _ = ACTIVATEOPTIONS(0);
            Ok(())
        }
    })
}
