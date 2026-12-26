#!/bin/bash
# package.sh — turn a verified .app into distributable artifacts (DMG + ZIP + checksums).
#
# Usage:
#   ./package.sh /path/to/Compositor.app [output-dir]
#
# What it does:
#   * stages a folder holding Compositor.app and an "Applications" symlink
#   * builds a UDZO .dmg with create-dmg if installed (brew install create-dmg), otherwise hdiutil
#   * also builds a .zip fallback with ditto -c -k --keepParent
#   * verifies the DMG (checksum + read-only mount + app/arch/plist checks) and the ZIP listing
#   * writes SHA256SUMS.txt and an INSTALL-Intel.txt with the unsigned-build install steps
#
# The app passed in should already be the prepared copy (prepare-app.sh: re-signed ad-hoc, fork Sparkle feed kept).
# Output: dist/Compositor-<version>-x86_64.dmg, dist/Compositor-<version>-x86_64.zip, dist/SHA256SUMS.txt.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
EXPECTED_FEED="https://raw.githubusercontent.com/Xiao4/Compositor-intel/intel-local/intel/appcast.xml"
EXPECTED_PUBLIC_KEY="hVwZS4R16kr5jnk+8hp9rwQi4QN5Z8wRAVZI6SYaRGk="
APP="${1:-}"
DIST="${2:-$SELF_DIR/dist}"
if [[ -z "$APP" ]]; then
    echo "usage: $0 /path/to/Compositor.app [output-dir]" >&2
    exit 2
fi
APP="${APP%/}"
if [[ ! -d "$APP" ]]; then
    echo "FAIL: app not found: $APP" >&2
    exit 1
fi
mkdir -p "$DIST" "$SELF_DIR/logs" "$SELF_DIR/staging"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$SELF_DIR/logs/package-$STAMP.log"
: > "$LOG" 2>/dev/null || LOG=/dev/null
# The harness sandbox blocks process substitution (/dev/fd/...), so tee runs in a plain pipeline
# around main(): the log file is written and the console still shows progress.
main() {

FAILED=0
WARNED=0
pass() { echo "  PASS  $*"; }
fail() { echo "  FAIL  $*"; FAILED=$((FAILED + 1)); }
warn() { echo "  WARN  $*"; WARNED=$((WARNED + 1)); }
info() { echo "        $*"; }
section() { echo; echo "=== $* ==="; }

PLIST="$APP/Contents/Info.plist"
EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null || echo Compositor)"
BIN="$APP/Contents/MacOS/$EXEC_NAME"
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST" 2>/dev/null || echo 1.6.6)"
BUILD_VERSION="$(plutil -extract CFBundleVersion raw -o - "$PLIST" 2>/dev/null || echo 0)"
ARCHS="$(lipo -archs "$BIN" 2>/dev/null || echo unknown)"
NAME="Compositor-$VERSION-x86_64"
DMG="$DIST/$NAME.dmg"
ZIP="$DIST/$NAME.zip"

echo "package.sh  $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "App:     $APP"
echo "Version: $VERSION ($BUILD_VERSION), binary archs: $ARCHS"
echo "Output:  $DIST"
echo "Log:     $LOG"

section "1. Sanity-check the app before packaging"
if [[ "$ARCHS" == *x86_64* ]]; then
    pass "app binary has an x86_64 slice ($ARCHS)"
else
    fail "app binary is not x86_64 ($ARCHS) — refusing to package a non-Intel build as x86_64"
fi
if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    pass "code signature verifies"
else
    fail "code signature does not verify; run prepare-distributable.sh first"
fi
SU_FEED="$(plutil -extract SUFeedURL raw -o - "$PLIST" 2>/dev/null || true)"
SU_AUTO="$(plutil -extract SUEnableAutomaticChecks raw -o - "$PLIST" 2>/dev/null || true)"
SU_KEY="$(plutil -extract SUPublicEDKey raw -o - "$PLIST" 2>/dev/null || true)"
if [[ "$SU_FEED" == "$EXPECTED_FEED" && "$SU_AUTO" == "true" && "$SU_KEY" == "$EXPECTED_PUBLIC_KEY" ]]; then
    pass "Sparkle auto-update points at the fork's Intel feed with the fork's public key"
else
    fail "Sparkle is not configured for this fork's feed (SUFeedURL=${SU_FEED:-none}, auto=${SU_AUTO:-unset}); run intel/build.sh then intel/prepare-app.sh"
