#!/bin/bash
# verify-build.sh — prove that a Compositor .app is a genuine, self-contained x86_64 build for this Intel Mac.
#
# Usage:
#   ./verify-build.sh /path/to/Compositor.app
#
# What it checks (see notes/verification-plan.md for why each matters):
#   1. bundle layout, executable and Info.plist readability
#   2. every Mach-O in the bundle has an x86_64 slice (main binary, frameworks, Sparkle helpers, dylibs)
#   3. the main binary loads: its LC_BUILD_VERSION minos is <= this Mac's macOS, rpaths resolve, deps exist
#   4. ad-hoc signature verifies (deep, strict), hardened runtime flag, entitlements expanded and sandboxed
#   5. Info.plist sanity, deployment target, update-feed exposure
#   6. Gatekeeper/quarantine status for an unsigned local build
#
# Exit status: 0 = no failures (warnings allowed), 1 = at least one check failed, 2 = bad usage.
# Every run writes a full log to reports/verify-build-<timestamp>.log and prints the same text.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="${1:-}"
if [[ -z "$APP" ]]; then
    echo "usage: $0 /path/to/Compositor.app" >&2
    exit 2
fi
APP="${APP%/}"

REPORT_DIR="${REPORT_DIR:-$SELF_DIR/reports}"
mkdir -p "$REPORT_DIR" 2>/dev/null
STAMP="$(date +%Y%m%d-%H%M%S)"
REPORT="$REPORT_DIR/verify-build-$STAMP.log"
: > "$REPORT" 2>/dev/null || REPORT=/dev/null

# The harness sandbox blocks process substitution (/dev/fd/...), so tee runs in a plain pipeline
# around main(): the log file is written and the console still shows progress.
main() {

FAILED=0
WARNED=0
PASSED=0

pass()  { echo "  PASS  $*"; PASSED=$((PASSED + 1)); }
fail()  { echo "  FAIL  $*"; FAILED=$((FAILED + 1)); }
warn()  { echo "  WARN  $*"; WARNED=$((WARNED + 1)); }
info()  { echo "        $*"; }
section() { echo; echo "=== $* ==="; }

echo "verify-build.sh  $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "App:    $APP"
echo "Host:   $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)"
echo "Report: $REPORT"

# ---------------------------------------------------------------- 1. layout
section "1. Bundle layout"
if [[ ! -d "$APP" ]]; then
    fail "not a directory (or missing): $APP"
    echo; echo "RESULT: FAIL ($FAILED failures)"; exit 1
fi
PASSED=$((PASSED + 1)) # the directory itself
echo "  PASS  app bundle exists"

PLIST="$APP/Contents/Info.plist"
if [[ -f "$PLIST" ]] && plutil -lint "$PLIST" >/dev/null 2>&1; then
    pass "Contents/Info.plist present and valid"
else
    fail "Contents/Info.plist missing or malformed ($PLIST)"
fi

EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null || true)"
[[ -z "$EXEC_NAME" ]] && EXEC_NAME="Compositor"
BIN="$APP/Contents/MacOS/$EXEC_NAME"
if [[ -f "$BIN" && -x "$BIN" ]]; then
    pass "main executable exists: Contents/MacOS/$EXEC_NAME"
else
    fail "main executable missing or not executable: $BIN"
fi

FRAMEWORKS_DIR="$APP/Contents/Frameworks"
if [[ -d "$FRAMEWORKS_DIR" ]]; then
    pass "Contents/Frameworks exists"
else
    warn "Contents/Frameworks missing (unusual for this app: Sparkle is expected to be embedded)"
fi

# ------------------------------------------------------- 2. architecture slices
section "2. Architecture (x86_64 required, arm64 slices are fine but must not be the only one)"
CURRENT_ARCH="$(uname -m)"

