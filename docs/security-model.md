# Security model

What VMPane protects, from whom, and where the limits are. The guest agent's wire format is in
`agent-protocol.md`; the control sockets' in `control-protocol.md`.

## Assets and actors

Assets: the Mac's files and credentials; each VM's data (disks, saved memory and snapshots, which are plain
files like the disks); a Windows VM's TPM and UEFI variables; the agent policy and its key.

| actor | trusted? | reaches VMPane through |
|---|---|---|
| a guest OS | no: it may own QEMU (Windows) or VMPane's guest agent | QEMU's emulated devices, QMP and SPICE; the agent's vsock or virtio-serial channel; shared folders (virtiofs, or WebDAV for Windows); addresses and file names it reports |
| an AI agent | bounded by the VM's policy | MCP (`vmpane mcp`), and `vmpane` run without a terminal |
| the person at the Mac | yes | the app; `vmpane` at a terminal (`operator`, once granted) |
| other processes of the same user | out of scope | everything the user can; VMPane only detects edits of the policy files |
| other users of the Mac | no | nothing: VMPane's folder is 0700, sockets 0600, and helpers check the peer's uid |
| the person's paired iPhones | yes, for `RemoteAction`'s list | the gateway in the app (`remote-protocol.md`), while the person lets iPhones connect |
| the network | no | port forwards the person bound to all interfaces; the gateway's port, which completes no connection without a paired iPhone's key |

## Threat: any guest

- **Guest tools channel.** The host decodes the agent's frames with fixed caps (1 MiB JSON frames, bounded
  streams); a violation closes the channel. A file copied out of a guest goes where the host side named it:
  `vmpane cp` wherever you say, an agent's `vm_file_pull` only inside `~/VMPane Exchange/<vm>/`. Names the
  guest chooses (files copied or dragged out of it) go through `HostFileSink`: only under its folder (the
  clipboard's staging folder, `~/Library/Caches/app.vmpane.mac.vm/Clipboard/<vm>/`, or the folder Finder named for
  a drag), checked (`SafeName`), opened with `O_NOFOLLOW` and `O_EXCL` relative to that folder, never over an
  existing file, quarantined, with count and size caps (1000 files, 2 GiB). Folders are listed by the guest's user
  and walked without following links.
- **Addresses the guest reports** (DHCP leases, agent hints) only nominate: the helper uses an address only when
  the host's ARP table maps it to the VM's MAC on the VM's bridge, inside the NAT subnet.
- **Shared folders for Windows** are served by a WebDAV server on 127.0.0.1 behind a random 128-bit path,
  jailed to the share (`PathJail`: walk with `openat` and `O_NOFOLLOW`), with connection and idle limits.
- **Clipboard and drag and drop** move data only while the person has the VM window in front (clipboard), drops
  on it, or drags out of it; files from the guest go through `HostFileSink`. Files copied on the Mac go into the
  guest user's own staging folder (each copy replaces the last; at most 1000 files, 2 GiB). Dragging out of a
  Windows VM starts only from a drag the person makes out of the window: the guest names what it drags, and its
  drag is refused in the guest (DROPEFFECT_NONE), so a "move" never deletes anything there.
- **Imported Parallels VMs** come from elsewhere: their settings are parsed with external entities off and
  sizes bounded, and `qemu-img` converts the disk under a deny-by-default sandbox
  (`VMPaneQEMU/Sandbox/qemu-img-import.sb`: read the image's folder, write the new VM's, no network).
- **File copies named by clients other than the app** (`agent.file.push/pull`, `vm.files.drop`) never touch
  VMPane's own folder or a VM bundle (the policy key, the kill switch, configs), links resolved.
- **Control sockets** accept only the same uid, at most 128 connections, 1 MiB lines; a malformed request gets
  an error, an oversized one closes the connection (`itest/scenarios/security.sh`).

## Threat: a hostile Windows guest

A guest controls every device QEMU emulates for it, so we assume a guest can take over the QEMU process.
What it can reach then:

| process | runs as | sandbox | can reach |
|---|---|---|---|
| `qemu-system-aarch64` | the user | `VMPaneQEMU/Sandbox/qemu.sb` (deny by default) | its VM bundle (read; write only `current/`: disks, UEFI variables, saved state) and run directory, the QEMU runtime copy (read), HVF, outbound IP (slirp NAT), listening sockets for the VM's port forwards, the host's DNS configuration |
| `swtpm` | the user | `VMPaneQEMU/Sandbox/swtpm.sb` | its VM bundle (read; write only `current/aux/tpm`) and run directory; no network, no hypervisor |
| helper (`VMPaneVM`) | the user | none (v2 hardening item) | everything the user can |