fi
if [[ $FAILED -gt 0 ]]; then
    echo; echo "RESULT: FAIL — not packaging."; exit 1
fi

section "2. Stage the DMG folder (app + /Applications symlink)"
STAGE="$SELF_DIR/staging/dmg"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Compositor.app" || fail "ditto copy failed"
ln -sfn /Applications "$STAGE/Applications"
pass "staged: $STAGE/Compositor.app and Applications -> /Applications"
ls -la "$STAGE" | sed 's/^/        /'

section "3. Build the DMG"
rm -f "$DMG"
DMG_BLOCKED=0
if command -v create-dmg >/dev/null 2>&1; then
    info "create-dmg is installed; using it"
    BACKGROUND=()
    if [[ -f "$ROOT/scripts/dmg/dmg-bg.jpg" ]]; then
        BACKGROUND=(--background "$ROOT/scripts/dmg/dmg-bg.jpg")
    fi
    create-dmg \
        --volname "Compositor $VERSION" \
        --window-pos 200 120 --window-size 600 380 \
        --icon-size 128 --text-size 13 \
        --icon "Compositor.app" 160 180 --hide-extension "Compositor.app" \
        --app-drop-link 440 180 \
        "${BACKGROUND[@]}" \
        "$DMG" "$STAGE" >>"$LOG" 2>&1
    RC=$?
else
    info "create-dmg not installed (brew install create-dmg); using hdiutil"
    HDI_OUT="$(hdiutil create -volname "Compositor $VERSION" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" 2>&1)"
    RC=$?
    echo "$HDI_OUT" >>"$LOG"
    if [[ $RC -ne 0 ]] && grep -qE 'Operation not permitted|不被允许|not permitted' <<<"$HDI_OUT"; then
        # The harness shell runs under a sandbox that denies hdiutil's DiskImages service; a DMG cannot be created
        # here. The ZIP below still ships, and the command for a normal Terminal is printed at the end.
        DMG_BLOCKED=1
        warn "hdiutil create denied by this shell's sandbox (see $LOG)"
    fi
fi
if [[ -f "$DMG" ]]; then
    pass "DMG written: $DMG ($(stat -f%z "$DMG") bytes)"
elif [[ $DMG_BLOCKED -eq 1 ]]; then
    warn "no DMG produced in this sandboxed shell (hdiutil create is denied here)."
    info "From a normal Terminal.app, run: ./package.sh \"$APP\""
    info "to get the DMG once hdiutil is allowed to talk to the DiskImages service."
else
    fail "DMG creation failed (rc=${RC:-?}); see $LOG"
fi

section "4. Build the ZIP fallback"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP" >>"$LOG" 2>&1
if [[ -f "$ZIP" ]]; then
    pass "ZIP written: $ZIP ($(stat -f%z "$ZIP") bytes)"
else
    fail "no ZIP produced"
fi

section "5. Verify the artifacts"
if [[ -f "$DMG" ]]; then
    hdiutil verify "$DMG" >>"$LOG" 2>&1 && pass "hdiutil verify: DMG checksum is valid" || fail "hdiutil verify failed"
    MOUNT_POINT="$SELF_DIR/staging/mount"
    rm -rf "$MOUNT_POINT"; mkdir -p "$MOUNT_POINT"
    if hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MOUNT_POINT" >>"$LOG" 2>&1; then
        if [[ -d "$MOUNT_POINT/Compositor.app" ]]; then
            pass "DMG mounts and contains Compositor.app"
            lipo -archs "$MOUNT_POINT/Compositor.app/Contents/MacOS/$EXEC_NAME" 2>/dev/null | sed 's/^/        mounted app archs: /'
            [[ -L "$MOUNT_POINT/Applications" ]] && pass "DMG has the Applications symlink" || fail "DMG is missing the Applications symlink"
            plutil -extract CFBundleShortVersionString raw -o - "$MOUNT_POINT/Compositor.app/Contents/Info.plist" 2>/dev/null | sed 's/^/        mounted app version: /'
        else
            fail "mounted DMG does not contain Compositor.app"
        fi
        hdiutil detach "$MOUNT_POINT" >>"$LOG" 2>&1 || true
    else
        fail "could not mount the DMG for verification"
    fi
