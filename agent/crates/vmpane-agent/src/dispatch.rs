//! Routes host requests to their handlers, after the cap check.

use std::collections::HashMap;
use std::sync::Arc;

use tokio::sync::mpsc;
use vmpane_agent_proto::error::ErrorCode;
use vmpane_agent_proto::jsonrpc::{ErrorObject, Request};
use vmpane_agent_proto::methods::{
    AppIconParams, AppLaunchParams, ClipboardContents, DisplaySetParams, Empty, FilePushParams,
    InputTextParams, PathParams, ScreenElementsParams, SessionStateResult, ShellSeamlessParams,
    TrayClickParams, WindowHitTestParams, WindowIdParams, WindowMoveParams, cap, method,
};

use crate::agent::Role;
use crate::connection::{Conn, Incoming, Reply};
use crate::session_link::relay_params;
use crate::{exec, files, netinfo, ports, power, timesync};

/// The cap a method needs, if any.
fn required_cap(name: &str) -> Option<&'static str> {
    Some(match name {
        method::EXEC_START | method::EXEC_SIGNAL => cap::EXEC,
        method::FILE_PUSH | method::FILE_PULL | method::FILE_STAT | method::FILE_MKDIR_TEMP => {
            cap::FILE
        }
        method::SESSION_REVEAL => cap::REVEAL,
        method::DISPLAY_SET => cap::DISPLAY,
        method::TIME_SET => cap::TIME,
        method::POWER_SHUTDOWN => cap::POWER,
        method::NET_ADDRS => cap::NET,
        method::PORTS_LISTENING => cap::PORTS,
        method::FS_FREEZE | method::FS_THAW => cap::FREEZE,
        method::SCREEN_ELEMENTS => cap::SCREEN,
        method::SESSION_STATE => cap::SESSION_STATE,
        method::SYSTEM_STATUS => cap::SYSTEM_STATUS,
        method::DRAG_PROBE => cap::DRAG,
        method::INPUT_IDLE => cap::INPUT_IDLE,
        method::WINDOWS_LIST
        | method::WINDOW_ACTIVATE
        | method::WINDOW_CLOSE
        | method::WINDOW_MINIMIZE
        | method::WINDOW_LOWER
        | method::SHELL_SEAMLESS
        | method::WINDOW_HIT_TEST
        | method::WINDOW_MOVE => cap::WINDOWS,
        method::INPUT_TEXT => cap::INPUT_TEXT,
        method::APPS_LIST | method::APPS_ICON | method::APPS_LAUNCH => cap::APPS,
        method::NOTIFICATIONS_WATCH => cap::NOTIFICATIONS,
        method::TRAY_LIST | method::TRAY_CLICK => cap::TRAY,
        _ => return None,
    })
}

/// Streams the host named in a request, by id, registered before the reader moves on to their chunks.
pub type Inbound = HashMap<u32, mpsc::Receiver<Incoming>>;

/// Registers the host streams a request names (`file.push`, `clipboard.set`), synchronously.
pub fn accept_streams(conn: &Conn, request: &Request) -> Result<Inbound, ErrorObject> {
    let ids: Vec<u32> = match request.method.as_str() {
        method::FILE_PUSH if conn.agent.role == Role::Daemon && conn.agent.has_cap(cap::FILE) => {
            vec![request.decode_params::<FilePushParams>()?.stream]
        }
        method::CLIPBOARD_SET if crate::clipboard::SUPPORTED => {
            let contents: ClipboardContents = request.decode_params()?;
            contents
                .items
                .iter()
                .filter_map(|item| item.stream)
                .collect()
        }
        _ => return Ok(Inbound::new()),
    };
    let mut inbound = Inbound::new();
    for id in ids {
        match conn.accept_host_stream(id) {
            Ok(rx) => {
                inbound.insert(id, rx);
            }
            Err(err) => {
                for id in inbound.keys() {
                    conn.close_inbound(*id);
                }
                return Err(err);
            }
        }
    }
    Ok(inbound)
}

