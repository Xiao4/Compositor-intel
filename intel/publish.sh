#!/bin/bash
# publish.sh — publish an Intel release to GitHub and update this fork's Sparkle feed.
#
# Run intel/package.sh first. Needs:
#   - the fork's Sparkle EdDSA private key in the login Keychain under account `compositor-intel`
#     (generate once with Sparkle's generate_keys --account compositor-intel; never commit it)
#   - `gh` signed in, and the fork remote `fork` pointing at Xiao4/Compositor-intel
#
# Usage:
#   RELEASE_NOTES=$'First change\nSecond change' intel/publish.sh
#
# What it does:
#   1. signs intel/dist/Compositor-<version>-x86_64.dmg with sign_update (EdDSA)
#   2. creates GitHub Release v<version>-intel with the DMG, ZIP and SHA256SUMS.txt
#   3. writes intel/appcast.xml (sparkle:version = CFBundleVersion, shortVersionString, changes,
#      enclosure + edSignature + length) and commits/pushes it to intel-local
#
# Bump CFBundleVersion for every release; Sparkle only offers updates whose sparkle:version is newer.
# If you must re-release the same upstream version, raise the build number (e.g. 96.1) first.

set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
DIST="$SELF_DIR/dist"
STAGE_APP="$SELF_DIR/staging/Compositor.app"
SLUG="${INTEL_REPO_SLUG:-Xiao4/Compositor-intel}"
REMOTE="${INTEL_PUSH_REMOTE:-fork}"
ACCOUNT="${SPARKLE_KEY_ACCOUNT:-compositor-intel}"
BRANCH="$(git -C "$ROOT" branch --show-current)"

if [[ "$BRANCH" != "intel-local" ]]; then
  echo "publish.sh must run on the intel-local branch (currently: ${BRANCH:-detached})" >&2
  exit 1
fi
if [[ ! -d "$STAGE_APP" ]]; then
  echo "Missing $STAGE_APP — run intel/prepare-app.sh first." >&2
  exit 1
fi
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$STAGE_APP/Contents/Info.plist")"
BUILD="$(plutil -extract CFBundleVersion raw -o - "$STAGE_APP/Contents/Info.plist")"
TAG="v${VERSION}-intel"
DMG_NAME="Compositor-${VERSION}-x86_64.dmg"
ZIP_NAME="Compositor-${VERSION}-x86_64.zip"
DMG="$DIST/$DMG_NAME"
ZIP="$DIST/$ZIP_NAME"
SUMS="$DIST/SHA256SUMS.txt"
if [[ ! -f "$DMG" ]]; then
  echo "Missing $DMG — run intel/package.sh first." >&2
  exit 1
fi
if [[ ! -f "$ZIP" ]]; then
  echo "Missing $ZIP — run intel/package.sh first." >&2
  exit 1
fi

SIGN_UPDATE="${SPARKLE_SIGN_UPDATE:-$ROOT/build/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update}"
if [[ ! -x "$SIGN_UPDATE" ]]; then
  echo "Sparkle sign_update not found at $SIGN_UPDATE — run intel/build.sh once or set SPARKLE_SIGN_UPDATE." >&2
  exit 1
fi

if git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null 2>&1 ||
   gh release view "$TAG" --repo "$SLUG" >/dev/null 2>&1; then
  echo "Release $TAG already exists. Raise the version/build number first." >&2
  exit 1
fi

if [[ "$(git -C "$ROOT" status --porcelain --untracked-files=no | grep -v ' intel/appcast.xml$' || true)" != "" ]]; then
  echo "Working tree has uncommitted changes (other than intel/appcast.xml); commit them before publishing." >&2
  git -C "$ROOT" status --short >&2
  exit 1
fi

echo "==> Compositor $VERSION (build $BUILD) for Intel, releasing as $TAG in $SLUG"
echo "==> Signing $DMG with Sparkle EdDSA (keychain account: $ACCOUNT)"
SIGNATURE="$("$SIGN_UPDATE" --account "$ACCOUNT" "$DMG")"
echo "    $SIGNATURE"
EDSIG="$(printf '%s\n' "$SIGNATURE" | sed -nE 's/.*sparkle:edSignature="([^"]+)".*/\1/p')"
if [[ -z "$EDSIG" ]]; then
  echo "Could not parse sparkle:edSignature from sign_update output" >&2
  exit 1
fi
LENGTH="$(stat -f%z "$DMG")"

if [[ -n "${RELEASE_NOTES:-}" && "${RELEASE_NOTES}" == *']]>'* ]]; then
  echo "RELEASE_NOTES can't contain ]]>" >&2
  exit 1
fi

notes="Compositor $VERSION ($BUILD) for Intel (x86_64), an unofficial fork build."
changes_xml=""
release_body="$notes"
if [[ -n "${RELEASE_NOTES:-}" ]]; then
  changes_lines=""
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" ]] && continue
    changes_lines+="${changes_lines:+$'\n'}$line"
  done <<<"$RELEASE_NOTES"
  if [[ -n "$changes_lines" ]]; then
    changes_xml="
      <changes><![CDATA[$changes_lines]]></changes>"
    release_body="$notes"$'\n\n'"$changes_lines"
  fi
fi

echo "==> Creating GitHub Release $TAG"
ASSETS=("$DMG" "$ZIP")
[[ -f "$SUMS" ]] && ASSETS+=("$SUMS")
gh release create "$TAG" "${ASSETS[@]}" --repo "$SLUG" --target intel-local \
  --title "Compositor $VERSION for Intel (x86_64)" --notes "$release_body"

echo "==> Writing intel/appcast.xml (the fork's Sparkle update feed)"
cat > "$SELF_DIR/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Compositor (Intel x86_64)</title>
    <item>
      <title>Version $VERSION</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <link>https://github.com/$SLUG/releases/tag/$TAG</link>$changes_xml
      <enclosure url="https://github.com/$SLUG/releases/download/$TAG/$DMG_NAME" sparkle:edSignature="$EDSIG" length="$LENGTH" type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML

git -C "$ROOT" add intel/appcast.xml
git -C "$ROOT" commit -q -m "Publish Intel update feed for Compositor $VERSION"
echo "==> Pushing intel-local (appcast) to $REMOTE"
git -C "$ROOT" push "$REMOTE" intel-local
echo "==> Done: https://github.com/$SLUG/releases/tag/$TAG"
echo "    feed:  https://raw.githubusercontent.com/$SLUG/intel-local/intel/appcast.xml"
