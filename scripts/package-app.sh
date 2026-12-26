#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Lumina"
VERSION="0.2.10"
BUILD_NUM="24"
BUNDLE_ID="com.lumina.app"
DIST_DIR="${LUMINA_DIST_DIR:-$ROOT_DIR/dist}"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
MAKE_DMG=0

if [[ "${1:-}" == "--dmg" ]]; then
  MAKE_DMG=1
fi

echo "==> [1/4] Building lumina-server (release)..."
# Keep build-machine paths out of release binaries and panic/source locations.
# The remapping is intentionally generic so packages built on another Mac do
# not embed that user's home directory either.
BUILD_PATH_REMAP="--remap-path-prefix=$ROOT_DIR=/lumina --remap-path-prefix=$HOME=/build-user"
(cd "$ROOT_DIR" && RUSTFLAGS="${RUSTFLAGS:-} $BUILD_PATH_REMAP" cargo build -p lumina-server --release)

echo "==> [2/4] Building LuminaApp (release)..."
(cd "$ROOT_DIR/macos" && swift build -c release -Xswiftc -warnings-as-errors)

echo "==> [3/4] Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$ROOT_DIR/macos/.build/release/LuminaApp" "$MACOS_DIR/LuminaApp"
cp "$ROOT_DIR/macos/.build/release/LuminaCollectorHost" "$MACOS_DIR/LuminaCollectorHost"
cp "$ROOT_DIR/macos/.build/release/LuminaUpdater" "$MACOS_DIR/LuminaUpdater"
cp "$ROOT_DIR/macos/Resources/UpdatePublicKey.txt" "$RESOURCES_DIR/"
cp "$ROOT_DIR/target/release/lumina-server" "$MACOS_DIR/lumina-server"
chmod +x "$MACOS_DIR/LuminaApp" "$MACOS_DIR/lumina-server"
# Swift's linker debug map records absolute paths to local object files.
xcrun strip -S "$MACOS_DIR/LuminaCollectorHost" "$MACOS_DIR/LuminaApp" "$MACOS_DIR/LuminaUpdater"

bash "$ROOT_DIR/scripts/bundle-video-tools.sh" "$RESOURCES_DIR/video-tools"

# Optional bundled icon & browser extension convenience copy
if [[ -f "$ROOT_DIR/macos/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/macos/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
if [[ -d "$ROOT_DIR/browser-extension" ]]; then
  mkdir -p "$RESOURCES_DIR/browser-extension"
  rsync -a --delete --exclude '.DS_Store' --exclude '*.log' --exclude '*.tmp' \
    "$ROOT_DIR/browser-extension/" "$RESOURCES_DIR/browser-extension/"
fi
if [[ -f "$ROOT_DIR/scripts/install-mcp.sh" ]]; then
  cp "$ROOT_DIR/scripts/install-mcp.sh" "$RESOURCES_DIR/install-mcp.sh"
  chmod +x "$RESOURCES_DIR/install-mcp.sh"
fi

cat > "$CONTENTS/PkgInfo" <<'EOF'
APPL????
EOF

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>LuminaApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>com.lumina.app.asset</string>
      <key>CFBundleURLSchemes</key>
      <array><string>lumina</string></array>
    </dict>
  </array>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUM}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.graphics-design</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 Lumina. MIT License.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
  <key>NSNetworkVolumesUsageDescription</key>
  <string>Lumina 需要读写你选择的 NAS 共享文件夹以保存和整理素材。</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Lumina 需要连接本机采集服务、局域网内的素材库与 NAS 共享目录。</string>
</dict>
</plist>
EOF

# Sign after stripping and bundling resources, including the nested server.
codesign --force --sign - "$MACOS_DIR/lumina-server"
codesign --force --sign - "$MACOS_DIR/LuminaCollectorHost"
codesign --force --sign - "$MACOS_DIR/LuminaUpdater"
codesign --force --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

if [[ "$MAKE_DMG" -eq 1 ]]; then
  echo "==> [4/4] Creating DMG installer..."
  DMG_STAGE="$(mktemp -d)"
  DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-arm64.dmg"
  rm -f "$DMG_PATH"
  cp -R "$APP_BUNDLE" "$DMG_STAGE/"
  ln -s /Applications "$DMG_STAGE/Applications"
  hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH"
  rm -rf "$DMG_STAGE"
  rm -f "$DMG_PATH.sig" "$DIST_DIR/Lumina-update.json"
  if [[ -f "$HOME/Library/Application Support/LuminaRelease/update.key" ]]; then
    swift "$ROOT_DIR/scripts/sign-update.swift" "$DMG_PATH" "$(cat "$RESOURCES_DIR/UpdatePublicKey.txt")"
    python3 - "$DMG_PATH" "$VERSION" <<'PYTHON'
import hashlib, json, os, pathlib, sys
image = pathlib.Path(sys.argv[1])
signature = image.with_suffix(".dmg.sig")
notes = os.environ.get("LUMINA_RELEASE_NOTES_FILE")
manifest = {
    "tag_name": "v" + sys.argv[2], "draft": False, "prerelease": False,
    "body": pathlib.Path(notes).read_text(encoding="utf-8")[:5000] if notes else "",
    "assets": [
        {"name": image.name, "state": "uploaded", "size": image.stat().st_size,
         "digest": "sha256:" + hashlib.sha256(image.read_bytes()).hexdigest()},
        {"name": signature.name, "state": "uploaded", "size": signature.stat().st_size},
    ],
}
image.with_name("Lumina-update.json").write_text(json.dumps(manifest, ensure_ascii=False), encoding="utf-8")
PYTHON
  else
    echo "No release signing key. DMG is for manual installation only."
  fi
  python3 "$ROOT_DIR/scripts/privacy.py" files "$DMG_PATH"
  if [[ -f "$DMG_PATH.sig" ]]; then
    python3 "$ROOT_DIR/scripts/privacy.py" files "$DMG_PATH.sig" "$DIST_DIR/Lumina-update.json"
  fi
  echo "DMG ready: $DMG_PATH"
else
  echo "==> [4/4] Skipped DMG (pass --dmg to build installer image)."
fi

echo "App bundle ready: $APP_BUNDLE"