pub async fn handle(
    conn: &Arc<Conn>,
    request: &Request,
    mut inbound: Inbound,
) -> Result<Reply, ErrorObject> {
    let name = request.method.as_str();
    if conn.agent.role == Role::Session {
        return handle_in_session(conn, request, inbound).await;
    }
    if let Some(needed) = required_cap(name)
        && !conn.agent.has_cap(needed)
    {
        return Err(ErrorObject::new(
            ErrorCode::CapUnsupported,
            format!("{name} needs the {needed} cap"),
        ));
    }
    match name {
        method::AGENT_PING => Reply::ok(&Empty {}),
        method::AGENT_INFO => Reply::ok(&conn.agent.info(conn.proto)),
        method::EXEC_START => exec::start(conn, request.decode_params()?).await,
        method::EXEC_SIGNAL => exec::signal(conn, request.decode_params()?),
        method::FILE_PUSH => {
            let params: FilePushParams = request.decode_params()?;
            let inbound = inbound.remove(&params.stream).ok_or_else(|| {
                ErrorObject::new(ErrorCode::InternalError, "stream not registered")
            })?;
            files::push(conn, params, inbound).await
        }
        method::FILE_PULL => files::pull(conn, request.decode_params()?).await,
        method::FILE_STAT => files::stat(request.decode_params()?).await,
        method::FILE_MKDIR_TEMP => files::mkdir_temp(request.decode_params()?).await,
        method::TIME_SET => timesync::set(request.decode_params()?),
        method::POWER_SHUTDOWN => power::shutdown(request.decode_params()?),
        method::NET_ADDRS => netinfo::addrs(),
        method::PORTS_LISTENING => ports::listening().await,
        method::FS_FREEZE => conn.agent.freeze.freeze(request.decode_params()?).await,
        method::FS_THAW => conn.agent.freeze.thaw().await,
        method::SESSION_REVEAL => {
            let link = conn.agent.session.current().ok_or_else(|| {
                ErrorObject::new(ErrorCode::NoSession, "no user session helper is connected")
            })?;
            let params: PathParams = request.decode_params()?;
            let (value, _) = link
                .call(name, relay_params(&params), |_| Vec::new())
                .await?;
            Ok(Reply {
                result: value,
                then: None,
            })
        }
        method::CLIPBOARD_GET | method::CLIPBOARD_SET => {
            crate::clipboard::relay(conn, request, inbound).await
        }
        method::DRAG_PROBE => {
            // The drag is in the logged-in user's desktop: caught by their session helper.
            let link = conn.agent.session.current().ok_or_else(|| {
                ErrorObject::new(ErrorCode::NoSession, "nobody is signed in to the guest")
            })?;
            let (value, _) = link
                .call(name, relay_params(&Empty {}), |_| Vec::new())
                .await?;
            Ok(Reply {
                result: value,
                then: None,
            })
        }
        method::SCREEN_ELEMENTS => {
            // The controls are the logged-in user's: read by their session helper.
            let link = conn.agent.session.current().ok_or_else(|| {
                ErrorObject::new(ErrorCode::NoSession, "nobody is signed in to the guest")
            })?;
            let params: ScreenElementsParams = request.decode_params()?;
            let (value, _) = link
                .call(name, relay_params(&params), |_| Vec::new())
                .await?;
            Ok(Reply {
                result: value,
                then: None,
            })
        }
        method::WINDOWS_LIST
        | method::WINDOW_ACTIVATE
        | method::WINDOW_CLOSE
        | method::WINDOW_MINIMIZE
        | method::WINDOW_LOWER
        | method::SHELL_SEAMLESS
        | method::INPUT_TEXT
        | method::WINDOW_HIT_TEST
        | method::WINDOW_MOVE
        | method::APPS_LIST
        | method::APPS_ICON
        | method::APPS_LAUNCH
        | method::NOTIFICATIONS_WATCH
        | method::TRAY_LIST
        | method::TRAY_CLICK
        | method::DISPLAY_SET => {
            // The desktop's windows and display are the signed-in user's: served by their session helper, which
            // sends `windows.changed` on through us once it was asked for the list.
            let link = conn.agent.session.current().ok_or_else(|| {
                ErrorObject::new(ErrorCode::NoSession, "nobody is signed in to the guest")
            })?;
            // Checked here, relayed re-encoded: the helper is never handed what the host sent as it came.
            let params = match name {
                method::WINDOWS_LIST
                | method::APPS_LIST
                | method::NOTIFICATIONS_WATCH
                | method::TRAY_LIST => relay_params(&request.decode_params::<Empty>()?),
                method::DISPLAY_SET => relay_params(&request.decode_params::<DisplaySetParams>()?),
                method::SHELL_SEAMLESS => {
                    relay_params(&request.decode_params::<ShellSeamlessParams>()?)
                }
                method::INPUT_TEXT => relay_params(&request.decode_params::<InputTextParams>()?),
                method::WINDOW_HIT_TEST => {
                    relay_params(&request.decode_params::<WindowHitTestParams>()?)
                }
                method::WINDOW_MOVE => relay_params(&request.decode_params::<WindowMoveParams>()?),
                method::APPS_ICON => relay_params(&request.decode_params::<AppIconParams>()?),
                method::TRAY_CLICK => relay_params(&request.decode_params::<TrayClickParams>()?),
                method::APPS_LAUNCH => relay_params(&request.decode_params::<AppLaunchParams>()?),
                method::WINDOW_ACTIVATE
                | method::WINDOW_CLOSE
                | method::WINDOW_MINIMIZE
                | method::WINDOW_LOWER => relay_params(&request.decode_params::<WindowIdParams>()?),
                // Every method of this arm is named above; a new one must be too.
                _ => relay_params(&request.decode_params::<Empty>()?),
            };
            let (value, _) = link.call(name, params, |_| Vec::new()).await?;
            Ok(Reply {
                result: value,
                then: None,
            })
        }
        method::INPUT_IDLE => {
            // The session's input: read by its session helper.
            let link = conn.agent.session.current().ok_or_else(|| {
                ErrorObject::new(ErrorCode::NoSession, "nobody is signed in to the guest")
            })?;
            let (value, _) = link
                .call(name, relay_params(&Empty {}), |_| Vec::new())
                .await?;
            Ok(Reply {
                result: value,
                then: None,
            })
        }
        // Answered here, by root: never by the session helper, which the signed-in user controls.
        method::SESSION_STATE => {
            let state = tokio::task::spawn_blocking(crate::os::session_state)
                .await
                .map_err(|_| {
                    ErrorObject::new(ErrorCode::InternalError, "reading the session failed")
                })?;
            Reply::ok(&SessionStateResult { state })
        }
        #[cfg(windows)]
        method::SYSTEM_STATUS => {
            let status = tokio::task::spawn_blocking(crate::os::system_status)
                .await
                .map_err(|_| {
                    ErrorObject::new(ErrorCode::InternalError, "reading the system failed")
                })?;
            Reply::ok(&status)
        }
        method::HELLO => Err(ErrorObject::new(
            ErrorCode::InvalidRequest,
            "hello is sent by the agent",
        )),
        _ => Err(ErrorObject::new(
            ErrorCode::MethodNotFound,
            format!("unknown method {name}"),
        )),
    }
}

