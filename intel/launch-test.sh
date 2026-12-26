#!/bin/bash
# launch-test.sh — launch the built Compositor.app on this Intel Mac and gather evidence that it runs.
#
# Usage:
#   ./launch-test.sh /path/to/Compositor.app [observation-seconds]
#
# What it does:
#   * quits any running Compositor, snapshots crash reports
#   * launches with `open -na` (LaunchServices launch, exactly like the user) plus
#     -SUEnableAutomaticChecks NO -ApplePersistenceIgnoreState YES so Sparkle cannot offer the arm64 update
#   * waits, then checks the process is alive, the app registered with LaunchServices, its sandbox container exists,
#     and its window exists (via tools/gui-probe, which uses CGWindowListCopyWindowInfo)
#   * tries `screencapture` and, if screen-recording permission is unavailable, records the exact error
#   * tries AppleScript/System Events: activate, ⌘N new canvas, and a drag on the canvas (paint stroke). If
#     Automation/Accessibility permission is unavailable, records the exact error and prints manual steps
#   * checks for new crash reports (Compositor*.ips) and attempts `log show` for the process
#   * optionally keeps the app running (KEEP=1)
#
# Exit status: 0 = launched and stayed alive, no new crash reports; 1 = failed to launch / crashed / died.
# Logs to logs/launch-test-<timestamp>.log, screenshots to screenshots/, probe output to logs/.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="${1:-}"
DURATION="${2:-20}"
if [[ -z "$APP" ]]; then
    echo "usage: $0 /path/to/Compositor.app [observation-seconds]" >&2
    exit 2
