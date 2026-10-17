#!/usr/bin/env bash
# Builds the CLI and assembles a double-clickable Finder Lite.app.
# No Xcode project, no signing identity, no dependencies beyond the Swift toolchain.
set -euo pipefail

cd "$(dirname "$0")"
APP_NAME="Finder Lite"
BUNDLE_ID="xyz.dailybuild.finderlite"
VERSION="${VERSION:-1.1.2}"
BUILD_DIR="$(swift build -c release --show-bin-path)"
DIST="dist"
APP="$DIST/$APP_NAME.app"

# The macOS 27 beta command line tools cannot compile SwiftUI's @State macro (the SwiftUIMacros
# plugin is missing from the 27 SDK), so fall back to the newest installed SDK that builds.
SDK_FLAG=()
printf 'import SwiftUI\nstruct V: View { @State var x = 0; var body: some View { EmptyView() } }\n' > /tmp/swiftui-state-probe.swift
if ! swiftc -typecheck /tmp/swiftui-state-probe.swift >/dev/null 2>&1; then
  for sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX15*.sdk; do
    if [ -d "$sdk" ] && swiftc -sdk "$sdk" -typecheck /tmp/swiftui-state-probe.swift >/dev/null 2>&1; then
      echo "==> default SDK cannot compile SwiftUI @State, using $sdk"
      SDK_FLAG=(--sdk "$sdk")
      break
    fi
  done
fi

echo "==> building (release)"
# ${VAR[@]+...} because bash 3.2, the macOS default, calls an empty array under `set -u` unbound.
swift build -c release ${SDK_FLAG[@]+"${SDK_FLAG[@]}"}

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"

cp "$BUILD_DIR/finder-lite" "$APP/Contents/MacOS/finder-lite"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# The official llama.cpp xcframework ships a dynamic framework; it travels with the app.
if [ -d "$BUILD_DIR/llama.framework" ]; then
  cp -R "$BUILD_DIR/llama.framework" "$APP/Contents/Frameworks/"
else
  echo "!! llama.framework not found next to the binary; the app will not launch" >&2
  exit 1
fi

# Point the loader at the bundled framework instead of the build directory.
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/finder-lite" 2>/dev/null || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>finder-lite</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>MIT licensed. Built By Harish Kotra</string>
</dict>
</plist>
PLIST

# Ad-hoc signature: enough to run on this machine. Not notarised, on purpose (see README).
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "note: ad-hoc codesign skipped"

echo
echo "app:     $APP"
echo "cli:     $BUILD_DIR/finder-lite"
echo "size:    $(du -sh "$APP" | cut -f1)"
echo
echo "First run on a Mac that downloaded this: right-click the app, Open, then Open again."
echo "Or from a terminal:  xattr -dr com.apple.quarantine \"$APP\""
