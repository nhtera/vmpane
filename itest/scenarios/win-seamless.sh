# Seamless mode on a Windows 11 ARM guest (ui.mode seamless): the helper hides the Windows desktop and shows each
# app window in a Mac window of its own. Checks: the agent lists the Start menu's apps and VMPane writes a Mac app
# (stub) for each, in a test folder (VMPANE_SEAMLESS_APPS_DIR), never ~/Applications; launching Notepad shows a
# Mac window titled like it, owned by the helper, at the guest window's size in points; opening it again brings
# that window forward (no second Notepad); closing it leaves the VM
# with no app, and the VM suspends after its idle limit (ui.idleSuspendMinutes 1); started again from that saved
# state, Notepad's window shows within 20 s of the start.
# Needs a signed-in user (the scenario turns on automatic sign-in, as clipboard-windows does) and an agent with the
# windows and apps caps: VMPANE_ITEST_WINDOWS_AGENT=<vmpane-agent.exe>, or a golden built with such an MSI.
# Reading the Mac windows' titles needs Screen Recording permission for the terminal running the tests.
# Sourced by scripts/itest.sh with $APP set. Exit 77 without a Windows ISO, the MSI, or 15 GiB free.

source "$VMPANE_ROOT/itest/lib/common.sh"
IT_SCENARIO=win-seamless

it_agent_exec() { /usr/bin/python3 "$VMPANE_ROOT/itest/lib/agent_exec.py" "$socket" "$@"; }
it_agent_connected() { [[ $(it_rpc "$socket" agent.status | jq -r .connected) == true ]]; }
it_agent_session() { it_rpc "$socket" agent.status 2>/dev/null | jq -e '.connected and .session' >/dev/null; }
it_push() { it_rpc "$socket" agent.file.push "$(jq -n --arg h "$1" --arg g "$2" '{hostPath: $h, guestPath: $g}')" >/dev/null; }
# The helper's on-screen windows whose title has $1: "<width>x<height> <title>" lines.
# The helper and each Windows app's own Mac process (its children) show the windows.
it_vm_pids() { echo "$pid" $(pgrep -P "$pid" -f VMPaneAppHost); }
it_windows() { swift "$VMPANE_ROOT/itest/lib/windows_of.swift" $(it_vm_pids) 2>/dev/null; }
it_mac_windows() { it_windows | grep -F -- "$1"; }
NOTEPAD='Microsoft.WindowsNotepad_8wekyb3d8bbwe!App'

