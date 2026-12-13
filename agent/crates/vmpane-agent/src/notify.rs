//! `notifications.watch` / `notifications.shown` (Windows guests, session helper): the toasts Windows shows, read
//! from the signed-in user's own notification database (`%LOCALAPPDATA%\Microsoft\Windows\Notifications\
//! wpndatabase.db`, which Windows keeps for the notification center), so no app is hooked or watched. The host shows
//! them in the Mac's Notification Center (seamless mode, where the taskbar and its toasts are hidden).

// The rules are used by the Windows build only, and tested everywhere.
#![cfg_attr(not(windows), allow(dead_code))]

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use vmpane_agent_proto::limits::{MAX_NOTIFICATIONS_PER_MINUTE, NOTIFICATION_MAX_TEXT};
use vmpane_agent_proto::methods::GuestNotification;

/// Whether this build forwards toasts ([`vmpane_agent_proto::methods::cap::NOTIFICATIONS`]).
pub const SUPPORTED: bool = cfg!(windows);

/// A toast's XML payload as a notification: its first text is the title, the others the body. None for a toast with
/// no text (an image only).
pub fn from_toast(app: &str, payload: &str) -> Option<GuestNotification> {
    let texts = texts(payload);
    let (title, rest) = texts.split_first()?;
    Some(GuestNotification {
        app: cut(app, NOTIFICATION_MAX_TEXT),
        title: cut(title, NOTIFICATION_MAX_TEXT),
        body: cut(&rest.join("\n"), NOTIFICATION_MAX_TEXT),
    })
    .filter(|n| !n.title.is_empty() || !n.body.is_empty())
}

/// The contents of every `<text>` element, in order, unescaped and trimmed; empty ones left out.
fn texts(xml: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut rest = xml;
    while let Some(start) = rest.find("<text") {
        rest = &rest[start + 5..];
        // `<text>` or `<text attr="…">`, not `<textbox>`; `<text/>` is empty.
        let Some(close) = rest.find('>') else { break };
        let head = &rest[..close];
        if !(head.is_empty() || head.starts_with(char::is_whitespace) || head == "/")
            || head.ends_with('/')
        {
            rest = &rest[close + 1..];
            continue;
        }
        rest = &rest[close + 1..];
        let Some(end) = rest.find("</text>") else {
            break;
        };
        let text = unescape(&rest[..end]);
        if !text.trim().is_empty() {
            found.push(text.trim().to_owned());
        }
        rest = &rest[end + 7..];
    }
    found
}

