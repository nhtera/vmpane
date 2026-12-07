//! `apps.list`, `apps.icon`, `apps.launch` (Windows guests, session helper): the apps the signed-in user can start,
//! as the Start menu's All apps has them (the shell's AppsFolder: desktop programs and Store apps alike), their
//! icons, and starting one. The host makes a Mac app of each (seamless mode's Dock, Launchpad and Finder presence).

// The rules are used by the Windows build only, and tested everywhere.
#![cfg_attr(not(windows), allow(dead_code))]

use vmpane_agent_proto::error::ErrorCode;
use vmpane_agent_proto::jsonrpc::ErrorObject;
use vmpane_agent_proto::limits::{MAX_APPS, MAX_LAUNCH_FILES, MAX_STRING, WINDOW_MAX_TITLE};
use vmpane_agent_proto::methods::{AppIconParams, AppLaunchParams, GuestApp};

use crate::connection::Reply;

/// Whether this build lists and starts apps ([`vmpane_agent_proto::methods::cap::APPS`]).
pub const SUPPORTED: bool = cfg!(windows);

/// The apps worth a Mac app: named, not the Start menu's uninstallers, help files and web links, and each id once,
/// sorted by name, at most [`MAX_APPS`].
pub fn catalog(found: Vec<(String, String)>) -> Vec<GuestApp> {
    let mut apps: Vec<GuestApp> = Vec::new();
    for (id, name) in found {
        let name: String = name
            .chars()
            .filter(|c| !c.is_control())
            .take(WINDOW_MAX_TITLE)
            .collect();
        let name = name.trim().to_owned();
        let lower_id = id.to_lowercase();
        let lower_name = name.to_lowercase();
        let clutter = lower_name.starts_with("uninstall")
            || lower_name.contains("uninstall ")
            || [".url", ".chm", ".txt", ".pdf", ".html", ".htm"]
                .iter()
                .any(|ext| lower_id.ends_with(ext))
            || lower_id.starts_with("http:")
            || lower_id.starts_with("https:");
        if id.is_empty() || name.is_empty() || clutter || apps.iter().any(|app| app.id == id) {
            continue;
        }
        apps.push(GuestApp { id, name });
    }
    apps.sort_by_key(|app| app.name.to_lowercase());
    apps.truncate(MAX_APPS);
    apps
}

/// Whether `id` can name an app (it goes to the shell as `shell:AppsFolder\<id>`): not empty, no line breaks or
/// quotes, no path traversal, of a sane length.
pub fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 1024
        && !id.chars().any(|c| c.is_control() || c == '"')
        && !id.contains("..")
}

/// How an app id is started with files: a Store app by its AppUserModelID (`Package_Hash!App`), a desktop program
/// by its .exe (a known folder's GUID and the rest of the path, or a full path), or neither (files open with their
/// default app).
#[derive(Debug, PartialEq, Eq)]
pub enum Opener<'a> {
    Packaged(&'a str),
    KnownFolderExe { folder: &'a str, rest: &'a str },
    Exe(&'a str),
    Default,
}

pub fn opener(id: &str) -> Opener<'_> {
    let exe = id.to_lowercase().ends_with(".exe");
    if id.contains('!') && !id.contains('\\') {
        return Opener::Packaged(id);
    }
    if exe
        && id.starts_with('{')
        && let Some(close) = id.find("}\\")
    {
        return Opener::KnownFolderExe {
            folder: &id[..=close],
            rest: &id[close + 2..],
        };
    }
    let bytes = id.as_bytes();
    if exe && bytes.len() > 3 && bytes[0].is_ascii_alphabetic() && &bytes[1..3] == b":\\" {
        return Opener::Exe(id);
    }
    Opener::Default
}

