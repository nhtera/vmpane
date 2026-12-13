# Guest agent protocol

`vmpane-agent` runs inside the guest as root (Linux, macOS) or LocalSystem (Windows) and dials the host. The
helper (`VMPaneVM`) accepts at most one agent connection per VM and serves the `agent.*` control methods over
it ([control protocol](control-protocol.md)).

The Rust types in `agent/crates/vmpane-agent-proto` are the schema source. `agent/proto/schema/protocol.json`
(methods, directions, caps, JSON Schemas, limits, error codes) and the test vectors in `agent/proto/vectors`
are generated from them:

```
cd agent && cargo test -p vmpane-agent-proto -- --ignored regen
```

A normal `cargo test` fails when the committed files are stale. The host's Swift codec
(`VMPaneControl/Agent`) is tested against the same vectors.

**The host treats every byte from the guest as untrusted.**

## Transports

The agent tries these in order on every (re)connect. Its backoff is 1 s, doubling to 30 s, and back to 1 s
after a connection that lasted 10 s.

| guest | transport | host end |
|---|---|---|
| Linux, macOS on VZ | vsock CID 2, port 6271 | `VZVirtioSocketListener` on the VM's socket device |
| Windows on QEMU | virtio-serial port `app.vmpane.agent.0` | `run/<sid>/agent.sock` (QEMU listens, the helper connects while the VM runs and no Windows install uses the port) |
| fallback | TCP: QEMU `10.0.2.200:6271` (slirp `guestfwd`), VZ NAT gateway `:6271` | never on the host's own network; `hello.token` required |

`vmpane-agent --connect unix:<path>` dials a Unix socket instead (tests).

## Frames

```
u32 BE length | u8 type | payload          length = 1 + payload length
```

| type | payload | limit |
|---|---|---|
| 0 message | one JSON-RPC 2.0 object, UTF-8 | 1 MiB |
| 1 chunk | `u32 BE stream id` + 1 or more bytes | 256 KiB of data |
| 2 end | `u32 BE stream id` + `u8 status` (0 ok, 1 error, 2 cancelled) | — |

A frame whose header breaks a limit is rejected before its payload is read. JSON nesting is limited to 32 levels.
Nesting is checked on the raw bytes, before parsing. Strings and object keys are limited to 64 KiB each.
Larger data travels on streams.

## Streams

Stream ids are never 0. The side that names a stream in a request or a result allocates its id: the host uses
odd ids, the guest even ones. Data flows from the frame's sender. At most 16 streams are open on a connection,
both directions together.

A response that names a stream is always sent before the stream's first chunk. The host registers the streams
in a response before it reads further, so data that follows at once is never "unknown".

The host stops reading the socket while one stream holds more than 4 MiB nobody has consumed. That pushes back
on the guest through the transport.

A macOS guest's vsock stalls for good once about 240 KiB are in flight from the guest (a 256 KiB file chunk
never arrived; a stream of them lost bytes, and the host saw broken frames). Linux guests' vsock does not. So an
agent with cap `ack` (macOS) gets `transport.ack {bytes}` from the host: right after `hello`, then for every 32 KiB
read. It keeps at most 128 KiB beyond the last acknowledgement on the socket. Agents without the cap get none, and
an agent that never hears one (an older host) does not wait.

## Handshake

The guest speaks first, with `hello`:

```json
{"jsonrpc":"2.0","id":1,"method":"hello","params":{"proto":1,"minProto":1,"agentVersion":"0.1.0","os":"linux",
 "arch":"aarch64","osVersion":"Ubuntu 24.04.3 LTS","caps":["exec","file","time","power","net","ports","freeze"],
 "session":false,"token":null}}
```

The host answers `{proto, hostVersion}` with the highest version in both `[minProto, proto]` ranges. Without
an overlap it answers error `protoUnsupported` (-32017, `data: {proto, minProto}`) and closes. The agent then
retries every 5 minutes; a guest-tools update fixes it. The floor stays `proto` 1 for all of v1.x, so older
agents keep working with newer hosts.

Nothing else is accepted before `hello`. On TCP, a wrong or missing token gets `unauthorized` and the host
closes. The host then sets the guest clock (`time.set`); it does the same after a resume.

