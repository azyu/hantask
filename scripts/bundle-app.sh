#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CONFIG="${1-debug}"
if [[ $# -gt 1 || ( "$CONFIG" != debug && "$CONFIG" != release ) ]]; then
  echo "Usage: $0 [debug|release]" >&2
  exit 2
fi

BUILD_ARGS=()
if [[ "$CONFIG" == "release" ]]; then
  BUILD_ARGS+=(-c release)
fi
if [[ -n "${HANTASK_ARCH:-}" ]]; then
  BUILD_ARGS+=(--arch "$HANTASK_ARCH")
fi

swift build "${BUILD_ARGS[@]}"
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"

DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/HanTask.app"
STAGING_DIR="$DIST_DIR/.HanTask.app.staging.$$"
BACKUP_DIR="$DIST_DIR/.HanTask.app.backup.$$"

cleanup() {
  if [[ ! -e "$APP_DIR" && -d "$BACKUP_DIR" ]]; then
    mv "$BACKUP_DIR" "$APP_DIR"
  fi
  rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGING_DIR/Contents/MacOS"
for executable in HanTaskApp hantaskd hantask; do
  target="$STAGING_DIR/Contents/MacOS/$executable"
  cp "$BIN_DIR/$executable" "$target"
  chmod +x "$target"
  test -x "$target"
done

ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"
test -f "$ICON_SRC"
mkdir -p "$STAGING_DIR/Contents/Resources"
cp "$ICON_SRC" "$STAGING_DIR/Contents/Resources/AppIcon.icns"

cat > "$STAGING_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>ko</string>
	<key>CFBundleExecutable</key>
	<string>HanTaskApp</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>io.github.azyu.HanTask</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>HanTask</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${HANTASK_VERSION:-0.0.1}</string>
	<key>CFBundleVersion</key>
	<string>${HANTASK_BUILD:-1}</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
</dict>
</plist>
PLIST

plutil -lint "$STAGING_DIR/Contents/Info.plist"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
if [[ "$CODESIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$STAGING_DIR"
else
  codesign --force --deep --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$STAGING_DIR"
fi
codesign --verify --deep --strict "$STAGING_DIR"

if [[ -e "$APP_DIR" ]]; then
  mv "$APP_DIR" "$BACKUP_DIR"
fi
mv "$STAGING_DIR" "$APP_DIR"
rm -rf "$BACKUP_DIR"

echo "Bundled: $APP_DIR ($CONFIG)"
