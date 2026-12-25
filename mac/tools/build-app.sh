#!/bin/sh
# Build mac/dist/OpenBoard.app from the SwiftPM executable.
#
# Built without xcodebuild or an asset catalog, so the Command Line Tools are enough: the
# bundle is assembled by hand.
#
# Three things learned the hard way:
#
#  - Ad-hoc signing does NOT preserve the TCC grant across rebuilds. An ad-hoc signature
#    has no identity, so macOS tracks the app by CDHash and a rebuild is a different app as
#    far as Input Monitoring and Accessibility are concerned. Signing is still required —
#    an unsigned bundle is not a valid TCC subject at all — it just is not stable.
#  - Never replace the bundle underneath a running app: it invalidates the live
#    process's signature and it loses its permissions mid-session.
#  - Sign inside out. `codesign` on a bundle seals the *main* executable and the
#    standard nested-code directories; a second binary dropped into Contents/MacOS is
#    not one of those, so openboard-hook kept whatever signature SwiftPM's linker gave
#    it — ad-hoc, no hardened runtime — and nothing here says so.
#
# Usage: mac/tools/build-app.sh [--release] [--install]

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP="$ROOT/dist/OpenBoard.app"
CONFIG=debug
INSTALL=""
INSTALL_DEST="/Applications/OpenBoard.app"

# This repo's own id since it stood alone (2026-11-22); the original project ships as
# `com.openboardapp.mac`, and sharing it let an install of theirs pass as this app.
# Worth keeping fixed: macOS keys TCC grants and the login-item registration off the
# bundle id, so changing it silently revokes Input Monitoring and Accessibility.
BUNDLE_ID="com.tiliakoos.openboard"

while [ $# -gt 0 ]; do
  case "$1" in
    --release) CONFIG=release; shift ;;
    --install) INSTALL=1; shift ;;
    *) printf 'unknown flag: %s\n' "$1" >&2; exit 2 ;;
  esac
done

command -v swift >/dev/null 2>&1 || {
  printf 'swift not found — install the Xcode command line tools:\n  xcode-select --install\n' >&2
  exit 1
}

# ---------------------------------------------------------------- version
#
# The git tag, so there is no number to remember to bump and no way for the About box to
# disagree with it. CFBundleVersion is the commit count, which only ever goes up.
VERSION=$(git -C "$ROOT" describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null | sed 's/^v//')
[ -n "$VERSION" ] || VERSION="0.0.0"
BUILD=$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)

# ---------------------------------------------------------------- compile
# Say which SDK this was built with. macOS picks an app's window behaviour from that stamp,
# and since Xcode 27.3 SwiftPM's default build system leaves it out, so the linker writes
# the deployment target (14.0) instead. The one symptom: the menu bar window grew but never
# shrank, leaving bands of bare glass above and below the menu.
MIN_OS=14.0
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
SDK_STAMP="-Xlinker -platform_version -Xlinker macos -Xlinker $MIN_OS -Xlinker $SDK_VERSION"

printf 'building (%s) %s (%s)…\n' "$CONFIG" "$VERSION" "$BUILD"

# The hook helper ships inside the bundle so the path Claude Code invokes is stable —
# .build/ is a scratch directory and gets wiped by a clean.
for product in OpenBoard openboard-hook; do
  ( cd "$ROOT" && swift build -c "$CONFIG" $SDK_STAMP --product "$product" )
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

for product in OpenBoard openboard-hook; do
  cp "$ROOT/.build/$CONFIG/$product" "$APP/Contents/MacOS/$product"
done

# Silent when wrong, so checked.
if otool -l "$APP/Contents/MacOS/OpenBoard" | awk '$1 == "sdk" { print $2 }' \
  | grep -qvxF "$SDK_VERSION"; then
  printf 'OpenBoard is not stamped with the %s SDK — see SDK_STAMP\n' "$SDK_VERSION" >&2
  exit 1
fi

# The icon is the PARTY keycap's confetti glyph — the same artwork as the physical
# key, so what is in the Dock and what is under your hand are recognisably one
# product. Generated rather than checked in: there is no asset catalog (actool is an
# Xcode tool), and a vector re-renders cleanly from 16pt in a permissions list to
# 1024pt in Finder.
printf 'rendering icon…\n'
( cd "$ROOT" && swift build -c "$CONFIG" --product openboard-icon >/dev/null )
ICONSET="$ROOT/.build/OpenBoard.iconset"
"$ROOT/.build/$CONFIG/openboard-icon" "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/OpenBoard.icns"

