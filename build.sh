#!/bin/zsh
# Builds LogoGlow.app (menu bar app + bundled logoglow CLI) into ~/Applications and opens it.
set -e
cd "$(dirname "$0")"
APP=${APP:-~/Applications/LogoGlow.app}
mkdir -p .build
clang -O2 -fobjc-arc -framework Foundation main.m -o .build/logoglow-cli
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 App/LogoGlow.swift -o .build/LogoGlow
pkill -x LogoGlow 2>/dev/null || true
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/LogoGlow "$APP/Contents/MacOS/LogoGlow"
cp .build/logoglow-cli "$APP/Contents/Resources/logoglow"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.logoglow.app</string>
  <key>CFBundleName</key><string>LogoGlow</string>
  <key>CFBundleExecutable</key><string>LogoGlow</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>LogoGlow listens to what's playing so the logo can pulse to the beat. Audio never leaves your Mac.</string>
</dict></plist>
PLIST
# A stable signing identity keeps the audio permission across rebuilds; ad-hoc otherwise.
SIGN_ID=$(security find-identity -v -p codesigning | grep -m1 "Apple Development" | awk '{print $2}')
codesign --force -s "${SIGN_ID:--}" "$APP/Contents/Resources/logoglow"
codesign --force -s "${SIGN_ID:--}" "$APP"
echo "built $APP"
[[ "$1" == "--no-open" ]] || open "$APP"
