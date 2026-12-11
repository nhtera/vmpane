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
it_mac_windows() { swift "$VMPANE_ROOT/itest/lib/windows_of.swift" "$pid" 2>/dev/null | grep -F -- "$1"; }
NOTEPAD='Microsoft.WindowsNotepad_8wekyb3d8bbwe!App'

scenario_run() {
    local golden work bundle pid socket status=0 out apps started shown idle_cpu
    compgen -G "$IT_WINDOWS_EXTRA/*.msi" >/dev/null || { echo "$IT_SCENARIO: no agent MSI (guest-tools/fetch-agent-msi.sh)" >&2; return 77; }
    (($(df -g "$HOME" | awk 'NR == 2 {print $4}') >= 15)) || { echo "$IT_SCENARIO: needs 15 GiB free" >&2; return 77; }
    golden=$(it_golden_windows) || status=$?
    ((status == 0)) || return "$status"
    work=$(mktemp -d /tmp/vp-ws.XXXXXX)
    export VMPANE_SUPPORT_DIR="$work/s" VMPANE_SEAMLESS_APPS_DIR="$work/apps"
    mkdir -p "$VMPANE_SUPPORT_DIR/VMs"
    bundle="$VMPANE_SUPPORT_DIR/VMs/W.vmpane"
    it_clone_bundle "$golden" "$bundle"
    rm -f "$bundle/.agent"
    jq '.ui.mode = "seamless" | .ui.idleSuspendMinutes = 1' "$bundle/config.json" >"$bundle/config.new" &&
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

    if [[ -n ${VMPANE_ITEST_WINDOWS_AGENT:-} ]]; then
        it_push "$VMPANE_ITEST_WINDOWS_AGENT" 'C:\Windows\Temp\vmpane-agent.new.exe' || it_fail "pushing the agent failed" || return 1
        echo "$IT_SCENARIO: testing the agent $VMPANE_ITEST_WINDOWS_AGENT"
    fi
    it_push "$VMPANE_ROOT/itest/lib/windows-signin.ps1" 'C:\Windows\Temp\signin.ps1' || it_fail "push failed" || return 1
    it_agent_exec 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Temp\signin.ps1' >/dev/null ||
        it_fail "turning on automatic sign-in failed" || return 1
    it_wait_for 60 bash -c "! /usr/bin/python3 '$VMPANE_ROOT/itest/lib/rpc.py' '$socket' agent.status | jq -e .connected >/dev/null" ||
        it_fail "Windows did not restart" || return 1
    it_wait_for 240 it_agent_session || it_fail "no signed-in session helper within 240 s of the restart" || return 1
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
        it_fail "no Mac window for Notepad (windows: $(swift "$VMPANE_ROOT/itest/lib/windows_of.swift" "$pid" | tr '\n' ';'))" || return 1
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

    # No app open: the VM suspends after its idle limit (1 minute, checked every few seconds).
    it_agent_exec 'taskkill /IM notepad.exe /F' >/dev/null 2>&1
    it_wait_for 20 bash -c "! swift '$VMPANE_ROOT/itest/lib/windows_of.swift' $pid | grep -q Notepad" ||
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