- Seamless mode shows guest windows as Mac windows, so what Windows says about them is untrusted: window titles
  (at most 256 characters, control characters dropped), positions, app names and icons. The agent may list at most
  256 windows and 512 apps, and report window changes at most 30 times a second (more closes its connection). A
  guest window is never drawn over the menu bar, and a crop shows only pixels from the guest's own display. The
  helper's Dock icon and its app menu follow the Windows app in front, but take their name and icon from the Mac
  app VMPane made for it, never from the window.
- The Mac apps seamless mode writes for Windows apps (`~/Applications/VMPane Apps/`) are AppleScript applets
  VMPane compiles itself, signed ad hoc: the guest supplies only a name (made a safe file name) and a PNG icon
  (decoded and re-encoded). A stub only opens a `vmpane://open` link, and a link names a VM and an app id, never a
  file: files reach Windows only when you hand them to a stub, which leaves their list where only VMPane reads it,
  and only the app's own request copies them in.
- What else seamless mode takes from the guest is untrusted too, and only ever decides what VMPane shows: a window's
  AppUserModelID (cleaned and capped like a title) only picks which listed app a window belongs to (an app is
  launched only by an id `apps.list` named), and the guest's "secure desktop" flag only shows the Windows display
  in the VM window (the Dock icon bounces at most once a minute). Whether Windows is locked comes from the agent's
  root service (`session.state`), which the signed-in user cannot set.
- Windows' notifications reach Notification Center as text only: the app id, title and body the agent read from the
  user's notification database, cleaned and capped (512 characters; at most 30 a minute, more closes the connection), shown under the name of the
  Mac app VMPane made (or the id's last part), never with the guest's images or actions.
- The notification area's menu shows what the guest says its icons are: names cleaned and capped, pictures kept
  only as PNG (decoded by AppKit, at most 64 KiB). Choosing one only asks the guest to click that icon.
- Opening a Windows app at the guest's lock or sign-in screen types the password kept for the VM, with the checks
  `vm.signIn` makes (the root service's lock state, a password field found on the screen), and only for the
  person's own request (the app, or an operator `vmpane` session): an agent's `vm.apps.launch` never signs in, and
  only the app or an operator session may copy Mac files in (`vmpane apps open`).
- QEMU is built HVF-only with a device allowlist (`qemu/SECURITY-DEVICES.md`): no TCG, no VNC, no
  remote block drivers. Its only entitlement is the hypervisor; library validation stays on (every
  library is signed with our Team ID).
- Every byte from QEMU reaching the helper is untrusted: QMP lines are capped at 1 MiB, decoded strictly
  (a violation closes the connection), and unread events are bounded; `screendump` files are read with
  `O_NOFOLLOW`, size-capped and parsed strictly (P6, 8-bit, at most 8192×8192).
- Text read from a guest's screen (`vm.screen.read`: recognized by Vision on the Mac, or controls the guest tools
  list) is untrusted content for agents: control and bidirectional formatting characters are dropped, names are
  length-capped, the MCP result marks it `untrusted_guest_text`, and it never goes to logs or the audit record.
  Controls are only those of the foreground window that are on screen, and a password field's value is never
  read, so Look only shows no more than a screenshot would.
- Nothing from the config reaches a QEMU option string unescaped: paths and values have `,` doubled,
  the VM's name never reaches QEMU, and port forwards (also changed live through HMP) are built only from
  validated parts (IPv4 literal, ports 1–65535, `tcp`/`udp`).
- QEMU's sockets (QMP, SPICE, TPM, guest agent) live in the 0700 run directory; SPICE has no TCP
  listener and no ticket, so the directory's permissions are its access control.
- The children are recorded in `run/<sid>.children` before they run and hold the bundle lock, so no second
  QEMU can open the same disks, and a helper that dies has its children reaped by the next launch.

## Threat: an AI agent acting through VMPane

The agent policy is a guardrail for AI agents that drive VMs through VMPane's interfaces (MCP, and the `vmpane`
CLI run without a terminal). An agent with a general shell on the Mac is not constrained by it: it could edit
files, sign binaries or drive the app's UI like the user.