/// What a user-session helper serves the daemon: processes as its user, and revealing files in its desktop.
async fn handle_in_session(
    conn: &Arc<Conn>,
    request: &Request,
    inbound: Inbound,
) -> Result<Reply, ErrorObject> {
    match request.method.as_str() {
        method::CLIPBOARD_GET if crate::clipboard::SUPPORTED => {
            crate::clipboard::get(conn, request.decode_params()?).await
        }
        method::CLIPBOARD_SET if crate::clipboard::SUPPORTED => {
            crate::clipboard::set(conn, request.decode_params()?, inbound).await
        }
        method::SCREEN_ELEMENTS if crate::screen::SUPPORTED => {
            crate::screen::elements(request.decode_params()?).await
        }
        method::DRAG_PROBE if crate::drag::SUPPORTED => crate::drag::probe().await,
        method::INPUT_IDLE if crate::input::SUPPORTED => crate::input::idle(),
        method::WINDOWS_LIST if crate::wintrack::SUPPORTED => crate::wintrack::list(conn).await,
        method::WINDOW_ACTIVATE if crate::wintrack::SUPPORTED => {
            crate::wintrack::activate(request.decode_params()?).await
        }
        method::WINDOW_CLOSE if crate::wintrack::SUPPORTED => {
            crate::wintrack::close(request.decode_params()?).await
        }
        method::WINDOW_MINIMIZE if crate::wintrack::SUPPORTED => {
            crate::wintrack::minimize(request.decode_params()?).await
        }
        method::WINDOW_LOWER if crate::wintrack::SUPPORTED => {
            crate::wintrack::lower(request.decode_params()?).await
        }
        method::APPS_LIST if crate::apps::SUPPORTED => crate::apps::list().await,
        method::NOTIFICATIONS_WATCH if crate::notify::SUPPORTED => crate::notify::watch(conn).await,
        method::TRAY_LIST if crate::tray::SUPPORTED => crate::tray::list().await,
        method::TRAY_CLICK if crate::tray::SUPPORTED => {
            crate::tray::click(request.decode_params()?).await
        }
        method::APPS_ICON if crate::apps::SUPPORTED => {
            crate::apps::icon(request.decode_params()?).await
        }
        method::APPS_LAUNCH if crate::apps::SUPPORTED => {
            crate::apps::launch(request.decode_params()?).await
        }
        method::WINDOW_HIT_TEST if crate::wintrack::SUPPORTED => {
            crate::wintrack::hit_test(request.decode_params()?).await
        }
        method::WINDOW_MOVE if crate::wintrack::SUPPORTED => {
            crate::wintrack::move_window(request.decode_params()?).await
        }
        method::INPUT_TEXT if crate::wintrack::SUPPORTED => {
            crate::wintrack::input_text(request.decode_params()?).await
        }
        method::SHELL_SEAMLESS if crate::wintrack::SUPPORTED => {
            crate::wintrack::shell_seamless(request.decode_params()?).await
        }
        method::DISPLAY_SET if crate::wintrack::SUPPORTED => {
            crate::wintrack::display_set(request.decode_params()?).await
        }
        method::AGENT_PING => Reply::ok(&Empty {}),
        method::AGENT_INFO => Reply::ok(&conn.agent.info(conn.proto)),
        method::EXEC_START => exec::start(conn, request.decode_params()?).await,
        method::EXEC_SIGNAL => exec::signal(conn, request.decode_params()?),
        method::SESSION_REVEAL => {
            let params: PathParams = request.decode_params()?;
            crate::os::reveal(std::path::Path::new(&params.path))
                .map_err(|err| io_error("cannot reveal it", &err))?;
            Reply::ok(&Empty {})
        }
        name => Err(ErrorObject::new(
            ErrorCode::MethodNotFound,
            format!("{name} is not served by the session helper"),
        )),
    }
}

/// Maps an I/O error to the protocol's error codes.
pub fn io_error(context: &str, err: &std::io::Error) -> ErrorObject {
    let code = match err.kind() {
        std::io::ErrorKind::NotFound => ErrorCode::NotFound,
        std::io::ErrorKind::PermissionDenied => ErrorCode::PermissionDenied,
        std::io::ErrorKind::AlreadyExists => ErrorCode::Busy,
        _ => ErrorCode::IoError,
    };
    ErrorObject::new(code, format!("{context}: {err}"))
}
