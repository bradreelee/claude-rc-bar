#!/bin/zsh
# Builds the app and installs it to /Applications/Claude RC.app.
# --no-install only builds ./Claude RC.app (used by the Homebrew formula).
set -euo pipefail
cd "$(dirname "$0")"

INSTALL=1
[[ "${1:-}" == "--no-install" ]] && INSTALL=0

APP="Claude RC.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

# Pin the deployment target: by default swiftc may target a newer macOS than the one installed, and launch fails with -10825.
swiftc -O -enable-bare-slash-regex -target arm64-apple-macos13.0 main.swift -o "$APP/Contents/MacOS/ClaudeRC"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Claude RC</string>
  <key>CFBundleIdentifier</key><string>local.claude-rc-bar</string>
  <key>CFBundleExecutable</key><string>ClaudeRC</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Claude RC opens Terminal for steps you need to answer yourself, such as logging in or trusting a folder.</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"

if (( ! INSTALL )); then
  echo "built $PWD/$APP"
  exit 0
fi

pkill -x ClaudeRC 2>/dev/null && sleep 2 || true
rm -rf "/Applications/$APP"
cp -R "$APP" "/Applications/$APP"
echo "installed /Applications/$APP"
