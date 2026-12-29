#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CONFIG="${1:-debug}"
if [[ "$CONFIG" == "release" ]]; then
  swift build -c release
  BIN_DIR="$(swift build -c release --show-bin-path)"
else
  swift build
  BIN_DIR="$(swift build --show-bin-path)"
fi

APP_DIR="$ROOT_DIR/dist/HanTask.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"

cp "$BIN_DIR/HanTaskApp" "$APP_DIR/Contents/MacOS/HanTaskApp"
cp "$BIN_DIR/hantaskd" "$APP_DIR/Contents/MacOS/hantaskd"
cp "$BIN_DIR/hantask" "$APP_DIR/Contents/MacOS/hantask"
chmod +x "$APP_DIR/Contents/MacOS/HanTaskApp" "$APP_DIR/Contents/MacOS/hantaskd" "$APP_DIR/Contents/MacOS/hantask"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>ko</string>
	<key>CFBundleExecutable</key>
	<string>HanTaskApp</string>
	<key>CFBundleIdentifier</key>
	<string>io.github.azyu.HanTask</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>HanTask</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.2.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
</dict>
</plist>
PLIST

echo "Bundled: $APP_DIR"
