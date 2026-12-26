#!/bin/bash
# prepare-app.sh — turn an x86_64 Release build into the distributable copy in intel/staging/.
#
# Usage:
#   intel/prepare-app.sh [path/to/Compositor.app]
#
# Steps (the build output is never modified):
#   1. copy the built app to intel/staging/Compositor.app
#   2. check that it talks to THIS fork's x86_64-only Sparkle feed with the fork's EdDSA public key
#      (never the upstream arm64-only feed), and that automatic checks are on
#   3. keep Xcode's good ad-hoc signature: the app gets the local entitlements, but Sparkle's nested
#      helpers must stay without app-sandbox/bookmarks entitlements (signing them with the app's
#      entitlements breaks the installer)
#   4. verify signature, entitlements, Sparkle configuration and run verify-build.sh on the copy
#
# Output: intel/staging/Compositor.app  (pass this to intel/package.sh)

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
PLISTBUDDY=/usr/libexec/PlistBuddy
SRC="${1:-$ROOT/build/Build/Products/Release/Compositor.app}"
STAGE_APP="$SELF_DIR/staging/Compositor.app"
EXPECTED_FEED="https://raw.githubusercontent.com/Xiao4/Compositor-intel/intel-local/intel/appcast.xml"
EXPECTED_PUBLIC_KEY="hVwZS4R16kr5jnk+8hp9rwQi4QN5Z8wRAVZI6SYaRGk="

