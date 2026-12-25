#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
EXT_DIR="$ROOT_DIR/browser-extension"
DIST_DIR="${LUMINA_DIST_DIR:-$ROOT_DIR/dist}"

if [[ ! -f "$EXT_DIR/manifest.json" ]]; then
  echo "browser-extension/manifest.json not found" >&2
  exit 1
fi

VERSION="$(python3 - "$EXT_DIR/manifest.json" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as f:
    print(json.load(f)["version"])
PY
)"

PACKAGE_NAME="Lumina-Browser-Extension-${VERSION}"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

mkdir -p "$DIST_DIR" "$STAGE_DIR/$PACKAGE_NAME"
cp -R "$EXT_DIR"/. "$STAGE_DIR/$PACKAGE_NAME/"

ZIP_PATH="$DIST_DIR/${PACKAGE_NAME}.zip"
rm -f "$ZIP_PATH"
(cd "$STAGE_DIR" && zip -qr -X "$ZIP_PATH" "$PACKAGE_NAME")

python3 "$ROOT_DIR/scripts/privacy.py" files "$ZIP_PATH"
echo "Browser extension ZIP ready: $ZIP_PATH"
