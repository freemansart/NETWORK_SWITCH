#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-debug}"

case "$CONFIG" in
  debug|release) ;;
  *)
    echo "Usage: $0 [debug|release]"
    exit 1
    ;;
esac

cd "$ROOT_DIR"

LOCAL_HOME="$ROOT_DIR/.swift-home"
LOCAL_CLANG_CACHE="$ROOT_DIR/.build/clang-module-cache"
LOCAL_SWIFTPM_CACHE="$ROOT_DIR/.build/swiftpm-module-cache"
mkdir -p "$LOCAL_HOME/Library/Caches" "$LOCAL_HOME/Library/org.swift.swiftpm" "$LOCAL_HOME/.cache/clang/ModuleCache"
mkdir -p "$LOCAL_CLANG_CACHE" "$LOCAL_SWIFTPM_CACHE"

export HOME="$LOCAL_HOME"
export CLANG_MODULE_CACHE_PATH="$LOCAL_CLANG_CACHE"
export SWIFTPM_MODULECACHE_OVERRIDE="$LOCAL_SWIFTPM_CACHE"

if [[ "$CONFIG" == "release" ]]; then
  swift build --disable-sandbox -c release
  BIN_PATH="$ROOT_DIR/.build/release/NetworkSwitch"
else
  swift build --disable-sandbox
  BIN_PATH="$ROOT_DIR/.build/debug/NetworkSwitch"
fi

APP_DIR="$ROOT_DIR/dist/NetworkSwitch.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
ICON_SOURCE_PNG="$ROOT_DIR/network-131.png"
ICONSET_DIR="$ROOT_DIR/.build/AppIcon.iconset"
ICON_ICNS="$RESOURCES_DIR/AppIcon.icns"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/NetworkSwitch"
chmod +x "$MACOS_DIR/NetworkSwitch"

if [[ -f "$ICON_SOURCE_PNG" ]]; then
  rm -rf "$ICONSET_DIR"
  mkdir -p "$ICONSET_DIR"

  # Build standard macOS iconset sizes from source PNG.
  sips -z 16 16     "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
  sips -z 32 32     "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
  sips -z 32 32     "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
  sips -z 64 64     "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
  sips -z 128 128   "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
  sips -z 256 256   "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
  sips -z 512 512   "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
  sips -z 1024 1024 "$ICON_SOURCE_PNG" --out "$ICONSET_DIR/icon_512x512@2x.png" >/dev/null

  iconutil -c icns "$ICONSET_DIR" -o "$ICON_ICNS"
fi

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>NetworkSwitch</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.networkswitch.menubar</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>NetworkSwitch</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

echo "Created app bundle:"
echo "$APP_DIR"
echo
echo "Run without Terminal window:"
echo "open \"$APP_DIR\""