- **Who is asking** comes from the control-socket peer's code signature (audit token), never from what it says
  (`PeerClassifier`). A release helper accepts as the app only `app.vmpane.mac` signed with its own Team ID
  and Apple's anchor; `app.vmpane.mac.cli` is the CLI; everything else is an agent. The helper's own window
  runs in the helper's process. Development (ad hoc) builds compare identifiers only, and only they honour the
  integration tests' bridge (`app.vmpane.mac.itest`, built by `scripts/itest.sh`, never shipped).
- **What it may do** is `ControlMethodPolicy`'s table at the VM's level (`off` by default; `observe`,
  `control`, `exec`, `admin`); app-only actions stay app-only. Core-direct library operations (`LibraryOps`)
  use the same table; agents see only VMs at `observe` or above.
- **The level counts only with VMPane's tag**: `mcp.tag` = HMAC-SHA256 over the VM id, the `mcp` settings and
  `clipboard.allowWithAgents`, written when the app changes them. A level raised in `config.json` by hand reads
  as `off`. The key is a 0600 file, `policy.key`, in VMPane's folder: the login keychain is not available to
  helpers started from SSH or on a locked Mac, and an agent able to read the file has a shell anyway. (A
  keychain item with a trusted-application ACL, shown to work in spike S4, can replace it.)
- **Operator**: your own `vmpane` at a terminal acts as `operator` (everything but app-only actions, whatever
  the level) when stdin and stdout are terminals, no ancestor is `vmpane mcp`, and you granted it once
  (`vmpane operator grant`, a tagged `operator.grant` file; `revoke` removes it). The helper believes the
  operator claim only from a peer signed as the CLI. An agent faking a terminal (e.g. `script`) with a grant
  in place passes; that agent has a shell, and every operator call is audited as `operator`.
- **Kill switch**: `vmpane mcp kill`, the menu bar or ⌃⌥⌘. (while VMPane runs), or `mcp.disableAll` from any
  client, writes a tagged `killswitch` file every helper watches (and reads at launch), so it works with no app
  running. While engaged, every non-app call is refused (helpers and Core-direct library operations), agent
  connections close, commands and desktop apps agents started are killed (after the agent left too), their file transfers stop, and port forwards agents
  added go down (measured: all within 0.15 s). Only the app releases it. The file is written released when the
  policy key is made; after that a missing or edited file counts as engaged.
- **Take over** (the VM window's HUD, or the person's own key or click in the guest's screen while an agent acts): every
  non-read-only agent request, and reading the guest's clipboard, is refused (`takenOver`) until the person resumes,
  also after a wait for the person's answer, a snapshot or the guest tools; a batch or typing (`vm.input.text` too)
  stops at its next piece. Commands and transfers already running go on; **Stop** ends them and holds agents the
  same way. The operator CLI is not held. Only the app (and the itest bridge, which counts as it) may take over,
  resume or stop (`uiOnly`), and only the app's connections get the `agent.activity` notification. Agents' synthetic input never passes the app's event
  loop (VZ: straight into the display view; QEMU: over QMP), so it cannot trigger a take over itself.
- **Audit**: every request a non-app client makes of a VM's helper, every refusal, and every clone or delete
  of the VM by the CLI or an agent is one line in the VM's `logs/mcp-audit.jsonl` (synced before the answer;
  typed text and clipboard contents as SHA-256 unless the VM records typed text, a command's input always as
  SHA-256 and size; 10 MB × 5). Listing the library, creating and importing touch no VM and are not recorded.
  It is a record, not tamper-proof.