## Methods

Host → guest requests unless noted. A method whose cap the agent did not advertise answers `capUnsupported`.

| method | cap | params → result |
|---|---|---|
| `agent.info`, `agent.ping` | — | `{}` → info / `{}` |
| `exec.start` | exec | `{argv \| shell, env, cwd, as: user\|admin, stdin, timeoutMs}` → `{execId, stdout, stderr, stdin?}` (guest streams). With `desktop: true` (sent only to agents with the `desktop` cap; `as: user`, no stdin, no timeout) → `{execId, pid}`: the session helper starts it with the desktop's environment and no output, and it stays when the connection ends; `exec.exited` comes once it and what it started ended, `exec.signal` ends them all (a Windows job; a process group elsewhere; on macOS an app bundle's path as `argv[0]` opens a new instance through LaunchServices, and the launch follows that app) |
| `exec.signal` | exec | `{execId, signal: int\|term\|kill}` → `{}` |
| `exec.exited` (guest → host) | — | `{execId, code, signal, timedOut}`, after both output streams ended |
| `file.push` | file | `{path, size, sha256, stream, mode, overwrite}` + host stream → `{size, sha256}` once the stream ended |
| `file.pull` | file | `{path, maxBytes}` → `{size, stream}` (guest stream of exactly `size` bytes) |
| `file.stat` / `file.mkdirTemp` | file | `{path}` → `{kind, size, mode, mtimeUnixNanos}` / `{prefix}` → `{path}` |
| `session.reveal` | reveal | `{path}` → `{}`: selects it in Finder / Explorer / the file manager (user-session helper) |
| `clipboard.get` / `clipboard.set` | clipboard | `{types}` → `{items}` / `{items}` → `{}`: text and PNG on streams (≤ 32 MiB), file lists inline; macOS and Windows guests (user-session helper). Agents with `clipboard.rich` also carry formatted text, `html` (a UTF-8 HTML document; Windows' CF_HTML converted) and `rtf`, on streams; the host sends or asks for those only then (an older agent refuses unknown types) |
| `display.set` | display | `{widthPx, heightPx, scale}` → `{widthPx, heightPx, scalePercent?}`: the guest display's mode (the driver's mode of that size, else the largest that fits, else its smallest) and its text scale (`scale` 2 is 200 %), as the guest took them; `scalePercent` is absent when Windows refused the scale (Windows guests on virtio-gpu; user-session helper) |
| `clipboard.changed` (guest → host) | — | `{types, seq}`, at most 10/s |
| `time.set` | time | `{unixNanos}` → `{}` |
| `power.shutdown` | power | `{reboot, force}` → `{}` (answered first) |
| `net.addrs`, `ports.listening` | net, ports | → interfaces / listening sockets (hints only) |
| `drag.probe` | drag | `{}` → `{items: [{path, folder}]}`: the files a drag going on in the guest carries (none without one), caught by a nearly invisible drop target over the whole screen that refuses the drop, so the guest's drag ends cancelled once its button goes up (Windows; user-session helper) |
| `input.idle` | input.idle | `{}` → `{idleMs}`: milliseconds since the signed-in session last took input (keys, pointer). After a live snapshot the host sends right Ctrl alone, which does nothing, until this says the guest has it (and waits at least 1 s), so an agent's first input is not lost (Windows; user-session helper) |
| `windows.list` | windows | `{}` → `{seq, windows: [{id, pid, app, title, class, rect: [x, y, w, h], kind: normal\|dialog\|popup\|menu\|tooltip, state: normal\|minimized\|maximized, owner?, topmost, aumid?}], foreground, covers?, secureDesktop?}`: the signed-in user's app windows top to bottom (at most 256; titles and classes ≤ 256 characters), in display pixels as drawn (DWM's extended frame bounds). Not listed: hidden, cloaked, click-through, fully transparent and empty windows, the agent's own, and the shell's (taskbar, desktop, Start, search). `covers`: `[x, y, w, h]` of unlisted windows drawn above a listed one that cross it (the taskbar, a notification), whose pixels that window's picture holds there. `aumid`: the AppUserModelID the taskbar knows the window by (the window's own, else its packaged process's; cut like the title), which ties it to an `apps.list` id. `secureDesktop`: true while the secure desktop has the screen (a UAC prompt; the session cannot open the input desktop). The first call on a connection starts `windows.changed` on it (Windows; user-session helper) |
| `windows.changed` (guest → host) | — | `{seq, upserts, removed, order?, foreground, covers?, secureDesktop?}`, at most 30/s, only to a host that asked for `windows.list` on the connection: windows that came or changed, ids that went, all ids top to bottom when the order changed, all covers when they changed, `secureDesktop` when it changed. The helper looks again after each top-level window's WinEvent (or the desktop's reorder) and every 200 ms, and sends only what differs. `seq` counts up by one from the list's; a gap means a change was missed: list again |
| `input.text` | input.text | `{text}` (≤ 4096 characters) → `{}`: types the text into the window with the keyboard as Unicode characters (`SendInput` with `KEYEVENTF_UNICODE`), whatever the guest's layout: what a Mac input method composed (Vietnamese Telex, Pinyin, the emoji picker) in seamless mode (Windows; user-session helper) |
| `apps.list` / `apps.icon` / `apps.launch` | apps | `{}` → `{apps: [{id, name}]}`: the Start menu's All apps (the shell's AppsFolder: desktop programs and Store apps; uninstallers, help files and web links left out; at most 512, by name) / `{id, size}` (16 to 256 pixels) → `{png}` (base64, ≤ 64 KiB) / `{id, files?}` → `{}`: starts the app as the Start menu does (`shell:AppsFolder\<id>`) and opens each file (guest path, at most 64) with its default app. Ids with quotes, control characters or `..` are refused (Windows; user-session helper) |
| `window.hitTest` / `window.move` | windows | `{id, x, y}` → `{area: client\|caption\|border\|button\|nowhere}`: what part of the window a display pixel is, as the window answers `WM_NCHITTEST` (200 ms at most) / `{id, rect}` → `{rect}`: puts the window's drawn frame at `rect` (display pixels; the invisible resize borders are added back) and answers where Windows put it. Seamless mode moves a window's Mac window itself when a press lands on its title bar, then moves the guest window |
| `shell.seamless` | windows | `{on, workArea?: [x, y, w, h]}` → `{}`: on hides the taskbar (set to hide itself too), sets the work area where maximized windows go (display pixels; the whole display without one) and turns transparency effects off (Windows 11's Mica draws the wallpaper into windows); off puts back the work area and transparency setting on found (user-session helper) |
| `notifications.watch` / `notifications.shown` (guest → host) | notifications | `{}` → `{}`: from now on, this connection (and no other) gets `notifications.shown {app, title, body}` for each toast Windows shows: read every 2 s from the signed-in user's notification database (`%LOCALAPPDATA%\Microsoft\Windows\Notifications\wpndatabase.db`, read-only, with Windows' own `winsqlite3.dll`), so no app is hooked. `app` is the sender's AppUserModelID, `title` the toast's first text, `body` the others joined by line breaks (each at most 512 characters); at most 30 a minute, none from before the watch (Windows; user-session helper) |
| `system.status` | system.status | `{}` → `{rebootPending, diskFreeBytes, diskTotalBytes}`: whether updates wait for a restart (Windows Update's `RebootRequired` or servicing's `RebootPending` key) and the system drive's space (`%SystemDrive%`); answered by the daemon (Windows) |
| `tray.list` / `tray.click` | tray | `{}` → `{items: [{index, name, png?}]}` / `{index, name, button: left\|right}` → `{}`: the notification area's app icons left to right (at most 64; names are the tooltips on one line, ≤ 256 characters; `png` the icon as the taskbar draws it, its background transparent) / clicks one (the one at `index` if it still has `name`, else the first named so): left through UI Automation's Invoke, right as a mouse click on it, so its menu opens. The taskbar fills its notification area only while it shows: in seamless mode it shows for the call and hides again (the work area is put back), and every icon is promoted out of "Show hidden icons" while the mode is on (put back when it ends) (Windows; user-session helper) |
| `window.activate` / `window.close` / `window.minimize` / `window.lower` | windows | `{id}` → `{}`: brings the window to the front with the keyboard (restored when minimized) / asks it to close as its close button does / minimizes it as its minimize button does (`SC_MINIMIZE`) / puts it at the bottom of the z-order without activating it (seamless mode lowers windows whose Mac windows are on another Space). `minimize` and `lower` are in agents from 1.0.0-beta.14 (older ones answer `methodNotFound`); `notFound` for a window that is gone |
| `fs.freeze`, `fs.thaw` | freeze | `{timeoutMs ≤ 60000}` → `{frozen}` / → `{thawed}` |
| `session.state` | session.state | `{}` → `{state: greeter\|locked\|unlocked\|unknown}`, answered by the daemon (root) from what the signed-in user cannot set: Windows, the console session's `WTSSessionInfoEx` (no user name: the sign-in screen; else its lock flag); Linux, logind's foreground seat session (class `greeter`: the login screen; a user session is `unlocked`, or `unknown` with its lock hint, which is the user's to set); macOS, `/dev/console` owned by root (the login window), else `IOConsoleUsers`' `CGSSessionScreenIsLocked` for the console user |
| `screen.elements` | screen | `{maxElements ≤ 800}` → `{elements: [{role, name, value?, rect: [x, y, w, h], enabled, focused}], truncated}`: the controls of the user's foreground window in display pixels, names ≤ 120 characters (user-session helper: UI Automation on Windows; macOS: the accessibility tree once Accessibility is granted, else `permissionDenied` and, the first time, macOS's prompt; read in a short-lived `vmpane-agent screen-elements` child, since a running process keeps its first answer about the grant) |
| `agent.heartbeat` (guest → host) | — | `{}` every 5 s |
| `transport.ack` (host → guest) | ack | `{bytes}`: bytes the host has read on this connection (see Streams) |

