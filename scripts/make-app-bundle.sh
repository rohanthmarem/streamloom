#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/.build/StreamLoom.app}"
swift build -c release --package-path "$root" --product StreamLoom >/dev/null
rm -rf "$out"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
cp "$root/.build/release/StreamLoom" "$out/Contents/MacOS/StreamLoom"
cat > "$out/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>dev.streamloom.app</string>
  <key>CFBundleName</key><string>StreamLoom</string>
  <key>CFBundleDisplayName</key><string>StreamLoom</string>
  <key>CFBundleExecutable</key><string>StreamLoom</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>StreamLoom captures the browser window that is playing video so it can upscale, interpolate and grade it on your display.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$out" >/dev/null 2>&1
echo "$out"