/// XML's five named entities and numeric character references.
fn unescape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp..];
        let Some(semi) = rest.find(';').filter(|&i| i <= 10) else {
            out.push('&');
            rest = &rest[1..];
            continue;
        };
        let entity = &rest[1..semi];
        let decoded = match entity {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            _ => entity
                .strip_prefix("#x")
                .or_else(|| entity.strip_prefix("#X"))
                .and_then(|hex| u32::from_str_radix(hex, 16).ok())
                .or_else(|| entity.strip_prefix('#').and_then(|dec| dec.parse().ok()))
                .and_then(char::from_u32),
        };
        match decoded {
            Some(c) => {
                out.push(c);
                rest = &rest[semi + 1..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

/// At most `max` characters, control characters but line breaks dropped.
fn cut(text: &str, max: usize) -> String {
    text.chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(max)
        .collect()
}

/// At most [`MAX_NOTIFICATIONS_PER_MINUTE`] in any minute: an app that floods the notification center is not
/// forwarded past it.
#[derive(Debug, Default)]
pub struct RateLimit {
    sent: VecDeque<Instant>,
}

impl RateLimit {
    /// Whether one more may go now (and counts it if so).
    pub fn allow(&mut self, now: Instant) -> bool {
        while self
            .sent
            .front()
            .is_some_and(|&at| now.duration_since(at) >= Duration::from_secs(60))
        {
            self.sent.pop_front();
        }
        if self.sent.len() >= MAX_NOTIFICATIONS_PER_MINUTE as usize {
            return false;
        }
        self.sent.push_back(now);
        true
    }
}

#[cfg(windows)]
pub use serve::watch;

/// Session helper: `notifications.watch`.
#[cfg(not(windows))]
pub async fn watch(
    conn: &std::sync::Arc<crate::connection::Conn>,
) -> Result<crate::connection::Reply, vmpane_agent_proto::jsonrpc::ErrorObject> {
    let _ = conn;
    Err(vmpane_agent_proto::jsonrpc::ErrorObject::new(
        vmpane_agent_proto::error::ErrorCode::CapUnsupported,
        "notifications.watch is not served on this system",
    ))
}

#[cfg(windows)]
mod serve {
    use std::sync::{Arc, Mutex, PoisonError, Weak};
    use std::time::{Duration, Instant};

    use vmpane_agent_proto::jsonrpc::ErrorObject;
    use vmpane_agent_proto::methods::{Empty, method};

    use super::{RateLimit, from_toast};
    use crate::connection::{Conn, Reply};

    /// The connection toasts go to, and the task sending them.
    static WATCH: Mutex<Option<(Weak<Conn>, tokio::task::AbortHandle)>> = Mutex::new(None);

    /// Sends this connection the toasts shown from now on (and no other connection any more).
    pub async fn watch(conn: &Arc<Conn>) -> Result<Reply, ErrorObject> {
        let mut watch = WATCH.lock().unwrap_or_else(PoisonError::into_inner);
        let current = watch
            .as_ref()
            .is_some_and(|(c, task)| c.ptr_eq(&Arc::downgrade(conn)) && !task.is_finished());
        if !current {
            if let Some((_, task)) = watch.take() {
                task.abort();
            }
            let task = tokio::spawn(toasts(Arc::downgrade(conn)));
            *watch = Some((Arc::downgrade(conn), task.abort_handle()));
        }
        Reply::ok(&Empty {})
    }

    /// Reads the database every 2 s for toasts newer than the last one seen (none from before the watch).
    async fn toasts(conn: Weak<Conn>) {
        let mut last = tokio::task::spawn_blocking(crate::os::notify::newest)
            .await
            .ok()
            .flatten();
        let mut limit = RateLimit::default();
        loop {
            tokio::time::sleep(Duration::from_secs(2)).await;
            let Some(conn) = conn.upgrade() else { return };
            // No baseline yet (the database was busy or missing at the watch): take one now, forward nothing older.
            if last.is_none() {
                last = tokio::task::spawn_blocking(crate::os::notify::newest)
                    .await
                    .ok()
                    .flatten();
                continue;
            }
            let since = last;
            let Ok(Some((newest, rows))) =
                tokio::task::spawn_blocking(move || crate::os::notify::since(since)).await
            else {
                continue;
            };
            last = Some(newest);
            for (app, payload) in rows {
                let Some(shown) = from_toast(&app, &payload) else {
                    continue;
                };
                if !limit.allow(Instant::now()) {
                    continue;
                }
                if conn
                    .out
                    .notify(method::NOTIFICATIONS_SHOWN, &shown)
                    .await
                    .is_err()
                {
                    return;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_toast_is_its_title_and_body() {
        let shown = from_toast(
            "App!Id",
            r#"<toast launch="x"><visual><binding template="ToastGeneric"><text hint-maxLines="1">Mail &amp; more</text><text>From Ana</text><text>See you &#x2014; at 5</text></binding></visual></toast>"#,
        )
        .expect("a notification");
        assert_eq!(shown.app, "App!Id");
        assert_eq!(shown.title, "Mail & more");
        assert_eq!(shown.body, "From Ana\nSee you \u{2014} at 5");
    }

    #[test]
    fn empty_texts_and_lookalike_elements_are_skipped() {
        let shown = from_toast(
            "a",
            "<toast><visual><binding><textbox>no</textbox><text/><text>  </text><text>Only</text></binding></visual></toast>",
        )
        .expect("a notification");
        assert_eq!(shown.title, "Only");
        assert_eq!(shown.body, "");
        assert!(
            from_toast(
                "a",
                "<toast><visual><binding><image src='x'/></binding></visual></toast>"
            )
            .is_none()
        );
        assert_eq!(unescape("a &bogus; &#65; &lt;b&gt; &"), "a &bogus; A <b> &");
    }

    #[test]
    fn texts_are_cut_and_cleaned() {
        let long = "x".repeat(NOTIFICATION_MAX_TEXT + 10);
        let shown = from_toast(
            "a",
            &format!("<toast><text>{long}</text><text>a\u{7}b</text></toast>"),
        )
        .expect("a notification");
        assert_eq!(shown.title.chars().count(), NOTIFICATION_MAX_TEXT);
        assert_eq!(shown.body, "ab");
    }

    #[test]
    fn at_most_so_many_a_minute() {
        let mut limit = RateLimit::default();
        let start = Instant::now();
        for _ in 0..MAX_NOTIFICATIONS_PER_MINUTE {
            assert!(limit.allow(start));
        }
        assert!(!limit.allow(start + Duration::from_secs(30)));
        assert!(limit.allow(start + Duration::from_secs(61)));
    }
}