fi
if [[ -f "$ZIP" ]]; then
    # Capture the listing first: `unzip -l | grep -q` under `set -o pipefail` fails with SIGPIPE (141) even when
    # the pattern matches, because grep exits before unzip finishes.
    ZIP_LISTING="$(unzip -l "$ZIP" 2>/dev/null)"
    if grep -q "Compositor.app/Contents/MacOS/$EXEC_NAME" <<<"$ZIP_LISTING"; then
        pass "ZIP contains Compositor.app/Contents/MacOS/$EXEC_NAME"
    else
        fail "ZIP does not contain the app executable"
    fi
    ZIP_TEST="$SELF_DIR/staging/zip-verify"
    rm -rf "$ZIP_TEST"; mkdir -p "$ZIP_TEST"
    if ditto -x -k "$ZIP" "$ZIP_TEST" >/dev/null 2>&1 &&
       [[ -f "$ZIP_TEST/Compositor.app/Contents/MacOS/$EXEC_NAME" ]]; then
        pass "ZIP extracts and contains the executable"
        lipo -archs "$ZIP_TEST/Compositor.app/Contents/MacOS/$EXEC_NAME" 2>/dev/null | sed 's/^/        extracted app archs: /'
        if codesign --verify --deep --strict "$ZIP_TEST/Compositor.app" >/dev/null 2>&1; then
            pass "extracted app signature verifies"
        else
            warn "extracted app signature does not verify"
        fi
        rm -rf "$ZIP_TEST"
    else
        fail "ZIP does not extract to a usable Compositor.app"
    fi
fi

section "6. Checksums and install notes"
INSTALL="$DIST/INSTALL-Intel.txt"
cat >"$INSTALL" <<EOF
Compositor $VERSION ($BUILD_VERSION) — unofficial x86_64 build for Intel Macs
Built from robbietilton/Compositor $VERSION with the Intel patches. Ad-hoc signed, sandboxed, not notarized.

Install
  1. Open $NAME.dmg (or unzip $NAME.zip).
  2. Drag Compositor to Applications.
  3. If macOS refuses the first launch ("cannot be opened because the developer cannot be verified"
     or "is damaged"), right-click (Control-click) Compositor.app -> Open -> Open, or clear the download quarantine:
         xattr -dr com.apple.quarantine "/Applications/Compositor.app"
  4. Later versions install through Compositor's own "Check for Updates…" (Sparkle) from this fork's
     x86_64-only update feed. They are EdDSA-signed; keep the app in /Applications for updates.

Notes
  * x86_64 only; it does not run on Apple silicon. Requires macOS 26.0 or newer.
  * Unofficial community build; upstream supports Apple silicon only. Report issues at
    https://github.com/Xiao4/Compositor-intel/issues
  * Known limitations: no Neural Engine (DepthMini/Vision are slower on Intel), very large canvases
    (> 16 MP or > 16384 px per side) use the CPU path, discrete-GPU copies are slower than unified memory.
  * Update feed: $EXPECTED_FEED
EOF
cp "$INSTALL" "$DIST/README.txt" 2>/dev/null || true
pass "install notes: $INSTALL"

CHECKSUM_FILES=()
[[ -f "$DMG" ]] && CHECKSUM_FILES+=("$(basename "$DMG")")
[[ -f "$ZIP" ]] && CHECKSUM_FILES+=("$(basename "$ZIP")")
if [[ ${#CHECKSUM_FILES[@]} -gt 0 ]]; then
    ( cd "$DIST" && shasum -a 256 "${CHECKSUM_FILES[@]}" > SHA256SUMS.txt )
    pass "checksums: $DIST/SHA256SUMS.txt"
    cat "$DIST/SHA256SUMS.txt" | sed 's/^/        /'
fi

section "Summary"
echo "  artifacts:"
ls -lh "$DIST" 2>/dev/null | sed 's/^/        /'
if [[ $FAILED -eq 0 ]]; then
    if [[ $DMG_BLOCKED -eq 1 ]]; then
        echo "  RESULT: PASS (ZIP) — $DIST/$NAME.zip is ready; DMG was not created because this shell is sandboxed."
        echo "  To build the DMG, run from Terminal.app: cd $SELF_DIR && ./package.sh \"$APP\""
    else
        echo "  RESULT: PASS — DMG + ZIP ready in $DIST"
    fi
    exit 0
else
    echo "  RESULT: FAIL — $FAILED problem(s); see $LOG"
    exit 1
fi
}

main 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