Notes on individual methods:

- **`exec.start`:** `as: "admin"` runs in the daemon. `as: "user"` runs in the logged-in user's session helper
  and answers `noSession` without one. The process leads its own process group, so a timeout, a signal or a
  disconnect kills the whole tree.
- **`file.push`:** writes a hidden temporary file beside the target. It checks size and SHA-256, syncs, then
  renames the file into place.
- **`fs.freeze`:** freezes Linux file systems with `FIFREEZE`. They always thaw: on `fs.thaw`, on the timeout
  (default 10 s), or when the host disconnects. macOS only syncs, which is no consistency point, so it reports
  nothing frozen. The helper takes a disk snapshot of a running VM only when something was frozen.
- **`agent.heartbeat`:** after a VZ snapshot restore the guest's vsock socket survives while the host's is gone.
  Only a write notices that, so the agent writes every 5 s.

Errors are JSON-RPC's standard codes, plus:

| code | name | code | name |
|---|---|---|---|
| -32017 | protoUnsupported | -32045 | timeout |
| -32040 | helloRequired | -32046 | tooLarge |
| -32041 | capUnsupported | -32047 | busy |
| -32042 | notFound | -32048 | noSession |
| -32043 | permissionDenied | -32049 | integrity |
| -32044 | ioError | -32050 | unauthorized |