check_macho() {
    # $1 = file, $2 = human label. Requires an x86_64 slice; fails on arm64-only.
    local f="$1" label="$2" archs rc
    archs="$(lipo -archs "$f" 2>/dev/null)"
    if [[ -z "$archs" ]]; then
        warn "$label: not a recognizable Mach-O ($(file -b "$f" 2>/dev/null))"
        return 0
    fi
    if [[ ! "$archs" =~ (^|[[:space:]])x86_64([[:space:]]|$) ]]; then
        fail "$label: NO x86_64 slice (archs: $archs)"
        return 1
    fi
    if [[ "$archs" == *arm64* && "$archs" != *x86_64* ]]; then
        fail "$label: arm64-only (archs: $archs)"
        return 1
    fi
    if [[ "$archs" == *arm64* ]]; then
        info "universal: $label ($archs)"
    fi
    return 0
}

if [[ -f "$BIN" ]]; then
    MAIN_ARCHS="$(lipo -archs "$BIN" 2>/dev/null || true)"
    echo "        main binary archs: ${MAIN_ARCHS:-unknown}"
    lipo -info "$BIN" | sed 's/^/        /'
    file -b "$BIN" | sed 's/^/        /'
    if [[ "$MAIN_ARCHS" =~ (^|[[:space:]])x86_64([[:space:]]|$) ]]; then
        pass "main binary has an x86_64 slice"
    else
        fail "main binary has no x86_64 slice (archs: ${MAIN_ARCHS:-unknown})"
    fi
    if [[ "$MAIN_ARCHS" == *arm64* && "$MAIN_ARCHS" != *x86_64* ]]; then
        fail "main binary is arm64-only; this Mac cannot run it"
    fi
fi

# Every Mach-O in the bundle must carry x86_64 — Sparkle's helpers and XPC services are the usual trap.
MACHO_COUNT=0
ARCH_FAILS=0
while IFS= read -r -d '' f; do
    rel="${f#"$APP"/}"
    if file -b "$f" 2>/dev/null | grep -q 'Mach-O'; then
        MACHO_COUNT=$((MACHO_COUNT + 1))
        check_macho "$f" "$rel" || ARCH_FAILS=$((ARCH_FAILS + 1))
    fi
done < <(find "$APP" -type f -print0 2>/dev/null)
info "Mach-O files checked: $MACHO_COUNT"
if [[ $MACHO_COUNT -eq 0 ]]; then
    fail "no Mach-O files found inside the bundle"
elif [[ $ARCH_FAILS -eq 0 ]]; then
    pass "all $MACHO_COUNT Mach-O files carry x86_64"
fi

# Explicit, human-readable framework listing (also catches arm64-only helpers).
if [[ -d "$FRAMEWORKS_DIR" ]]; then
    FW_COUNT=0
    while IFS= read -r -d '' fw; do
        FW_COUNT=$((FW_COUNT + 1))
        fw_name="$(basename "$fw")"
        fw_exec="$(plutil -extract CFBundleExecutable raw -o - "$fw/Versions/Current/Resources/Info.plist" 2>/dev/null ||
                   plutil -extract CFBundleExecutable raw -o - "$fw/Resources/Info.plist" 2>/dev/null ||
                   basename "$fw" .framework)"
        fw_bin="$fw/Versions/Current/$fw_exec"
        [[ -f "$fw_bin" ]] || fw_bin="$fw/$fw_exec"
        if [[ -f "$fw_bin" ]]; then
            echo "        framework: $fw_name -> $(lipo -archs "$fw_bin" 2>/dev/null)"
            check_macho "$fw_bin" "$fw_name" || true
        else
            warn "framework $fw_name has no binary named '$fw_exec'"
        fi
        # Nested helper executables/apps/xpc services inside the framework (Sparkle ships these).
        while IFS= read -r -d '' helper; do
            if file -b "$helper" 2>/dev/null | grep -q 'Mach-O'; then
                check_macho "$helper" "${helper#"$APP"/}" || true
            fi
        done < <(find "$fw" -type f \( -perm -u+x -o -name '*.dylib' \) -print0 2>/dev/null)
    done < <(find "$FRAMEWORKS_DIR" -maxdepth 1 -name '*.framework' -type d -print0 2>/dev/null)
    info "embedded frameworks found: $FW_COUNT"