/// Standard base64 (with padding).
pub fn base64(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(TABLE[(n >> (18 - 6 * i) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

#[cfg(any(windows, test))]
/// Premultiplied BGRA rows (as Windows draws icons, top row first) as a PNG of straight RGBA.
pub fn png(width: u32, height: u32, bgra: &[u8]) -> Option<Vec<u8>> {
    if bgra.len() != (width * height * 4) as usize {
        return None;
    }
    let mut rgba = Vec::with_capacity(bgra.len());
    for px in bgra.chunks(4) {
        let a = px[3];
        let unmultiply = |c: u8| {
            if a == 0 {
                0
            } else {
                ((u32::from(c) * 255 + u32::from(a) / 2) / u32::from(a)).min(255) as u8
            }
        };
        rgba.extend_from_slice(&[unmultiply(px[2]), unmultiply(px[1]), unmultiply(px[0]), a]);
    }
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().ok()?;
        writer.write_image_data(&rgba).ok()?;
    }
    Some(out)
}

fn unsupported(what: &str) -> ErrorObject {
    ErrorObject::new(
        ErrorCode::CapUnsupported,
        format!("{what} is not served on this system"),
    )
}

fn blocking_failed(_: tokio::task::JoinError) -> ErrorObject {
    ErrorObject::new(ErrorCode::InternalError, "the shell call failed")
}

/// Session helper: `apps.list`.
pub async fn list() -> Result<Reply, ErrorObject> {
    if !SUPPORTED {
        return Err(unsupported("apps.list"));
    }
    let found = tokio::task::spawn_blocking(read_apps)
        .await
        .map_err(blocking_failed)?
        .map_err(|err| {
            ErrorObject::new(
                ErrorCode::InternalError,
                format!("cannot list the apps: {err}"),
            )
        })?;
    Reply::ok(&vmpane_agent_proto::methods::AppsList {
        apps: catalog(found),
    })
}

/// Session helper: `apps.icon`.
pub async fn icon(params: AppIconParams) -> Result<Reply, ErrorObject> {
    if !SUPPORTED {
        return Err(unsupported("apps.icon"));
    }
    if !valid_id(&params.id) || !(16..=256).contains(&params.size) {
        return Err(ErrorObject::new(
            ErrorCode::InvalidParams,
            "no such app or icon size",
        ));
    }
    let size = params.size;
    let png = tokio::task::spawn_blocking(move || read_icon(&params.id, size))
        .await
        .map_err(blocking_failed)?
        .map_err(|err| crate::dispatch::io_error("cannot read the icon", &err))?;
    let png = base64(&png);
    if png.len() > MAX_STRING {
        return Err(ErrorObject::new(
            ErrorCode::TooLarge,
            "the icon is too large: ask for a smaller one",
        ));
    }
    Reply::ok(&vmpane_agent_proto::methods::AppIcon { png })
}

/// Session helper: `apps.launch`.
pub async fn launch(params: AppLaunchParams) -> Result<Reply, ErrorObject> {
    if !SUPPORTED {
        return Err(unsupported("apps.launch"));
    }
    if !valid_id(&params.id)
        || params.files.len() > MAX_LAUNCH_FILES
        || params
            .files
            .iter()
            .any(|file| file.is_empty() || file.chars().any(|c| c.is_control() || c == '"'))
    {
        return Err(ErrorObject::new(
            ErrorCode::InvalidParams,
            "no such app or file",
        ));
    }
    tokio::task::spawn_blocking(move || start(&params.id, &params.files))
        .await
        .map_err(blocking_failed)?
        .map_err(|err| crate::dispatch::io_error("cannot start the app", &err))?;
    Reply::ok(&vmpane_agent_proto::methods::Empty {})
}

#[cfg(windows)]
fn read_apps() -> std::io::Result<Vec<(String, String)>> {
    crate::os::apps::read_apps()
}

#[cfg(windows)]
fn read_icon(id: &str, size: u32) -> std::io::Result<Vec<u8>> {
    let (width, height, bgra) = crate::os::apps::read_icon(id, size)?;
    png(width, height, &bgra).ok_or_else(|| std::io::Error::other("the icon could not be encoded"))
}

#[cfg(windows)]
fn start(id: &str, files: &[String]) -> std::io::Result<()> {
    crate::os::apps::start(id, files)
}

#[cfg(not(windows))]
fn read_apps() -> std::io::Result<Vec<(String, String)>> {
    Err(std::io::Error::other("no apps folder here"))
}

#[cfg(not(windows))]
fn read_icon(_id: &str, _size: u32) -> std::io::Result<Vec<u8>> {
    Err(std::io::Error::other("no apps folder here"))
}

#[cfg(not(windows))]
fn start(_id: &str, _files: &[String]) -> std::io::Result<()> {
    Err(std::io::Error::other("no apps folder here"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
        pairs
            .iter()
            .map(|(id, name)| ((*id).to_owned(), (*name).to_owned()))
            .collect()
    }

    #[test]
    fn the_catalog_keeps_apps_by_name_once_without_clutter() {
        let apps = catalog(found(&[
            ("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", "Notepad"),
            (
                "{6D809377-6AF0-444B-8957-A3773F02200E}\\7-Zip\\7zFM.exe",
                "7-Zip File Manager",
            ),
            (
                "{6D809377-6AF0-444B-8957-A3773F02200E}\\7-Zip\\Uninstall.exe",
                "Uninstall 7-Zip",
            ),
            ("C:\\Program Files\\App\\Readme.txt", "Readme"),
            ("https://example.com/", "Website"),
            (
                "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App",
                "Notepad again",
            ),
            ("Microsoft.Windows.Explorer", "File\u{7} Explorer"),
            ("", "No id"),
            ("x", "  "),
        ]));
        let names: Vec<&str> = apps.iter().map(|app| app.name.as_str()).collect();
        assert_eq!(names, ["7-Zip File Manager", "File Explorer", "Notepad"]);
    }

    #[test]
    fn ids_are_checked_before_the_shell_sees_them() {
        assert!(valid_id("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"));
        assert!(valid_id(
            "{6D809377-6AF0-444B-8957-A3773F02200E}\\7-Zip\\7zFM.exe"
        ));
        for bad in [
            "",
            "a\"b",
            "a\nb",
            "..\\..\\Windows\\System32\\cmd.exe",
            &"x".repeat(2000),
        ] {
            assert!(!valid_id(bad), "{bad}");
        }
    }

    #[test]
    fn apps_open_files_their_own_way() {
        assert_eq!(
            opener("Microsoft.Paint_8wekyb3d8bbwe!App"),
            Opener::Packaged("Microsoft.Paint_8wekyb3d8bbwe!App")
        );
        assert_eq!(
            opener("{6D809377-6AF0-444B-8957-A3773F02200E}\\7-Zip\\7zFM.exe"),
            Opener::KnownFolderExe {
                folder: "{6D809377-6AF0-444B-8957-A3773F02200E}",
                rest: "7-Zip\\7zFM.exe"
            }
        );
        assert_eq!(
            opener("C:\\Tools\\app.EXE"),
            Opener::Exe("C:\\Tools\\app.EXE")
        );
        assert_eq!(opener("Microsoft.Windows.Explorer"), Opener::Default);
        assert_eq!(
            opener("{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\mmc.exe gpedit.msc"),
            Opener::Default
        );
    }

    #[test]
    fn base64_matches_the_standard() {
        assert_eq!(base64(b""), "");
        assert_eq!(base64(b"f"), "Zg==");
        assert_eq!(base64(b"fo"), "Zm8=");
        assert_eq!(base64(b"foo"), "Zm9v");
        assert_eq!(base64(b"foobar"), "Zm9vYmFy");
    }

    #[test]
    fn icons_become_straight_alpha_pngs() {
        // One opaque red pixel, one half-transparent premultiplied white, one clear.
        let bgra = [0, 0, 255, 255, 128, 128, 128, 128, 0, 0, 0, 0];
        let png_bytes = png(3, 1, &bgra).expect("a png");
        let decoder = png::Decoder::new(std::io::Cursor::new(png_bytes));
        let mut reader = decoder.read_info().expect("readable");
        let mut buf = vec![0; reader.output_buffer_size().expect("size")];
        reader.next_frame(&mut buf).expect("a frame");
        assert_eq!(&buf[..12], [255, 0, 0, 255, 255, 255, 255, 128, 0, 0, 0, 0]);
        assert_eq!(png(2, 2, &bgra), None);
    }
}