- **Sign-in** (`vm_sign_in`, off by default per VM): the guest password is entered in the app and kept in the
  login Keychain, in an item whose access list trusts only VMPane and its VM helper (Developer ID builds;
  development builds keep a 0600 file in VMPane's folder instead, never the Keychain). A Linux VM made from a card
  with no password typed gets a generated one (16 characters), kept the same way so the person can have it: the
  inspector's **Copy Password** (any kept password: it is the person's) puts it on this Mac's clipboard only (not
  Universal Clipboard), marked concealed (`org.nspasteboard.ConcealedType`: clipboard managers skip it) and as
  VMPane's (`app.vmpane.guest-password`: VMPane's clipboard sharing with macOS and Windows guests skips it), and
  clears it after a minute. A Linux guest's own SPICE clipboard (Virtualization's) does not know the marks: the
  password reaches that guest's clipboard if its window is in front within the minute; agents cannot read a Linux
  guest's clipboard through VMPane (`vm.clipboard.*` refuses Linux guests), only one already running commands in it
  could. Keeping a made-up password does not let agents sign in: that stays off until the person turns it on. The helper reads it and types it into the guest itself: it is never part of a request, a reply, the audit log (which records only that
  `vm.signIn` was called, with "Record typed text" on too) or a log. It signs in only when the guest's root service
  reports the login screen or a locked session (`session.state`), never on what the signed-in user can fake (a lock
  hint, a session helper going away, a lock-screen look-alike), and only with a password field on the screen; at Run
  commands and Full control the person is asked each time (no answer in a minute is a no). The setting is inside
  the policy's tag. A hostile guest can still show its own lock screen to the helper: what it gets is the guest's
  own password, so use the VM's own password, never the Mac's.
- **Desktop launches** (`vm_exec desktop`) run as the signed-in user like any `as: user` command and stay when the
  agent leaves; the kill switch ends them, with what they started (Windows: a job; Linux and macOS: the process
  group). Programs the guest system starts for them (Store apps, `open`) are out of its reach.

## Threat: the network, and a lost iPhone

The gateway (`VMPaneGateway`, off until the person pairs an iPhone) is the only port VMPane itself opens to the
network. Guests can reach it too, like any device on the Mac's networks.

- **Nobody without a key gets past TLS**: it uses a pre-shared key per iPhone, made at pairing and never sent. A phone
  then proves which one it is with an HMAC of the connection's nonce. Strangers can hold at most 8 connections, 10 s
  each; messages are at most 16 KiB and are not read before the TLS handshake.
- **Pairing** needs the QR code on the Mac's screen (one use, five minutes) and the person's Allow at the Mac, after
  comparing a number both screens show. Someone who photographs the code and connects first shows another number.
- **What an iPhone may do** is `RemoteAction`: see the VMs and their screens, start, suspend, shut down and snapshot
  them, answer an agent's question, take over, stop agents and let them act again. It cannot delete a VM, restore a
  snapshot, run commands, type into a guest, or change settings or an agent's level.
- **Answering for the person**: `vm.agent.answer` is app-only (`uiOnly`), names the question it answers, and the first
  answer counts. The iPhone asks for Face ID or the passcode before it allows (on by default); denying needs none.
- **A lost iPhone**: Settings › iPhone › Remove deletes its key and ends its connection at once.

## Accepted risks (v1)

- **No forward secrecy for iPhones**: Network.framework's pre-shared keys mean TLS 1.2 without an ephemeral exchange.
  Recorded traffic can be read by someone who later gets that iPhone's key.

- **SPICE parsing in the unsandboxed helper.** The SPICE client (spice-glib, C, LGPL) decodes what the
  guest-controlled QEMU sends, inside the helper. Mitigation: QEMU never streams video
  (`streaming-video=off`), no GStreamer plugins are shipped or loaded. Sandboxing the helper is a v2 item.
- **TPM state is not encrypted by VMPane.** The swtpm state (`current/aux/tpm/`, files 0600) is protected
  by FileVault like the disks. A per-VM key in the keychain would turn a lost key (another Mac, a Finder
  copy, an export) into a BitLocker recovery prompt; whoever can copy the bundle can already read the
  disk. swtpm's `--key fd=` is the hook for a later "encrypted VM" option.
- **Port forwards to `0.0.0.0`** expose the guest service on the network, as the user asked; the QEMU
  sandbox allows listening on any local address.
- **Saved RAM state** (`current/state/state.qemu`, snapshots) is a plain file, like the disks.
- **The guest reaches the Mac's loopback services** through slirp's host alias 10.0.2.2 (any service that
  listens on 127.0.0.1, as for every slirp/NAT VM). A later option is slirp's `restrict` mode with only the
  agent's forward.
- **Integration-test hooks** (`VMPANE_TEST_*` environment variables) and `VMPANE_SUPPORT_DIR` work in release
  builds, because the release tier's integration tests run against the notarized app. They are read from the
  process's own environment, which only someone with a shell sets. A different `VMPANE_SUPPORT_DIR` has no
  policy key, so every VM's agent level reads as `off` there. The Windows-install hook reads (and deletes) only
  a private regular file of the user's.
