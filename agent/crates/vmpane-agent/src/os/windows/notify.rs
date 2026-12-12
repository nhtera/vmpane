//! The signed-in user's notification database (`wpndatabase.db`), read with Windows' own SQLite
//! (`winsqlite3.dll`, in every Windows 10 and 11), read-only.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::path::PathBuf;

const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_OPEN_READONLY: c_int = 0x1;

#[link(name = "winsqlite3")]
unsafe extern "system" {
    fn sqlite3_open_v2(
        file: *const c_char,
        db: *mut *mut c_void,
        flags: c_int,
        vfs: *const c_char,
    ) -> c_int;
    fn sqlite3_busy_timeout(db: *mut c_void, ms: c_int) -> c_int;
    fn sqlite3_prepare_v2(
        db: *mut c_void,
        sql: *const c_char,
        bytes: c_int,
        stmt: *mut *mut c_void,
        tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_bind_int64(stmt: *mut c_void, index: c_int, value: i64) -> c_int;
    fn sqlite3_step(stmt: *mut c_void) -> c_int;
    fn sqlite3_column_int64(stmt: *mut c_void, column: c_int) -> i64;
    fn sqlite3_column_blob(stmt: *mut c_void, column: c_int) -> *const c_void;
    fn sqlite3_column_bytes(stmt: *mut c_void, column: c_int) -> c_int;
    fn sqlite3_column_text(stmt: *mut c_void, column: c_int) -> *const c_char;
    fn sqlite3_finalize(stmt: *mut c_void) -> c_int;
    fn sqlite3_close(db: *mut c_void) -> c_int;
}

fn database() -> Option<PathBuf> {
    let local = std::env::var_os("LOCALAPPDATA")?;
    Some(PathBuf::from(local).join(r"Microsoft\Windows\Notifications\wpndatabase.db"))
}

/// An open database, closed when dropped.
struct Db(*mut c_void);

impl Db {
    fn open() -> Option<Db> {
        let path = CString::new(database()?.to_string_lossy().as_bytes()).ok()?;
        let mut db = std::ptr::null_mut();
        // SAFETY: the path is a NUL-terminated string that outlives the call; `db` receives the handle.
        let opened = unsafe {
            sqlite3_open_v2(
                path.as_ptr(),
                &mut db,
                SQLITE_OPEN_READONLY,
                std::ptr::null(),
            )
        };
        let db = Db(db);
        if opened != SQLITE_OK {
            return None;
        }
        // SAFETY: an open handle. Windows writes it now and then: wait for it rather than fail.
        unsafe { sqlite3_busy_timeout(db.0, 500) };
        Some(db)
    }

    /// Runs `sql` with `?1` bound to `arg`, calling `row` for each row.
    fn each(&self, sql: &CStr, arg: i64, mut row: impl FnMut(*mut c_void)) -> Option<()> {
        let mut stmt = std::ptr::null_mut();
        // SAFETY: an open handle and a NUL-terminated statement; `stmt` is finalized below on every path.
        unsafe {
            if sqlite3_prepare_v2(self.0, sql.as_ptr(), -1, &mut stmt, std::ptr::null_mut())
                != SQLITE_OK
            {
                sqlite3_finalize(stmt);
                return None;
            }
            sqlite3_bind_int64(stmt, 1, arg);
            while sqlite3_step(stmt) == SQLITE_ROW {
                row(stmt);
            }
            sqlite3_finalize(stmt);
        }
        Some(())
    }
}

impl Drop for Db {
    fn drop(&mut self) {
        // SAFETY: the handle from `sqlite3_open_v2` (closing a null one is a no-op).
        unsafe { sqlite3_close(self.0) };
    }
}

/// The newest notification's row number (the watch starts after it), or None without the database.
pub fn newest() -> Option<i64> {
    let db = Db::open()?;
    let mut newest = 0;
    db.each(
        c"SELECT IFNULL(MAX([Order]), 0) FROM Notification WHERE ?1 = ?1",
        0,
        |stmt| {
            // SAFETY: a row of a one-column result.
            newest = unsafe { sqlite3_column_int64(stmt, 0) };
        },
    )?;
    Some(newest)
}

/// The toasts after row `since` (all of them without one), at most 20, oldest first: the newest row number and,
/// for each, the app's AppUserModelID and the toast's XML.
pub fn since(since: Option<i64>) -> Option<(i64, Vec<(String, String)>)> {
    let db = Db::open()?;
    let mut newest = since.unwrap_or(0);
    let mut rows = Vec::new();
    db.each(
        c"SELECT n.[Order], h.PrimaryId, n.Payload FROM Notification n JOIN NotificationHandler h ON h.RecordId = n.HandlerId WHERE n.Type = 'toast' AND n.[Order] > ?1 ORDER BY n.[Order] LIMIT 20",
        since.unwrap_or(0),
        |stmt| {
            // SAFETY: a row of the three-column result; the text and blob pointers are valid until the next step,
            // and are copied here.
            unsafe {
                newest = newest.max(sqlite3_column_int64(stmt, 0));
                let app = sqlite3_column_text(stmt, 1);
                let app = if app.is_null() { String::new() } else { CStr::from_ptr(app).to_string_lossy().into_owned() };
                let blob = sqlite3_column_blob(stmt, 2);
                let len = usize::try_from(sqlite3_column_bytes(stmt, 2)).unwrap_or(0).min(64 * 1024);
                let payload = if blob.is_null() || len == 0 {
                    String::new()
                } else {
                    String::from_utf8_lossy(std::slice::from_raw_parts(blob.cast::<u8>(), len)).into_owned()
                };
                rows.push((app, payload));
            }
        },
    )?;
    Some((newest, rows))
}