if [[ $# -gt 0 && ( ! -d "$SRC" ) ]]; then
  echo "usage: $0 [path/to/Compositor.app]  (app not found: $SRC)" >&2
  exit 2
fi
if [[ ! -d "$SRC" ]]; then
  echo "usage: $0 [path/to/Compositor.app]  (app not found: $SRC)" >&2
  exit 2
fi
SRC="${SRC%/}"

mkdir -p "$SELF_DIR/staging" "$SELF_DIR/logs"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$SELF_DIR/logs/prepare-app-$STAMP.log"
: > "$LOG" 2>/dev/null || LOG=/dev/null

main() {
FAILED=0
pass() { echo "  PASS  $*"; }
fail() { echo "  FAIL  $*"; FAILED=$((FAILED + 1)); }
warn() { echo "  WARN  $*"; }
info() { echo "        $*"; }
section() { echo; echo "=== $* ==="; }

echo "prepare-app.sh  $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Source app: $SRC"
echo "Staging:    $STAGE_APP"
echo "Log:        $LOG"

section "1. Copy the built app (source stays untouched)"
rm -rf "$STAGE_APP"
if ditto "$SRC" "$STAGE_APP"; then
  pass "copied to $STAGE_APP"
else
  fail "ditto copy failed"; echo "RESULT: FAIL"; exit 1
fi
PLIST="$STAGE_APP/Contents/Info.plist"
EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null || echo Compositor)"
BIN="$STAGE_APP/Contents/MacOS/$EXEC_NAME"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$PLIST" 2>/dev/null || echo com.wonderassembly.compositor)"
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST" 2>/dev/null || echo unknown)"
info "bundle id: $BUNDLE_ID, version: $VERSION"
ARCHS="$(lipo -archs "$BIN" 2>/dev/null || true)"
if [[ "$ARCHS" == *x86_64* ]]; then
  pass "copy is x86_64 ($ARCHS)"
else
  fail "copy is not x86_64 ($ARCHS) — run intel/build.sh first"
fi

section "2. Check the fork's Sparkle configuration (updates stay enabled, x86_64 feed only)"
SU_FEED="$(plutil -extract SUFeedURL raw -o - "$PLIST" 2>/dev/null || true)"
SU_AUTO="$(plutil -extract SUEnableAutomaticChecks raw -o - "$PLIST" 2>/dev/null || true)"
SU_KEY="$(plutil -extract SUPublicEDKey raw -o - "$PLIST" 2>/dev/null || true)"
if [[ "$SU_FEED" == "$EXPECTED_FEED" ]]; then
  pass "SUFeedURL is the fork's Intel feed"
else
  fail "SUFeedURL is '${SU_FEED:-<absent>}', expected '$EXPECTED_FEED' (edit Config/Info.plist in this fork)"
fi
if [[ "$SU_AUTO" == "true" ]]; then
  pass "SUEnableAutomaticChecks = true"
else
  fail "SUEnableAutomaticChecks is '${SU_AUTO:-<absent>}', expected true"
fi
if [[ "$SU_KEY" == "$EXPECTED_PUBLIC_KEY" ]]; then
  pass "SUPublicEDKey is the fork's Sparkle public key"
else
  fail "SUPublicEDKey is '${SU_KEY:-<absent>}', expected the fork key"
fi
if "$PLISTBUDDY" -c "Print :SUEnableInstallerLauncherService" "$PLIST" >/dev/null 2>&1; then
  info "SUEnableInstallerLauncherService present"
fi

section "3. Keep Xcode's good signature; check app vs Sparkle helper entitlements"
# intel/build.sh passes CODE_SIGN_ENTITLEMENTS=Config/Compositor-Local.entitlements and CODE_SIGN_IDENTITY=-,
# so the built app is already ad-hoc signed with the local entitlements (sandbox + hardened runtime +
# disable-library-validation). Do NOT run `codesign --deep --entitlements` on the app: --deep would copy
# the app's sandbox/bookmark entitlements onto Sparkle's nested helpers too, and a sandboxed Installer.xpc
# then fails to install updates ("Failed to gain authorization required to update target").
ENT_DUMP="$(mktemp /tmp/compositor-ent.XXXXXX.plist)"
if codesign -d --entitlements :- "$STAGE_APP" >"$ENT_DUMP" 2>/dev/null && [[ -s "$ENT_DUMP" ]]; then
  if plutil -p "$ENT_DUMP" 2>/dev/null | grep -q '"com.apple.security.app-sandbox" => true'; then
    pass "App Sandbox entitlement is present on the app"
  else
    fail "App Sandbox entitlement missing on the app"
  fi
  if plutil -p "$ENT_DUMP" 2>/dev/null | grep -q '"com.apple.security.cs.disable-library-validation" => true'; then
    pass "library validation disabled for the local ad-hoc build (Sparkle can load)"
  else
    fail "library validation is still enabled; Sparkle will fail to load"
  fi
  if plutil -p "$ENT_DUMP" 2>/dev/null | grep -q 'com.wonderassembly.compositor-spk'; then
    pass "Sparkle mach-lookup exceptions are present"
  else
    warn "Sparkle mach-lookup exceptions seem missing"
  fi
else
  fail "could not read entitlements from the app"
fi
rm -f "$ENT_DUMP"
for helper in \
  "$STAGE_APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" \
  "$STAGE_APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" \
  "$STAGE_APP/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" \
  "$STAGE_APP/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"; do
  HENT="$(mktemp /tmp/compositor-hent.XXXXXX.plist)"
  if codesign -d --entitlements :- "$helper" >"$HENT" 2>/dev/null && [[ -s "$HENT" ]] &&
     plutil -p "$HENT" 2>/dev/null | grep -q '"com.apple.security.app-sandbox" => true'; then
    fail "$(basename "$helper") carries the app's sandbox entitlement — Sparkle's installer will fail"
  else
    pass "$(basename "$helper") has no inherited app entitlements"
  fi
  rm -f "$HENT"
done

section "4. Verify the prepared copy"
if codesign --verify --deep --strict --verbose=2 "$STAGE_APP" >>"$LOG" 2>&1; then
  pass "codesign --verify --deep --strict passes"
else
  fail "copy fails codesign verification"
fi

if [[ "$(plutil -extract SUFeedURL raw -o - "$PLIST" 2>/dev/null || true)" == "$EXPECTED_FEED" &&
      "$(plutil -extract SUEnableAutomaticChecks raw -o - "$PLIST" 2>/dev/null || true)" == "true" &&
      "$(plutil -extract SUPublicEDKey raw -o - "$PLIST" 2>/dev/null || true)" == "$EXPECTED_PUBLIC_KEY" ]]; then
  pass "Sparkle stays enabled on the fork's Intel feed in the final Info.plist"
else
  fail "Sparkle configuration changed while preparing the copy"
fi
if [[ -d "$STAGE_APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" &&
      -d "$STAGE_APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" ]]; then
  pass "Sparkle Installer.xpc and Downloader.xpc are embedded"
else
  fail "Sparkle XPC services missing from the copy"
fi

section "5. Static verification of the distributable copy"
if [[ -x "$SELF_DIR/verify-build.sh" ]]; then
  if "$SELF_DIR/verify-build.sh" "$STAGE_APP" >>"$LOG" 2>&1; then
    pass "verify-build.sh PASS on the prepared copy"
  else
    fail "verify-build.sh FAIL on the prepared copy (see $LOG)"
  fi
else
  fail "verify-build.sh not found next to prepare-app.sh"
fi

section "Summary"
if [[ $FAILED -eq 0 ]]; then
  echo "  RESULT: PASS — intel/staging/Compositor.app is x86_64, sandboxed, ad-hoc signed, Sparkle enabled on the Intel feed."
  echo "  Next: intel/package.sh intel/staging/Compositor.app"
  exit 0
else
  echo "  RESULT: FAIL — $FAILED problem(s); see $LOG"
  exit 1
fi
}

main 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