## User-session helper

`vmpane-agent session` (the same binary) runs in each user session. It is started by:
- Linux: the global systemd user unit `vmpane-session.service`;
- macOS: a LaunchAgent;
- Windows: the service, in the console session.

It dials the daemon's socket (`/run/vmpane-agent.sock`, `/var/run/vmpane-agent.sock` on macOS) and speaks
this same protocol, with the daemon in the host's role.

The daemon relays to the current helper, mapping exec and stream ids both ways:
- `exec.start {as: "user"}` and its `exec.signal`, stdin and output (desktop launches too);
- `session.reveal`, `screen.elements`, `drag.probe`, `input.idle`, `display.set`, `windows.list` and `window.*`;
- `clipboard.get` / `clipboard.set` with their streams;
- the helper's `clipboard.changed` and `windows.changed`, which go on to the host. The helper polls the pasteboard every 250 ms and
  does not report its own `clipboard.set`.

Without a helper these answer `noSession`. The `session` flag in `agent.info` says whether a helper is
connected now.

The socket is world-writable. Who may stay:
- the peer's uid must own the active console session: logind's foreground seat session on Linux (any active
  session on a guest without seats), the owner of `/dev/console` on macOS;
- while one user's helper is connected, another user's is refused;
- on Windows the service launches the helper itself, as the console user, on a named pipe with a random name.
  Only SYSTEM and that user may open the pipe, and only the launched process id is served;