fi
APP="${APP%/}"
# open -a needs an absolute path; a relative one is interpreted as an application name.
if [[ "$APP" != /* ]]; then
    APP="$(cd "$(dirname "$APP")" 2>/dev/null && pwd)/$(basename "$APP")"
fi

LOG_DIR="$SELF_DIR/logs"
SHOT_DIR="$SELF_DIR/screenshots"
TOOL_DIR="$SELF_DIR/tools"
mkdir -p "$LOG_DIR" "$SHOT_DIR" "$TOOL_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$LOG_DIR/launch-test-$STAMP.log"
: > "$LOG" 2>/dev/null || LOG=/dev/null
# The harness sandbox blocks process substitution (/dev/fd/...), so tee runs in a plain pipeline
# around main(): the log file is written and the console still shows progress.
main() {

FAILED=0
WARNED=0
SECTION_RESULTS=()

pass()  { echo "  PASS  $*"; }
fail()  { echo "  FAIL  $*"; FAILED=$((FAILED + 1)); }
warn()  { echo "  WARN  $*"; WARNED=$((WARNED + 1)); }
info()  { echo "        $*"; }
section() { echo; echo "=== $* ==="; }

if [[ ! -d "$APP" ]]; then
    echo "FAIL: app not found: $APP" >&2
    exit 1
fi
PLIST="$APP/Contents/Info.plist"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$PLIST" 2>/dev/null || echo com.wonderassembly.compositor)"
EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null || echo Compositor)"
BIN="$APP/Contents/MacOS/$EXEC_NAME"
CRASH_DIR="$HOME/Library/Logs/DiagnosticReports"
CONTAINER_DIR="$HOME/Library/Containers/$BUNDLE_ID"

echo "launch-test.sh  $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "App:        $APP"
echo "Bundle id:  $BUNDLE_ID"
echo "Executable: $EXEC_NAME"
echo "Host:       $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion)) $(uname -m)"
echo "Duration:   ${DURATION}s"
echo "Log:        $LOG"

# --------------------------------------------------------------- tool build
section "0. Environment and helper tools"
sw_vers | sed 's/^/        /'
system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Chipset Model|Metal Support|VRAM' | sed 's/^/        /' || true

build_probe() {
    local name="$1"; shift
    local src="$TOOL_DIR/$name.swift" out="$TOOL_DIR/$name"
    if [[ ! -f "$src" ]]; then
        warn "missing probe source $src"
        return 1
    fi
    if [[ -x "$out" && "$out" -nt "$src" ]]; then
        return 0
    fi
    local cache="$TOOL_DIR/.module-cache"
    mkdir -p "$cache"
    if xcrun swiftc -O -module-cache-path "$cache" \
            -Xcc "-fmodules-cache-path=$cache/clang" \
            -o "$out" "$src" "$@" >>"$LOG_DIR/probe-build-$STAMP.log" 2>&1; then
        info "built $name"
        return 0
    else
        warn "could not build $name (see logs/probe-build-$STAMP.log)"
        tail -5 "$LOG_DIR/probe-build-$STAMP.log" | sed 's/^/        /'
        return 1
    fi
}
build_probe metal-probe -framework Metal -framework Foundation
build_probe gui-probe -framework AppKit -framework CoreGraphics -framework Foundation

# ------------------------------------------------------------- pre-launch
section "1. Quit any running instance and snapshot crash reports"
if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
    info "Compositor already running (pid $(pgrep -x "$EXEC_NAME" | tr '\n' ' ')); asking it to quit"
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do pgrep -x "$EXEC_NAME" >/dev/null 2>&1 || break; sleep 0.5; done
    if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
        pkill -x "$EXEC_NAME" 2>/dev/null || true
        sleep 1
    fi
fi
if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
    fail "could not quit an existing Compositor instance"
else
    pass "no Compositor instance running before the test"
fi

mkdir -p "$LOG_DIR"
BEFORE_CRASH_LIST="$LOG_DIR/crashes-before-$STAMP.txt"
ls -1 "$CRASH_DIR" 2>/dev/null | grep -E "^${EXEC_NAME}.*\.(ips|crash)$" >"$BEFORE_CRASH_LIST" || true
info "existing Compositor crash reports: $(wc -l <"$BEFORE_CRASH_LIST" | tr -d ' ')"
LAUNCH_EPOCH="$(date +%s)"

# ---------------------------------------------------------------- launch
section "2. Launch"
info "open -na \"$APP\" --args -SUEnableAutomaticChecks NO -ApplePersistenceIgnoreState YES"
if open -na "$APP" --args -SUEnableAutomaticChecks NO -ApplePersistenceIgnoreState YES 2>>"$LOG"; then
    info "open returned success"
else
    warn "open returned non-zero; will still wait for the process"
fi
PID=""
for _ in $(seq 1 60); do
    PID="$(pgrep -x "$EXEC_NAME" 2>/dev/null | head -1)"
    [[ -n "$PID" ]] && break
    sleep 0.5
done
if [[ -z "$PID" ]]; then
    fail "Compositor did not start within 30 seconds"
    echo "        Recent crash reports:"
    find "$CRASH_DIR" -maxdepth 2 -name "${EXEC_NAME}*.ips" -newermt "@$LAUNCH_EPOCH" 2>/dev/null | sed 's/^/          /' || true
    echo; echo "RESULT: FAIL (did not launch)"; exit 1
fi
pass "Compositor process started (pid $PID)"
info "waiting ${DURATION}s, watching for early exits..."
DIED=0
for _ in $(seq 1 "$DURATION"); do
    if ! kill -0 "$PID" 2>/dev/null; then DIED=1; break; fi
    sleep 1
done
if [[ $DIED -eq 1 ]]; then
    fail "Compositor exited during the observation window"
    echo "        crash reports written for this launch:"
    NEW_EARLY="$(find "$CRASH_DIR" -maxdepth 1 -name "${EXEC_NAME}*.ips" -newermt "@$LAUNCH_EPOCH" 2>/dev/null)"
    if [[ -n "$NEW_EARLY" ]]; then
        while IFS= read -r c; do
            echo "          $c"
            python3 - "$c" <<'PYEOF' 2>/dev/null | sed 's/^/            /'
import json, sys
raw = open(sys.argv[1], errors='replace').read()
body = raw.split('\n', 1)[1] if '\n' in raw else raw
try:
    data = json.loads(body)
except Exception:
    print('(could not parse the .ips report)')
    raise SystemExit
print('procName:', data.get('procName'), 'pid:', data.get('pid'), 'captureTime:', data.get('captureTime'))
term = data.get('termination') or {}
print('termination:', term.get('namespace'), term.get('indicator'), '|', ' ; '.join(term.get('reasons', [])[:3]))
exc = data.get('exception') or {}
print('exception:', exc.get('type'), exc.get('signal'))
PYEOF
        done <<<"$NEW_EARLY"
    else
        echo "          (none yet — dyld/code-signing kills may be reported a few seconds later)"
    fi
else
    pass "Compositor stayed alive for ${DURATION}s"
fi

# ------------------------------------------------------- process evidence
section "3. Process, LaunchServices and window evidence"
if kill -0 "$PID" 2>/dev/null; then
    lsappinfo list 2>/dev/null | grep -B2 -A8 "$BUNDLE_ID" | head -40 | sed 's/^/        /' || true
    info "window listing (gui-probe):"
    if [[ -x "$TOOL_DIR/gui-probe" ]]; then
        "$TOOL_DIR/gui-probe" "$PID" 2>&1 | sed 's/^/        /' || warn "gui-probe failed"
        "$TOOL_DIR/gui-probe" --capture "$PID" "$SHOT_DIR/window-probe-$STAMP.png" 2>&1 | sed 's/^/        /' || true
    else
        warn "gui-probe not available"
    fi
    if [[ -d "$CONTAINER_DIR" ]]; then
        pass "sandbox container created: $CONTAINER_DIR"
        ls -ld "$CONTAINER_DIR" | sed 's/^/        /'
    else
        warn "sandbox container not found: $CONTAINER_DIR"
    fi
else
    warn "process already gone; skipping window evidence"
fi

# ------------------------------------------------------------ screenshots
section "4. Screenshots"
if kill -0 "$PID" 2>/dev/null; then
    SHOT="$SHOT_DIR/launch-$STAMP.png"
    if screencapture -x "$SHOT" >>"$LOG" 2>&1 && [[ -s "$SHOT" ]]; then
        pass "screencapture wrote $(basename "$SHOT") ($(stat -f%z "$SHOT") bytes)"
    else
        warn "screencapture unavailable in this shell:"
        # the exact error was appended to the log; repeat it on the console
        tail -3 "$LOG" | sed 's/^/        /'
        info "the harness shell has no Screen Recording permission; gui-probe may still capture the app's own window"
    fi
    # A second screenshot after the app settles.
    sleep 2
    SHOT2="$SHOT_DIR/launch-${STAMP}-settled.png"
    screencapture -x "$SHOT2" >>"$LOG" 2>&1 || true
    [[ -s "$SHOT2" ]] && info "second screenshot: $(basename "$SHOT2")"
else
    warn "process gone; no screenshot attempted"
fi

# ------------------------------------------------------------- UI scripting
section "5. UI scripting smoke test (new canvas + paint stroke)"
MANUAL=0
if [[ "${LAUNCH_TEST_SKIP_UI:-0}" == "1" ]]; then
    info "LAUNCH_TEST_SKIP_UI=1: skipping AppleScript/System Events automation (unattended run; avoids TCC prompt hangs)"
    MANUAL=1
elif ! kill -0 "$PID" 2>/dev/null; then
    warn "process gone; UI automation skipped"
elif ! command -v osascript >/dev/null; then
    warn "osascript missing"
    MANUAL=1
else
    if osascript -e "tell application id \"$BUNDLE_ID\" to activate" >>"$LOG" 2>&1; then
        pass "AppleScript can control the app (activate succeeded)"
        ACTIVATE=1
    else
        warn "AppleScript activate failed; Automation permission likely missing for this shell:"
        tail -2 "$LOG" | sed 's/^/        /'
        ACTIVATE=0
    fi
    WIN_JSON="$(osascript -e "tell application \"System Events\" to tell process \"$EXEC_NAME\" to get {position, size} of window 1" 2>>"$LOG" || true)"
    if [[ -n "$WIN_JSON" ]]; then
        pass "System Events can read the window: $WIN_JSON"
        AX_OK=1
    else
        warn "System Events cannot see the window (Accessibility permission likely missing):"
        tail -2 "$LOG" | sed 's/^/        /'
        AX_OK=0
    fi

    if [[ $AX_OK -eq 1 ]]; then
        info "sending ⌘N (New Canvas)"
        osascript -e "tell application \"System Events\" to keystroke \"n\" using command down" >>"$LOG" 2>&1 || warn "⌘N keystroke failed"
        sleep 2
        screencapture -x "$SHOT_DIR/new-canvas-$STAMP.png" >>"$LOG" 2>&1 || true
        [[ -s "$SHOT_DIR/new-canvas-$STAMP.png" ]] && info "screenshot after new canvas saved"
        # Paint a stroke: drag across the middle of the window with the brush (B shortcut), using gui-probe's
        # CGEvent drag helper if it has Accessibility permission.
        osascript -e "tell application \"System Events\" to keystroke \"b\"" >>"$LOG" 2>&1 || true
        if [[ -x "$TOOL_DIR/gui-probe" ]]; then
            "$TOOL_DIR/gui-probe" --drag-window "$PID" 2>&1 | sed 's/^/        /' || warn "scripted paint stroke failed"
        fi
        sleep 1
        screencapture -x "$SHOT_DIR/painted-$STAMP.png" >>"$LOG" 2>&1 || true
        [[ -s "$SHOT_DIR/painted-$STAMP.png" ]] && info "screenshot after paint stroke saved"
    else
        MANUAL=1
    fi
fi

if [[ $MANUAL -eq 1 ]]; then
    echo "        Manual steps to prove rendering (run on the console):"
    echo "          1. open \"$APP\""
    echo "          2. press ⌘N (or File ▸ New) — the canvas appears"
    echo "          3. pick the Brush tool (B) and drag one stroke across the canvas"
    echo "          4. the stroke must appear immediately; Activity Monitor shows Compositor using GPU"
    echo "          5. optionally open an image (⌘O) and pan/zoom it"
    echo "          6. take a screenshot with ⌘⇧4 and keep it next to verification.md"
fi

# ----------------------------------------------------------- crash reports
section "6. Crash reports after launch"
NEW_CRASHES="$(comm -13 "$BEFORE_CRASH_LIST" <(ls -1 "$CRASH_DIR" 2>/dev/null | grep -E "^${EXEC_NAME}.*\.(ips|crash)$" | sort) 2>/dev/null || true)"
RETIRED_DIR="$CRASH_DIR/Retired"
if [[ -n "$NEW_CRASHES" ]]; then
    fail "new crash report(s):"
    while IFS= read -r c; do
        echo "        $CRASH_DIR/$c"
        head -c 4000 "$CRASH_DIR/$c" 2>/dev/null | grep -E '"exception"|"termination"|"signal"|"reason"|"procName"|"timestamp"' | head -10 | sed 's/^/          /'
    done <<<"$NEW_CRASHES"
elif ls "$CRASH_DIR"/*.ips >/dev/null 2>&1; then
    pass "no new Compositor crash report"
else
    pass "no new Compositor crash report (report directory empty)"
fi
# Retired reports are rotated crash reports; mention any from this session.
find "$RETIRED_DIR" -maxdepth 1 -name "${EXEC_NAME}*.ips" -newermt "@$LAUNCH_EPOCH" 2>/dev/null | sed 's/^/        retired crash report: /' || true

# -------------------------------------------------------------------- logs
section "7. Unified log"
LOG_SHOW_OUT="$LOG_DIR/log-show-Compositor-$STAMP.txt"
if log show --last 5m --predicate 'process == "Compositor"' --style compact >"$LOG_SHOW_OUT" 2>"$LOG_DIR/log-show-error-$STAMP.txt"; then
    LINES="$(wc -l <"$LOG_SHOW_OUT" | tr -d ' ')"
    pass "log show produced $LINES line(s) for Compositor"
    grep -iE 'error|fault|metal|gpu|crash|sparkle|updater' "$LOG_SHOW_OUT" | head -30 | sed 's/^/        /' || true
    if grep -qiE 'MTL|metal' "$LOG_SHOW_OUT"; then
        info "Metal-related log lines above (see file)."
    fi
else
    warn "log show unavailable in this shell:"
    sed 's/^/        /' "$LOG_DIR/log-show-error-$STAMP.txt" 2>/dev/null | head -3
    info "Unified-log evidence will be documented as a manual step; crash reports and tests remain available."
fi
# The app's sandbox logs, if it wrote any files of its own.
find "$CONTAINER_DIR/Data/Library/Logs" -maxdepth 3 -type f 2>/dev/null | head -5 | sed 's/^/        app log: /' || true

# --------------------------------------------------------------- Metal probe
section "8. Metal probe on this GPU (independent of the app)"
if [[ -x "$TOOL_DIR/metal-probe" ]]; then
    if "$TOOL_DIR/metal-probe" >"$LOG_DIR/metal-probe-$STAMP.txt" 2>&1; then
        pass "Metal probe rendered offscreen on the AMD GPU"
        tail -8 "$LOG_DIR/metal-probe-$STAMP.txt" | sed 's/^/        /'
    else
        fail "Metal probe failed:"
        tail -10 "$LOG_DIR/metal-probe-$STAMP.txt" | sed 's/^/        /'
    fi
else
    warn "metal-probe not available"
fi

# ---------------------------------------------------------------- wrap up
section "9. Summary"
if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    info "Compositor is still running (pid $PID)."
fi
[[ "${KEEP:-0}" == "1" ]] || { pkill -x "$EXEC_NAME" 2>/dev/null || true; info "app closed after the test (set KEEP=1 to leave it open)"; }

echo "  failures: $FAILED   warnings: $WARNED"
echo "  log: $LOG"
echo "  screenshots: $SHOT_DIR"
if [[ $FAILED -eq 0 ]]; then
    echo "  RESULT: PASS — the app launched, stayed alive, and produced no crash report."
    exit 0
else
    echo "  RESULT: FAIL — see FAIL lines above."
    exit 1
fi
}

main 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