fi

# Sparkle specifically: its updater helpers are separate Mach-O executables.
SPARKLE="$FRAMEWORKS_DIR/Sparkle.framework"
if [[ -d "$SPARKLE" ]]; then
    pass "Sparkle.framework is embedded (updater present)"
    for helper in "$SPARKLE/Versions/Current/Helpers/Updater.app/Contents/MacOS/Updater" \
                  "$SPARKLE/Versions/Current/Helpers/Autoupdate" \
                  "$SPARKLE/Versions/Current/Autoupdate"; do
        [[ -e "$helper" ]] && { echo "        sparkle helper: ${helper#"$APP"/} -> $(lipo -archs "$helper" 2>/dev/null)"; }
    done
else
    warn "Sparkle.framework not embedded"
fi

# ----------------------------------------------------------- 3. loadability
section "3. Load commands, rpaths and dependencies"
if [[ -f "$BIN" ]]; then
    if command -v otool >/dev/null; then
        otool -l "$BIN" | sed -n '/LC_BUILD_VERSION/,+4p' | sed 's/^/        /'
        MINOS="$(otool -l "$BIN" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
        OS_VERSION="$(sw_vers -productVersion)"
        if [[ -n "$MINOS" ]]; then
            echo "        minos: $MINOS   host macOS: $OS_VERSION"
            if [[ "$(printf '%s\n%s\n' "$MINOS" "$OS_VERSION" | sort -V | head -1)" == "$MINOS" ]]; then
                pass "deployment target $MINOS is runnable on macOS $OS_VERSION"
            else
                fail "deployment target $MINOS is newer than this Mac's macOS $OS_VERSION"
            fi
        fi

        RPATHS=()
        while IFS= read -r rp; do
            [[ -n "$rp" ]] && RPATHS+=("${rp}")
        done < <(otool -l "$BIN" | grep -A3 'cmd LC_RPATH' | grep ' path ' | awk '{print $2}')
        if [[ ${#RPATHS[@]} -gt 0 ]]; then
            echo "        rpaths:"; printf '          %s\n' "${RPATHS[@]}"
        else
            echo "        rpaths: (none)"
        fi

        DEP_FAILS=0
        DEP_COUNT=0
        BIN_DIR="$(dirname "$BIN")"
        while IFS= read -r dep; do
            [[ -z "$dep" || "$dep" == "$BIN:" ]] && continue
            DEP_COUNT=$((DEP_COUNT + 1))
            resolved=""
            case "$dep" in
                @rpath/*)
                    rest="${dep#@rpath/}"
                    for rp in "${RPATHS[@]}"; do
                        cand="${rp//@loader_path/$BIN_DIR}"
                        cand="${cand//@executable_path/$BIN_DIR}"
                        if [[ -e "$cand/$rest" ]]; then resolved="$cand/$rest"; break; fi
                    done
                    if [[ -z "$resolved" ]]; then
                        fail "unresolved @rpath dependency: $dep"
                        DEP_FAILS=$((DEP_FAILS + 1))
                    fi
                    ;;
                @loader_path/*|@executable_path/*)
                    cand="${dep/@loader_path/$BIN_DIR}"
                    cand="${cand/@executable_path/$BIN_DIR}"
                    if [[ -e "$cand" ]]; then resolved="$cand"; else
                        fail "unresolved dependency: $dep"
                        DEP_FAILS=$((DEP_FAILS + 1))
                    fi
                    ;;
                /*)
                    if [[ -e "$dep" ]]; then resolved="$dep"; elif [[ "$dep" == /usr/lib/* || "$dep" == /System/* ]]; then
                        resolved="$dep (system, resolved at runtime)"
                    else
                        fail "missing absolute dependency: $dep"
                        DEP_FAILS=$((DEP_FAILS + 1))
                    fi
                    ;;
                *) warn "dependency without a path: $dep" ;;
            esac
            [[ -n "$resolved" ]] && echo "        load: $dep  ->  $resolved"
        done < <(otool -L "$BIN" | tail -n +2 | awk '{print $1}')
        info "dependencies inspected: $DEP_COUNT"
        if [[ $DEP_FAILS -eq 0 ]]; then
            pass "every dependency resolves (no broken @rpath)"
        fi
        # No third-party framework should be referenced from outside the app bundle.
        OUTSIDE="$(otool -L "$BIN" | tail -n +2 | awk '{print $1}' | grep -vE '^/usr/lib/|^/System/|^@rpath/|^@loader_path/|^@executable_path/' || true)"
        if [[ -z "$OUTSIDE" ]]; then
            pass "no absolute third-party dependencies outside the bundle"
        else
            warn "unusual absolute dependencies: $OUTSIDE"
        fi
    else
        fail "otool unavailable"
    fi
else
    fail "cannot inspect load commands: main binary missing"
fi

# ------------------------------------------------------------- 4. signature
section "4. Code signature, hardened runtime and entitlements"
if [[ -f "$BIN" ]]; then
    CODESIGN_INFO="$(codesign -dv --verbose=4 "$APP" 2>&1)"
    echo "$CODESIGN_INFO" | sed 's/^/        /'
    if codesign --verify --deep --strict --verbose=2 "$APP" >/dev/null 2>&1; then
        pass "codesign --verify --deep --strict succeeds"
    else
        fail "codesign --verify --deep --strict failed:"
        codesign --verify --deep --strict --verbose=4 "$APP" 2>&1 | sed 's/^/        /'
    fi
    if echo "$CODESIGN_INFO" | grep -q 'Signature=adhoc'; then
        pass "signature is ad-hoc (expected for a local build without a Developer ID)"
    elif echo "$CODESIGN_INFO" | grep -q 'Authority=Developer ID Application'; then
        warn "signed with Developer ID: $(echo "$CODESIGN_INFO" | grep 'Authority=' | head -1)"
    else
        warn "signature type unclear (see dump above)"
    fi
    if echo "$CODESIGN_INFO" | grep -q 'flags=.*runtime'; then
        pass "hardened runtime flag is set"
    else
        warn "hardened runtime flag not detected in codesign flags"
    fi
    if echo "$CODESIGN_INFO" | grep -q 'TeamIdentifier=not set'; then
        info "TeamIdentifier not set (ad-hoc, as expected)"
    fi

    ENT_OUT="$(mktemp /tmp/compositor-entitlements.XXXXXX.plist)"
    if codesign -d --entitlements :- "$APP" >"$ENT_OUT" 2>/dev/null && [[ -s "$ENT_OUT" ]]; then
        if plutil -lint "$ENT_OUT" >/dev/null 2>&1; then
            ENT_PLIST="$ENT_OUT"
            echo "        entitlements:"; plutil -p "$ENT_PLIST" | sed 's/^/          /'
            # NOTE: plutil -extract uses "." as a key-path separator, so these entitlement keys (which contain dots)
            # must be checked against the printed form instead of with -extract.
            ENT_TEXT="$(plutil -p "$ENT_PLIST" 2>/dev/null)"
            if grep -q '"com.apple.security.app-sandbox" => true' <<<"$ENT_TEXT"; then
                pass "App Sandbox entitlement is present"
            else
                fail "App Sandbox entitlement missing (the app is built to be sandboxed)"
            fi
            for e in com.apple.security.files.user-selected.read-write com.apple.security.network.client; do
                if grep -q "\"$e\" => true" <<<"$ENT_TEXT"; then
                    pass "entitlement present: $e"
                else
                    warn "entitlement not found: $e"
                fi
            done
            if grep -q '"com.apple.security.cs.disable-library-validation" => true' <<<"$ENT_TEXT"; then
                pass "library validation disabled (local ad-hoc build can load the embedded Sparkle framework)"
            else
                warn "com.apple.security.cs.disable-library-validation is NOT set: an ad-hoc + hardened-runtime app"
                warn "  will die at launch loading Sparkle.framework (dyld: different Team IDs). See verification.md §3."
            fi
            if grep -q 'get-task-allow" => true' <<<"$ENT_TEXT"; then
                warn "com.apple.security.get-task-allow is true (debugger can attach; the packaged re-signed copy drops it)"
            fi
            if strings "$ENT_PLIST" 2>/dev/null | grep -q 'PRODUCT_BUNDLE_IDENTIFIER'; then
                fail "entitlements contain an unexpanded \$(PRODUCT_BUNDLE_IDENTIFIER) — re-sign manually with an expanded copy"
            else
                info "no unexpanded build variables in entitlements"
            fi
            # The Sparkle mach-lookup exceptions must name the real bundle id after expansion.
            SPKS="$(sed -n '/mach-lookup.global-name/,/]/p' <<<"$ENT_TEXT" | grep -o 'com\.wonderassembly[^\"]*' | tr '\n' ' ')"
            [[ -n "$SPKS" ]] && info "Sparkle mach-lookup exceptions: $SPKS"
        else
            warn "entitlements blob from codesign is not a plist"
        fi
    else
        warn "could not read entitlements from the signature"
    fi
    rm -f "$ENT_OUT"
else
    fail "cannot inspect signature: main binary missing"
fi

# --------------------------------------------------------------- 5. Info.plist
section "5. Info.plist sanity"
if [[ -f "$PLIST" ]]; then
    BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$PLIST" 2>/dev/null || true)"
    SHORT_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST" 2>/dev/null || true)"
    BUILD_VERSION="$(plutil -extract CFBundleVersion raw -o - "$PLIST" 2>/dev/null || true)"
    MIN_SYSTEM="$(plutil -extract LSMinimumSystemVersion raw -o - "$PLIST" 2>/dev/null || true)"
    PKG_TYPE="$(plutil -extract CFBundlePackageType raw -o - "$PLIST" 2>/dev/null || true)"
    echo "        CFBundleIdentifier      = ${BUNDLE_ID:-<missing>}"
    echo "        CFBundleShortVersionString = ${SHORT_VERSION:-<missing>}"
    echo "        CFBundleVersion         = ${BUILD_VERSION:-<missing>}"
    echo "        LSMinimumSystemVersion  = ${MIN_SYSTEM:-<missing>}"
    echo "        CFBundlePackageType     = ${PKG_TYPE:-<missing>}"

    [[ "$BUNDLE_ID" == "com.wonderassembly.compositor" ]] && pass "bundle id is com.wonderassembly.compositor" \
        || warn "unexpected bundle id: ${BUNDLE_ID:-<missing>}"
    [[ -n "$SHORT_VERSION" ]] && pass "short version present ($SHORT_VERSION)" || fail "CFBundleShortVersionString missing"
    [[ -n "$BUILD_VERSION" ]] && pass "build version present ($BUILD_VERSION)" || fail "CFBundleVersion missing"
    [[ "$PKG_TYPE" == "APPL" ]] && pass "package type is APPL" || warn "CFBundlePackageType is ${PKG_TYPE:-<missing>}"
    [[ -n "$MIN_SYSTEM" ]] && pass "LSMinimumSystemVersion present ($MIN_SYSTEM)" || warn "LSMinimumSystemVersion missing"

    # Update feed: Intel builds must use this fork's x86_64-only Sparkle feed, never the arm64-only official one.
    EXPECTED_FEED="https://raw.githubusercontent.com/Xiao4/Compositor-intel/intel-local/intel/appcast.xml"
    EXPECTED_PUBLIC_KEY="hVwZS4R16kr5jnk+8hp9rwQi4QN5Z8wRAVZI6SYaRGk="
    SU_FEED="$(plutil -extract SUFeedURL raw -o - "$PLIST" 2>/dev/null || true)"
    SU_AUTO="$(plutil -extract SUEnableAutomaticChecks raw -o - "$PLIST" 2>/dev/null || true)"
    SU_KEY="$(plutil -extract SUPublicEDKey raw -o - "$PLIST" 2>/dev/null || true)"
    if [[ "$SU_FEED" == "$EXPECTED_FEED" ]]; then
        pass "SUFeedURL points at the fork's Intel update feed"
    elif [[ "$SU_FEED" == *robbietilton/Compositor* ]]; then
        fail "SUFeedURL points at the upstream arm64-only feed: $SU_FEED"
    elif [[ -n "$SU_FEED" ]]; then
        warn "SUFeedURL is not this fork's feed: $SU_FEED"
    else
        warn "no SUFeedURL: in-app updates are disabled"
    fi
    if [[ "$SU_AUTO" == "true" ]]; then
        pass "SUEnableAutomaticChecks is true (Sparkle checks the fork feed)"
    elif [[ "$SU_AUTO" == "false" ]]; then
        info "SUEnableAutomaticChecks is false"
    fi
    if [[ "$SU_KEY" == "$EXPECTED_PUBLIC_KEY" ]]; then
        pass "SUPublicEDKey is the fork's Sparkle EdDSA key"
    elif [[ -n "$SU_KEY" ]]; then
        warn "SUPublicEDKey is not this fork's key"
    else
        warn "SUPublicEDKey missing: Sparkle cannot validate updates"
    fi
    plutil -p "$PLIST" >"$REPORT_DIR/info-plist-$STAMP.txt" 2>/dev/null
    info "full Info.plist dumped to reports/info-plist-$STAMP.txt"
fi

# --------------------------------------------------- 6. Gatekeeper / quarantine
section "6. Gatekeeper and quarantine status (expected for an unsigned local build)"
spctl --status 2>&1 | sed 's/^/        /'
if [[ -f "$BIN" ]]; then
    SPCTL_OUT="$(spctl --assess --type execute --verbose=4 "$APP" 2>&1)"
    rc=$?
    echo "$SPCTL_OUT" | sed 's/^/        /'
    if [[ $rc -eq 0 ]]; then
        pass "spctl accepts the app"
    else
        info "spctl rejects the app (expected for ad-hoc/unsigned; launch from a local path or clear quarantine, see notes)"
    fi
fi
QUARANTINE="$(xattr -r -p com.apple.quarantine "$APP" 2>/dev/null | head -5 || true)"
if [[ -n "$QUARANTINE" ]]; then
    warn "quarantine xattr present:"
    echo "$QUARANTINE" | sed 's/^/        /'
else
    pass "no com.apple.quarantine xattr on the bundle (local builds normally have none)"
fi
codesign -dvvv "$APP" 2>&1 | grep -E 'Identifier|TeamIdentifier|Authority' | sed 's/^/        /' || true

# ---------------------------------------------------------------- summary
section "Summary"
echo "  checks passed: $PASSED"
echo "  warnings:     $WARNED"
echo "  failures:     $FAILED"
if [[ $FAILED -eq 0 ]]; then
    echo "  RESULT: PASS — this is a runnable x86_64 Compositor build for this Intel Mac."
    echo "  Full log: $REPORT"
    exit 0
else
    echo "  RESULT: FAIL — see FAIL lines above."
    echo "  Full log: $REPORT"
    exit 1
fi
}

main 2>&1 | tee -a "$REPORT"
exit "${PIPESTATUS[0]}"
