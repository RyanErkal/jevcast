#!/bin/bash
# Builds "dist/Jevcast.app".
#   SIGNING_IDENTITY  codesign identity. The default is the first "Apple Development" identity in the
#                     keychain, so macOS keeps Accessibility and Microphone access across rebuilds.
#                     With none, or with "-", the build is signed ad hoc and access must be granted again
#                     after each rebuild.
#   ARCHS             "arm64 x86_64" (the default, universal), or one architecture for a faster local build.
set -euo pipefail
cd "$(dirname "$0")/.."
# Must match Sources/JevLauncher/AppIdentity.swift. AppIdentityTests checks this.
APP_NAME="Jevcast"
BUNDLE_ID="com.ryanerkal.jevlauncher"
EXECUTABLE="JevLauncher"
RUNNER="jevcast-runner"
RUNNER_LABEL="com.ryanerkal.jevlauncher.runner"
source scripts/version.env
DEV_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)"
IDENTITY="${SIGNING_IDENTITY:-${DEV_IDENTITY:--}}"
BUILD_FLAGS=(-c release)
for arch in ${ARCHS:-arm64 x86_64}; do BUILD_FLAGS+=(--arch "$arch"); done

# libghostty for the Terminal window, built once from pinned Ghostty source.
scripts/ghosttykit.sh
swift build "${BUILD_FLAGS[@]}"
BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"

# Assemble beside dist, then swap the finished bundle in. A running copy keeps
# its old files, so a rebuild never changes a binary under a live process.
mkdir -p dist
# Absolute: actool runs in a shared helper that can resolve relative paths against another folder.
STAGE="$(mktemp -d "$PWD/dist/.stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/$APP_NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
# SwiftPM can stamp the deployment target as the SDK version. That makes macOS 26
# draw standard windows in the old style. Update the load command before signing;
# SwiftPM's -Xlinker handling differs between Xcode 26 and 27.
xcrun vtool -set-build-version macos 14.0 "$(xcrun --show-sdk-version)" -replace \
  -output "$APP/Contents/MacOS/$EXECUTABLE" "$BIN_DIR/$EXECUTABLE"
chmod 755 "$APP/Contents/MacOS/$EXECUTABLE"
# The background automation runner. SMAppService registers it from the LaunchAgents plist.
xcrun vtool -set-build-version macos 14.0 "$(xcrun --show-sdk-version)" -replace \
  -output "$APP/Contents/MacOS/$RUNNER" "$BIN_DIR/$RUNNER"
chmod 755 "$APP/Contents/MacOS/$RUNNER"
cp scripts/runner-agent.plist "$APP/Contents/Library/LaunchAgents/$RUNNER_LABEL.plist"
# libghostty is linked in; its MIT license travels with the app.
mkdir -p "$APP/Contents/Resources/Licenses"
cp Vendor/GhosttyKit-LICENSE.txt "$APP/Contents/Resources/Licenses/Ghostty.txt"
plutil -lint -s "$APP/Contents/Library/LaunchAgents/$RUNNER_LABEL.plist"
# macOS 26 draws the Icon Composer bundle as a Liquid Glass icon. actool also writes an
# AppIcon.icns fallback for older systems. Without actool (no Xcode), ship the static .icns.
if [ -d Resources/AppIcon.icon ] && xcrun --find actool >/dev/null 2>&1; then
  # Absolute: actool runs in a shared daemon, which reads a relative path from its own folder.
  ICON_OUT="$STAGE/icon"
  mkdir -p "$ICON_OUT"
  xcrun actool "$(pwd)/Resources/AppIcon.icon" --compile "$ICON_OUT" --platform macosx --minimum-deployment-target 14.0 \
    --app-icon AppIcon --target-device mac --output-partial-info-plist "$ICON_OUT/partial.plist" >/dev/null
  cp "$ICON_OUT/Assets.car" "$ICON_OUT/AppIcon.icns" "$APP/Contents/Resources/"
else
  echo "actool not found; using Resources/AppIcon.icns" >&2
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>$APP_NAME</string>
<key>CFBundleDisplayName</key><string>$APP_NAME</string>
<key>CFBundleExecutable</key><string>$EXECUTABLE</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSApplicationSupportsSecureRestorableState</key><true/>
<key>NSHumanReadableCopyright</key><string>© 2026 Ryan Erkal. MIT License.</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSMicrophoneUsageDescription</key><string>Transcribe your voice while the launcher is listening or while you use your dictation shortcut. Audio is not saved.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Turn spoken launcher commands into text using on-device speech recognition.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>List your events, join calls, and add, change, or delete events when you ask.</string>
<key>NSRemindersFullAccessUsageDescription</key><string>List, complete, and add reminders from the launcher.</string>
<key>NSContactsUsageDescription</key><string>Find people so you can email, message, or call them from the launcher.</string>
<key>NSAppleEventsUsageDescription</key><string>Read and switch browser tabs, and read and act on Mail messages, only when you ask.</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>Email address</string>
<key>CFBundleTypeRole</key><string>Editor</string>
<key>CFBundleURLSchemes</key><array><string>mailto</string></array>
</dict></array>
</dict></plist>
PLIST
if [ -f "$APP/Contents/Resources/Assets.car" ]; then
  plutil -insert CFBundleIconName -string AppIcon "$APP/Contents/Info.plist"
fi
plutil -lint -s "$APP/Contents/Info.plist"
SIGN_FLAGS=(--force --sign "$IDENTITY" --options runtime --entitlements scripts/entitlements.plist)
# Notarization needs a secure timestamp. Only a Developer ID build is notarized.
if [[ "$IDENTITY" == "Developer ID Application:"* ]]; then SIGN_FLAGS+=(--timestamp); fi
# Sign nested code first. The runner needs no entitlements.
RUNNER_SIGN_FLAGS=(--force --sign "$IDENTITY" --options runtime --identifier "$RUNNER_LABEL")
if [[ "$IDENTITY" == "Developer ID Application:"* ]]; then RUNNER_SIGN_FLAGS+=(--timestamp); fi
codesign "${RUNNER_SIGN_FLAGS[@]}" "$APP/Contents/MacOS/$RUNNER"
codesign "${SIGN_FLAGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"
rm -rf "dist/$APP_NAME.app"
mv "$APP" "dist/$APP_NAME.app"
printf '%s\n' "$(pwd)/dist/$APP_NAME.app"
