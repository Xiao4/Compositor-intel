#!/bin/bash
# build.sh — build this fork's Compositor for Intel Macs (x86_64 Release, ad-hoc signed).
#
# Usage:
#   intel/build.sh [repo-path]
#
# Output: <repo>/build/Build/Products/Release/Compositor.app
# Next:   intel/prepare-app.sh "<that app>" && intel/package.sh intel/staging/Compositor.app
#
# The Intel patches are in the intel-local branch itself (ARCHS = "$(ARCHS_STANDARD)",
# Config/Compositor-Local.entitlements with disable-library-validation, MetalReadback synchronisation for
# discrete AMD GPUs, and the WEBP_NO_X86_SIMD fallback). This script only drives xcodebuild.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
REPO="${1:-$ROOT}"
CONFIG="${CONFIG:-Release}"
ARCH="${ARCH:-x86_64}"

cd "$REPO"

if ! grep -q 'ARCHS = "$(ARCHS_STANDARD)"' Compositor.xcodeproj/project.pbxproj; then
  echo "Compositor.xcodeproj still pins ARCHS = arm64; check out the intel-local branch." >&2
  exit 1
fi
if [[ ! -f Config/Compositor-Local.entitlements ]]; then
  echo "Config/Compositor-Local.entitlements is missing; check out the intel-local branch." >&2
  exit 1
fi

echo "==> Resolving Swift packages (Sparkle)"
caffeinate -is xcodebuild -resolvePackageDependencies \
  -project Compositor.xcodeproj -scheme Compositor

echo "==> Building Compositor $CONFIG for $ARCH"
caffeinate -is xcodebuild \
  -project Compositor.xcodeproj \
  -scheme Compositor \
  -configuration "$CONFIG" \
  -destination "platform=macOS,arch=$ARCH" \
  -derivedDataPath build \
  ARCHS="$ARCH" \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  CODE_SIGN_ENTITLEMENTS=Config/Compositor-Local.entitlements \
  build

APP="$REPO/build/Build/Products/$CONFIG/Compositor.app"
echo "==> Built: $APP"
lipo -info "$APP/Contents/MacOS/Compositor"
codesign -dv "$APP" 2>&1 | sed -n '1,6p'
echo
echo "Next: intel/prepare-app.sh \"$APP\" && intel/package.sh intel/staging/Compositor.app"
