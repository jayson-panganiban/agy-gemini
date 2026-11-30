#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$REPO_DIR/build"
APP_BUNDLE="$BUILD_DIR/AgyGeminiDaemon.app"
CODESIGN_ID="${CODESIGN_IDENTITY:--}"

cd "$REPO_DIR"
swift build -c release

APP_VERSION="$(sed -n 's/.*public static let version = "\([^"]*\)".*/\1/p' "$REPO_DIR/Sources/AgyGeminiCore/Models.swift" | head -n 1)"
APP_VERSION="${APP_VERSION:-1.0.0}"

BIN_DIR="$(swift build -c release --show-bin-path)"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_DIR/AgyGeminiDaemon" "$APP_BUNDLE/Contents/MacOS/AgyGeminiDaemon"
cp "$BIN_DIR/agy-gemini" "$BUILD_DIR/agy-gemini"
chmod 755 "$APP_BUNDLE/Contents/MacOS/AgyGeminiDaemon" "$BUILD_DIR/agy-gemini"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>AgyGeminiDaemon</string>
  <key>CFBundleIdentifier</key>
  <string>local.agy-gemini.daemon</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>AgyGeminiDaemon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign "$CODESIGN_ID" "$APP_BUNDLE"
codesign --force --sign "$CODESIGN_ID" "$BUILD_DIR/agy-gemini"

echo "Built:"
echo "  Daemon app : $APP_BUNDLE"
echo "  CLI / MCP  : $BUILD_DIR/agy-gemini"
echo "  Signed with: $CODESIGN_ID"