- the helper must be the daemon's own version. On a mismatch, after a guest-tools update, the daemon refuses
  its `hello`, the helper exits 0, and its service manager starts the installed binary.

## Violations

Each of these makes the host close the connection:
- a bad frame or message, or a limit broken;
- a request from the guest other than `hello`;
- a notification not listed above;
- a response to no request;
- data on a stream no response named;
- `clipboard.changed` faster than 10/s, `windows.changed` faster than 30/s.

The helper then refuses agent connections for 1 s, doubling to 60 s after repeated violations.

A request the host abandoned on its timeout gets its late answer ignored, and the data of any streams that
answer named is dropped.

## Delivery

- **Linux:** `guest-tools/build-linux.sh` stages the static aarch64 musl binary, `install.sh`, the systemd unit
  and `SHA256SUMS`. The app carries them in `Contents/Resources/GuestTools/linux` and the helper's runtime copy
  in `GuestTools/linux`. VZ shares that directory read-only as the virtiofs tag `vmpane-tools`. To install or
  update:

  ```
  sudo mkdir -p /mnt/vmpane-tools && (mountpoint -q /mnt/vmpane-tools || sudo mount -t virtiofs vmpane-tools /mnt/vmpane-tools) && sudo /mnt/vmpane-tools/install.sh
  ```
- **macOS:** `guest-tools/build-macos.sh` builds `VMPane Agent.pkg`. It installs the binary in
  `/Library/Application Support/VMPane/Agent`, the LaunchDaemon `app.vmpane.agent` and the LaunchAgent
  `app.vmpane.session` (Aqua sessions). Signing:
  - the binary with `VMPANE_SIGN_IDENTITY` (hardened runtime);
  - the package with `VMPANE_INSTALLER_IDENTITY` (Developer ID Installer);
  - notarized with `VMPANE_NOTARIZE=1`.

  macOS guests find it at `/Volumes/My Shared Files/vmpane-tools`.
- **Windows:** the agent ships as an MSI on the guest-tools ISO. The app also carries it on its own in
  `GuestTools/windows` (with `SHA256SUMS`), for updates.
- **Updates:** a Linux or Windows agent older than the helper's VMPane (`hello.agentVersion`, ordered as SemVer)
  is updated by the helper through the agent. Gating:
  - once per helper run;
  - not while an AI agent's request runs or it changed something in the last 10 s, or while a command, transfer
    or take-over is under way;
  - `agent.autoUpdate: false` turns it off, and `vm.tools.update` runs it on demand.

  The files are checked against the runtime's `SHA256SUMS` and pushed with `file.push`. The installer then runs
  out of the agent's reach, since the install restarts the agent and its commands end with it:
  - **Linux:** `install.sh`, from a fresh root-only `/var/tmp` folder, in a `systemd-run` unit.
  - **Windows:** msiexec in a detached PowerShell, from a fresh folder under Program Files, after checking the
    MSI's hash again, followed by `Start-Service vmpane-agent`.

  The helper waits up to 2 minutes for an agent of its version, and records the result in the VM's audit log and
  as the `agent.toolsUpdate` notification. macOS agents are updated by hand: the pkg takes the agent down first.

## Testing

| what | command |
|---|---|
| unit and stand-in-host tests | `cd agent && cargo test --workspace` |
| Swift codec and connection (incl. against the built agent) | `scripts/test.sh --swift-only --filter 'Agent\|Vector\|Randomized'` |
| real Linux guest | `scripts/itest.sh agent-linux` |
| fuzz smoke, nightly | `scripts/fuzz.sh [seconds]` |