scenario_run() {
    local golden work bundle pid socket status=0 out apps started shown idle_cpu id
    compgen -G "$IT_WINDOWS_EXTRA/*.msi" >/dev/null || { echo "$IT_SCENARIO: no agent MSI (guest-tools/fetch-agent-msi.sh)" >&2; return 77; }
    (($(df -g "$HOME" | awk 'NR == 2 {print $4}') >= 15)) || { echo "$IT_SCENARIO: needs 15 GiB free" >&2; return 77; }
    golden=$(it_golden_windows) || status=$?
    ((status == 0)) || return "$status"
    work=$(mktemp -d /tmp/vp-ws.XXXXXX)
    # Windows' toasts are logged, not posted: Notification Center would ask its question on the Mac's screen.
    export VMPANE_SUPPORT_DIR="$work/s" VMPANE_SEAMLESS_APPS_DIR="$work/apps" VMPANE_NO_USER_NOTIFICATIONS=1 \
        VMPANE_SEAMLESS_SYSTEM_CHECK_S=20
    mkdir -p "$VMPANE_SUPPORT_DIR/VMs"
    bundle="$VMPANE_SUPPORT_DIR/VMs/W.vmpane"
    it_clone_bundle "$golden" "$bundle"
    rm -f "$bundle/.agent"
    jq '.ui.mode = "seamless" | .ui.idleSuspendMinutes = 1 | .agent.autoUpdate = false' "$bundle/config.json" >"$bundle/config.new" &&
        mv "$bundle/config.new" "$bundle/config.json"
    chmod 600 "$bundle/config.json"
    trap 'set +e; [[ -n ${pid:-} ]] && kill -TERM "$pid" 2>/dev/null && it_wait_exit "$pid" 150; rm -rf "$work"; true' RETURN

    pid=$(it_start_helper "$bundle") || return 1
    socket=$(it_socket "$bundle")
    # The helper sized the display to the main screen on virtio-gpu, from the next start: this one boots with it.
    it_wait_for 10 bash -c "jq -e '.qemu.gpu == \"virtio\"' '$bundle/config.json' >/dev/null" ||
        it_fail "seamless mode did not set virtio-gpu" || return 1
    out=$(it_rpc "$socket" vm.start '{"headless": true}') || it_fail "vm.start failed: $out" || return 1
    it_wait_for 180 it_agent_connected || it_fail "the agent did not connect within 180 s" || return 1

    # Automatic sign-in with a known password (IT_WINDOWS_PASSWORD), with the agent under test when one is given.
    it_windows_autologon "$socket" "$work" "${VMPANE_ITEST_WINDOWS_AGENT:-}" ||
        it_fail "no signed-in session helper after turning on automatic sign-in" || return 1
    it_rpc "$socket" agent.status | jq -c '{version, caps}'
    it_rpc "$socket" agent.status | jq -e '.caps | index("windows") and index("apps")' >/dev/null || {
        echo "$IT_SCENARIO: the guest agent has no seamless caps (set VMPANE_ITEST_WINDOWS_AGENT, or a newer agent MSI)" >&2
        return 77
    }

    # The apps, and a Mac app for each in the test folder.
    apps=$(it_rpc "$socket" vm.apps.list) || it_fail "vm.apps.list failed" || return 1
    jq -e --arg id "$NOTEPAD" '.apps | map(.id) | index($id)' <<<"$apps" >/dev/null ||
        it_fail "Notepad is not among the apps: $(jq -c '[.apps[].name]' <<<"$apps")" || return 1
    it_wait_for 120 test -d "$work/apps/Notepad.app" || it_fail "no Mac app for Notepad in $work/apps" || return 1
    echo "$IT_SCENARIO: $(jq '.apps | length' <<<"$apps") apps listed, Mac apps written"

    # Notepad in a Mac window of its own.
    out=$(it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$NOTEPAD" '{id: $id}')" 2>&1) || it_fail "launching Notepad failed: $out" || return 1
    it_wait_for 30 it_mac_windows Notepad >/dev/null ||
        it_fail "no Mac window for Notepad (windows: $(it_windows | tr '\n' ';'))" || return 1
    shown=$(it_mac_windows Notepad | head -1)
    [[ ${shown%% *} =~ ^([0-9]+)x([0-9]+)$ ]] && ((BASH_REMATCH[1] >= 200 && BASH_REMATCH[2] >= 150)) ||
        it_fail "Notepad's Mac window is $shown" || return 1
    echo "$IT_SCENARIO: Notepad shows as a Mac window ($shown)"

    # Opened again (a Dock click on its Mac app): the window comes forward, no second Notepad starts.
    out=$(it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$NOTEPAD" '{id: $id}')") || it_fail "opening Notepad again failed" || return 1
    jq -e '.raised == true' <<<"$out" >/dev/null || it_fail "opening Notepad again did not bring it forward: $out" || return 1
    sleep 3
    (($(it_mac_windows Notepad | wc -l) == 1)) || it_fail "opening Notepad again made another window" || return 1
    echo "$IT_SCENARIO: opened again, Notepad came forward"

    # A toast shown in Windows reaches the helper (logged under its app's id).
    it_push "$VMPANE_ROOT/itest/lib/windows-toast.ps1" 'C:\Users\Public\toast.ps1' || it_fail "push failed" || return 1
    it_agent_exec --user 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\Public\toast.ps1' >/dev/null ||
        it_fail "showing a toast failed" || return 1
    it_wait_for 20 bash -c "/usr/bin/log show --last 1m --predicate 'processID == $pid AND category == \"notifications\"' | grep -q 'Windows notification from .*powershell.exe'" ||
        it_fail "the toast did not reach the helper" || return 1
    echo "$IT_SCENARIO: a Windows toast reached the Mac"

    # The notification area's menu (the helper's status item), read and pressed through Accessibility: choosing
    # Windows Security's icon opens its window as a Mac window.
    it_tray_menu() { osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid) to get name of menu items of menu 1 of menu bar item 1 of menu bar 2" 2>/dev/null; }
    osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid) to perform action \"AXPress\" of menu bar item 1 of menu bar 2" >/dev/null ||
        it_fail "no notification-area menu in the menu bar" || return 1
    it_wait_for 20 bash -c "osascript -e 'tell application \"System Events\" to tell (first process whose unix id is $pid) to get name of menu items of menu 1 of menu bar item 1 of menu bar 2' | grep -q 'Windows Security'" ||
        it_fail "Windows Security is not in the notification-area menu: $(it_tray_menu)" || return 1
    osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid) to perform action \"AXPress\" of (first menu item of menu 1 of menu bar item 1 of menu bar 2 whose name starts with \"Windows Security\")" >/dev/null
    it_wait_for 30 it_mac_windows 'Windows Security' >/dev/null || it_fail "choosing Windows Security's icon opened no window" || return 1
    echo "$IT_SCENARIO: the notification area's menu opened Windows Security"
    it_agent_exec 'taskkill /IM SecHealthUI.exe /F' >/dev/null 2>&1

    # Windows waiting for a restart to finish updates is told on the Mac (logged; asked every 20 s here).
    it_agent_exec 'reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired" /f' >/dev/null ||
        it_fail "marking a restart as pending failed" || return 1
    it_wait_for 60 bash -c "/usr/bin/log show --last 2m --predicate 'processID == $pid AND category == \"notifications\"' | grep -q 'Windows needs the person: Windows needs a restart'" ||
        it_fail "a pending restart was not told" || return 1
    it_agent_exec 'reg delete "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired" /f' >/dev/null
    echo "$IT_SCENARIO: a restart pending for updates was told on the Mac"

    # More kinds of app, each as a Mac window: a Store app (Calculator, in ApplicationFrameHost), Edge (Chromium),
    # File Explorer.
    for wanted in 'Calculator:Calculator' 'Microsoft Edge:Edge' 'File Explorer:File Explorer'; do
        local name=${wanted%%:*} title=${wanted#*:} app
        app=$(jq -r --arg n "$name" '[.apps[] | select(.name == $n)][0].id // empty' <<<"$apps")
        [[ -n $app ]] || it_fail "no app named $name" || return 1
        it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$app" '{id: $id}')" >/dev/null || it_fail "launching $name failed" || return 1
        it_wait_for 60 it_mac_windows "$title" >/dev/null ||
            it_fail "no Mac window for $name (windows: $(it_windows | tr '\n' ';'))" || return 1
        echo "$IT_SCENARIO: $name shows as a Mac window ($(it_mac_windows "$title" | head -1))"
    done
    it_agent_exec 'taskkill /IM CalculatorApp.exe /F & taskkill /IM msedge.exe /F' >/dev/null 2>&1
    it_agent_exec --user 'powershell -NoProfile -Command "(New-Object -ComObject Shell.Application).Windows() | ForEach-Object { $_.Quit() }"' >/dev/null 2>&1

    # Notepad in front again (the apps above closed).
    it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$NOTEPAD" '{id: $id}')" >/dev/null || it_fail "bringing Notepad forward failed" || return 1

    # Each Windows app is a Mac app of its own (its Dock tile and ⌘-Tab entry), named after it; the helper is not one.
    local np
    np=$(pgrep -P "$pid" -f "Notepad.app/Contents/MacOS/VMPaneAppHost" | head -1)
    [[ -n $np ]] || it_fail "Notepad has no Mac process of its own: $(pgrep -P "$pid" -lf VMPaneAppHost | tr '\n' ';')" || return 1
    lsappinfo info -only name "$(lsappinfo find pid="$np")" | grep -q '"Notepad"' ||
        it_fail "Notepad's Mac process is not named Notepad: $(lsappinfo info -only name "$(lsappinfo find pid="$np")")" || return 1
    [[ $(lsappinfo info -only applicationtype "$(lsappinfo find pid="$np")") == *Foreground* ]] ||
        it_fail "Notepad's Mac process is not in the Dock and ⌘-Tab" || return 1
    [[ $(lsappinfo info -only applicationtype "$(lsappinfo find pid="$pid")") != *Foreground* ]] ||
        it_fail "the helper is in the Dock and ⌘-Tab beside the apps" || return 1
    echo "$IT_SCENARIO: Notepad is a Mac app of its own (pid $np), the helper is not in ⌘-Tab"

    # Minimized in Windows: its Mac window leaves the screen (for the Dock); opened again, it comes back.
    it_agent_exec --user 'powershell -NoProfile -Command "(New-Object -ComObject Shell.Application).MinimizeAll()"' >/dev/null
    it_wait_for 15 bash -c "! swift '$VMPANE_ROOT/itest/lib/windows_of.swift' \$(echo $pid \$(pgrep -P $pid -f VMPaneAppHost)) | grep -q Notepad" ||
        it_fail "Notepad's Mac window stayed on screen once minimized in Windows" || return 1
    it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$NOTEPAD" '{id: $id}')" >/dev/null || it_fail "restoring Notepad failed" || return 1
    it_wait_for 15 it_mac_windows Notepad >/dev/null || it_fail "Notepad did not come back from the Dock" || return 1
    echo "$IT_SCENARIO: minimized in Windows, Notepad went to the Dock and came back"

    # A UAC prompt (the secure desktop) shows in "Windows needs you"; Escape (into the guest) answers it.
    it_agent_exec --user --timeout-ms 3000 'powershell -NoProfile -Command "Start-Process cmd -Verb RunAs"' >/dev/null 2>&1 &
    it_wait_for 30 it_mac_windows 'Windows needs you' >/dev/null ||
        it_fail "a UAC prompt did not show Windows needs you (windows: $(it_windows | tr '\n' ';'))" || return 1
    sleep 2
    it_rpc "$socket" vm.input.key '{"usage": 41, "down": true}' >/dev/null && it_rpc "$socket" vm.input.key '{"usage": 41, "down": false}' >/dev/null
    it_wait_for 30 bash -c "! swift '$VMPANE_ROOT/itest/lib/windows_of.swift' $pid | grep -q 'Windows needs you'" ||
        it_fail "Windows needs you stayed after the UAC prompt was answered" || return 1
    wait
    echo "$IT_SCENARIO: a UAC prompt showed in Windows needs you, and went once answered"

    # Locked: Windows needs you shows its lock screen; opening an app signs in first with the kept password. Only for
    # the person: against a signed app the tests are an agent (common.sh it_signed), for whom an app opens no lock.
    if it_signed; then
        echo "$IT_SCENARIO: signing in at the lock screen is not checked on a signed app"
    else
        id=$(it_rpc "$socket" vm.info | jq -r .id | tr '[:upper:]' '[:lower:]')
        install -d -m 0700 "$VMPANE_SUPPORT_DIR/sign-in"
        (umask 077 && printf '%s' "$IT_WINDOWS_PASSWORD" >"$VMPANE_SUPPORT_DIR/sign-in/$id")
        it_agent_exec --user 'rundll32.exe user32.dll,LockWorkStation' >/dev/null
        it_wait_for 30 it_mac_windows 'Windows needs you' >/dev/null || it_fail "the lock screen did not show Windows needs you" || return 1
        out=$(it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$NOTEPAD" '{id: $id}')" 2>&1) || it_fail "opening Notepad while locked failed: $out" || return 1
        it_wait_for 30 bash -c "! swift '$VMPANE_ROOT/itest/lib/windows_of.swift' $pid | grep -q 'Windows needs you'" ||
            it_fail "still locked after opening an app (signing in with the kept password)" || return 1
        it_wait_for 30 it_mac_windows Notepad >/dev/null || it_fail "no Notepad after signing in" || return 1
        echo "$IT_SCENARIO: locked, opening Notepad signed in with the kept password"
    fi

    # No app open: the VM suspends after its idle limit (1 minute, checked every few seconds).
    it_agent_exec 'taskkill /IM notepad.exe /F' >/dev/null 2>&1
    it_wait_for 20 bash -c "! swift '$VMPANE_ROOT/itest/lib/windows_of.swift' \$(echo $pid \$(pgrep -P $pid -f VMPaneAppHost)) | grep -q Notepad" ||
        it_fail "Notepad's Mac window stayed after Notepad quit" || return 1
    it_wait_for 120 bash -c "/usr/bin/python3 '$VMPANE_ROOT/itest/lib/rpc.py' '$socket' vm.info | jq -e .suspended >/dev/null" ||
        it_fail "the VM did not suspend with no app open: $(it_rpc "$socket" vm.info | jq -c '{state, suspended}')" || return 1
    echo "$IT_SCENARIO: with no app open the VM suspended"
    # Suspended, only the helper is left: its CPU over 30 s once the suspend settled (percent of one core).
    sleep 10
    idle_cpu=$(/usr/bin/python3 - "$pid" <<'EOF'
import subprocess, sys, time
def cpu_seconds(pid):
    out = subprocess.run(["ps", "-o", "time=", "-p", pid], capture_output=True, text=True).stdout.strip()
    return sum(float(v) * 60 ** i for i, v in enumerate(reversed(out.split(":"))))
before, start = cpu_seconds(sys.argv[1]), time.time()
time.sleep(30)
print(round((cpu_seconds(sys.argv[1]) - before) / (time.time() - start) * 100, 1))
EOF
)
    echo "$IT_SCENARIO: suspended, the helper uses ${idle_cpu}% of a core"
    /usr/bin/python3 -c "import sys; sys.exit(0 if $idle_cpu <= 2 else 1)" ||
        it_fail "the helper uses ${idle_cpu}% of a core with the VM suspended (at most 2)" || return 1

    # Back from the saved state: the agent reconnects at once, and Notepad shows soon after the start.
    started=$SECONDS
    out=$(it_rpc "$socket" vm.start '{"headless": true}') || it_fail "start after the suspend failed: $out" || return 1
    out=$(it_rpc "$socket" vm.apps.launch "$(jq -n --arg id "$NOTEPAD" '{id: $id}')") || it_fail "launching after resume failed: $out" || return 1
    it_wait_for 30 it_mac_windows Notepad >/dev/null || it_fail "no Notepad window after the resume" || return 1
    ((SECONDS - started <= 20)) || it_fail "suspended to Notepad's window took $((SECONDS - started)) s (at most 20)" || return 1
    echo "$IT_SCENARIO: suspended to Notepad's window in $((SECONDS - started)) s"
    # For the perf baseline (itest/perf-baseline.json); the plan's targets: under 6 s, an idle helper near 0 %.
    [[ -n ${IT_METRICS_FILE:-} ]] && jq -n --argjson r "$((SECONDS - started))" --argjson c "$idle_cpu" \
        '{seamlessResumeToWindowS: $r, seamlessIdleCPU: $c}' >"$IT_METRICS_FILE"

    it_rpc "$socket" vm.stop '{"mode": "force"}' >/dev/null
    it_rpc "$socket" helper.shutdown >/dev/null
    it_wait_exit "$pid" 30 || true
    pid=
    return 0
}
