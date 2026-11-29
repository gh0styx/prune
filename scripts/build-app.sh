#!/usr/bin/env bash
# Builds build/Prune.app (release, ad-hoc signed).
set -euo pipefail
cd "$(dirname "$0")/.."

# PRUNE_TEST=1 builds a local test app, build/PruneTest.app: its own name and bundle id (so it never
# conflicts with the installed Prune), and an orange sphere in the icon. The release build is unchanged.
TEST_BUILD="${PRUNE_TEST:-0}"

# One universal binary (Apple silicon and Intel), like the Xcode Release build.
SWIFT_ARCHS=(--arch arm64 --arch x86_64)
swift build -c release "${SWIFT_ARCHS[@]}"
BIN_DIR="$(swift build -c release "${SWIFT_ARCHS[@]}" --show-bin-path)"
BIN="$BIN_DIR/Prune"

ICON_DIR=build/icon
APP=build/Prune.app
if [ "$TEST_BUILD" = 1 ]; then
  ICON_DIR=build/icon-test
  APP=build/PruneTest.app
fi
rm -rf "$ICON_DIR" && mkdir -p "$ICON_DIR"
"$BIN" --render-icon "$ICON_DIR"
if [ "$TEST_BUILD" = 1 ]; then
  # Recolor the grey sphere of the icon mark to orange (the blue spark stays).
  for png in "$ICON_DIR"/AppIcon.icon/Assets/*.png; do
    swift scripts/tint-icon.swift "$png" "$png.tmp" && mv "$png.tmp" "$png"
  done
fi
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$ICON_DIR/AppIcon.icns"
# Icon Composer icon (macOS 26+): Liquid Glass with light, dark and tinted appearances,
# compiled into Assets.car. AppIcon.icns stays as the fallback for older macOS.
mkdir -p "$ICON_DIR/car"
if ! xcrun actool "$ICON_DIR/AppIcon.icon" --compile "$ICON_DIR/car" --platform macosx \
  --minimum-deployment-target 15.0 --app-icon AppIcon \
  --output-partial-info-plist "$ICON_DIR/partial.plist" > "$ICON_DIR/actool.log" 2>&1 \
  || [ ! -f "$ICON_DIR/car/Assets.car" ]; then
  cat "$ICON_DIR/actool.log" >&2
  echo "actool did not produce Assets.car" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Prune"
# Sparkle (auto-updates) is a dynamic framework; Package.swift adds the @executable_path/../Frameworks rpath.
mkdir -p "$APP/Contents/Frameworks"
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ "$TEST_BUILD" = 1 ]; then
  # The test app has its own identity and no update feed, so it never replaces or updates from the release.
  PB=/usr/libexec/PlistBuddy
  $PB -c "Set :CFBundleName PruneTest" -c "Set :CFBundleDisplayName PruneTest" \
      -c "Set :CFBundleIdentifier com.example.prune.test" "$APP/Contents/Info.plist"
  $PB -c "Delete :SUFeedURL" "$APP/Contents/Info.plist" 2>/dev/null || true
  $PB -c "Set :CFBundleVersion 10.$(date +%s)" "$APP/Contents/Info.plist"
fi
cp "$ICON_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ICON_DIR/car/Assets.car" "$APP/Contents/Resources/Assets.car"
# Localizations (English source, Russian translation).
cp -R Resources/en.lproj Resources/ru.lproj Resources/uk.lproj "$APP/Contents/Resources/"
# A stable identity keeps macOS privacy grants (Documents, Full Disk Access) across rebuilds;
# ad-hoc signatures change every build, so macOS asks again each time.
SIGN_ID="${PRUNE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk '/Apple Development|Developer ID Application/ {print $2; exit}')}"
# Nested code first (Sparkle's XPC services, Autoupdate and Updater.app, then the framework, then the app).
# Developer ID builds get the hardened runtime and a secure timestamp, which notarization requires.
CODESIGN_OPTS=()
if [ -n "$SIGN_ID" ] && security find-identity -v -p codesigning 2>/dev/null | grep "$SIGN_ID" | grep -q "Developer ID"; then
  CODESIGN_OPTS=(--options runtime --timestamp)
fi
sign_code() { codesign --force --sign "${SIGN_ID:--}" ${CODESIGN_OPTS[@]+"${CODESIGN_OPTS[@]}"} "$1" >/dev/null; }
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for item in "$SPARKLE"/XPCServices/*.xpc "$SPARKLE/Autoupdate" "$SPARKLE/Updater.app"; do
  [ -e "$item" ] && sign_code "$item"
done
sign_code "$APP/Contents/Frameworks/Sparkle.framework"
sign_code "$APP"
if [ -n "$SIGN_ID" ]; then echo "Signed with a stable identity"; else echo "Signed ad-hoc (no identity found)"; fi

echo "Built $APP"