# ---------------------------------------------------------------- Info.plist
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>               <string>OpenBoard</string>
  <key>CFBundleDisplayName</key>        <string>OpenBoard</string>
  <key>CFBundleExecutable</key>         <string>OpenBoard</string>
  <key>CFBundleIdentifier</key>         <string>$BUNDLE_ID</string>
  <key>CFBundlePackageType</key>        <string>APPL</string>
  <key>CFBundleShortVersionString</key> <string>$VERSION</string>
  <key>CFBundleVersion</key>            <string>$BUILD</string>
  <key>LSMinimumSystemVersion</key>     <string>$MIN_OS</string>
  <key>LSApplicationCategoryType</key>  <string>public.app-category.developer-tools</string>
  <key>NSHumanReadableCopyright</key>   <string>Copyright © 2026 Cam Wilson. MIT licensed.</string>

  <!-- Menu bar only: no Dock icon, no app switcher entry. -->
  <key>LSUIElement</key>                <true/>
  <!-- Reading the pad's battery from the standard GATT Battery Service. Without this
       string CoreBluetooth refuses to initialise, and the app is denied rather than
       prompted. -->
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>OpenBoard reads the Codex Micro's battery level.</string>
  <!-- The sentence macOS puts in the Automation consent dialog. Without it the prompt
       is refused outright on recent systems, which looks identical to a denial. -->
  <key>NSAppleEventsUsageDescription</key>
  <string>OpenBoard drives System Events to type snippets and send keystrokes, and your terminal to jump to a chat.</string>
  <!-- T3 Code on another machine is read at whatever address it was added with, and T3
       serves plain HTTP. macOS refuses that to a named host without this, and there is no
       list of hosts to name here. The settings window says what it means for the token. -->
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
  <key>NSLocalNetworkUsageDescription</key>
  <string>OpenBoard reads T3 Code on the other machines you add in Settings.</string>
  <key>CFBundleIconFile</key>           <string>OpenBoard</string>
</dict>
</plist>
PLIST

# ---------------------------------------------------------------- signing
#
# "OpenBoard Local Signing" is self-signed and works on this machine only, but it is stable,
# so permission grants survive a rebuild. See tools/make-signing-cert.sh. Without it the app
# is signed ad-hoc: valid, but a new app to TCC on every build.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk '/OpenBoard Local Signing/ { print $2; exit }')

# The hardened runtime blocks Apple events unless the entitlement is present, and
# blocks them *silently* — errAEEventNotPermitted with no consent dialog, so the
# permission can never be granted by anyone. See OpenBoard.entitlements.
ENTITLEMENTS="$ROOT/OpenBoard.entitlements"
[ -f "$ENTITLEMENTS" ] || { printf 'missing %s\n' "$ENTITLEMENTS" >&2; exit 1; }

sign() {
  # $1 = path, $2 = identifier
  codesign --force --sign "${IDENTITY:--}" --identifier "$2" \
    --entitlements "$ENTITLEMENTS" \
    --options runtime --timestamp=none "$1" 2>&1 | grep -v "replacing existing" || true
}

# Inside out: the nested helper first, then the bundle that seals it. Reversing these
# invalidates the outer signature the moment the inner one is rewritten — and codesign
# does not warn, it just produces a bundle that fails to launch on a machine that checks.
sign "$APP/Contents/MacOS/openboard-hook" "$BUNDLE_ID.hook"
sign "$APP" "$BUNDLE_ID"

# Verify what was actually produced rather than trusting that codesign was quiet.
codesign --verify --deep --strict "$APP" || {
  printf 'signature verification failed\n' >&2
  exit 1
}

if [ -n "$INSTALL" ]; then
  # Replace wholesale rather than merge: a half-old bundle is a signature that
  # matches nothing. Anything running from the destination has to stop first, since
  # overwriting a live app invalidates the running process's signature and it loses
  # its permissions mid-session.
  #
  # Matched on the *destination*, not on the name. It used to kill any process whose
  # path contained OpenBoard.app, so a build installing somewhere else — a scratch
  # clone, a second checkout — quietly stopped the copy in /Applications and left the
  # board dark with nothing to explain it.
  pkill -f "$INSTALL_DEST/Contents/MacOS/OpenBoard" 2>/dev/null || true
  sleep 1
  rm -rf "$INSTALL_DEST"
  cp -R "$APP" "$INSTALL_DEST"
  printf 'installed %s\n' "$INSTALL_DEST"
fi

printf 'built %s — %s (%s)\n' "$APP" "$VERSION" "$BUILD"
printf 'hook helper: %s\n' "$APP/Contents/MacOS/openboard-hook"
if [ -n "$IDENTITY" ]; then
  printf 'signed with OpenBoard Local Signing — existing permission grants carry over.\n'
else
  printf 'NOTE: ad-hoc signed, so macOS sees a new app — Input Monitoring and\n'
  printf '      Accessibility must be re-granted before the pad will respond.\n'
fi
