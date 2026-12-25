#!/usr/bin/env bash
set -euo pipefail

# Installs Lumina's stdio MCP entry in Codex and Antigravity without requiring
# either client to be edited by hand. The NAS share must already be mounted.

APP_SERVER="${LUMINA_APP_SERVER:-/Applications/Lumina.app/Contents/MacOS/lumina-server}"
DEFAULT_CACHE="$HOME/Library/Caches/Lumina/mcp"
DEFAULT_SETTINGS="$HOME/Library/Application Support/Lumina/mcp"
LIBRARY="${LUMINA_LIBRARY:-}"

usage() {
  cat <<'EOF'
用法:
  scripts/install-mcp.sh [--library <Lumina素材库目录>]

说明:
  自动配置 Codex (~/.codex/config.toml) 和 Antigravity
  (~/.gemini/config/mcp_config.json)。NAS 共享必须先在 Finder 中挂载。
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --library)
      [[ $# -ge 2 ]] || { echo "--library 需要目录参数" >&2; exit 2; }
      LIBRARY="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$LIBRARY" ]]; then
  matches=()
  # Check the share root and its immediate children without walking every asset.
  while IFS= read -r -d '' marker; do
    match="${marker%/.lumina}"
    if [[ -d "$match/assets" ]]; then
      matches+=("$match")
    fi
  done < <(find /Volumes -mindepth 2 -maxdepth 3 -type d -name .lumina -prune -print0 2>/dev/null)
  if [[ ${#matches[@]} -eq 1 ]]; then
    LIBRARY="${matches[0]}"
  elif [[ ${#matches[@]} -gt 1 ]]; then
    echo "发现多个 Lumina 素材库，请明确指定 --library" >&2
    printf '  %s\n' "${matches[@]}" >&2
    exit 1
  else
    echo "未发现已挂载的 Lumina 素材库，请先挂载 NAS，或使用 --library 指定目录" >&2
    exit 1
  fi
fi

LIBRARY="$(cd "$LIBRARY" 2>/dev/null && pwd -P)" || {
  echo "素材库目录不可访问: $LIBRARY" >&2
  exit 1
}
[[ -d "$LIBRARY/assets" ]] || {
  echo "目录不是 Lumina 素材库，缺少 assets/: $LIBRARY" >&2
  exit 1
}
[[ -x "$APP_SERVER" ]] || {
  echo "未找到已安装的 Lumina App: $APP_SERVER" >&2
  exit 1
}

CACHE="${LUMINA_MCP_CACHE:-$DEFAULT_CACHE}"
SETTINGS="${LUMINA_MCP_SETTINGS:-$DEFAULT_SETTINGS}"
mkdir -p "$CACHE" "$SETTINGS/.lumina" "$HOME/.codex" "$HOME/.gemini/config"

python3 - "$HOME/.gemini/config/mcp_config.json" "$APP_SERVER" "$LIBRARY" "$CACHE" "$SETTINGS" <<'PY'
import json
import os
import sys
from pathlib import Path
import tempfile

path, command, library, cache, settings = map(Path, sys.argv[1:])

def write_atomic(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        backup = path.with_name(path.name + ".lumina-backup")
        if not backup.exists():
            backup.write_bytes(path.read_bytes())
    fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temp_name, 0o600)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)

if path.exists():
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise SystemExit(f"Antigravity 配置不是有效 JSON: {exc}")
else:
    data = {}
if not isinstance(data, dict):
    raise SystemExit("Antigravity 配置根节点必须是 JSON 对象")
servers = data.setdefault("mcpServers", {})
if not isinstance(servers, dict):
    raise SystemExit("Antigravity 配置中的 mcpServers 必须是对象")
servers["lumina"] = {
    "command": str(command),
    "args": [
        "--mcp",
        "--library", str(library),
        "--cache-dir", str(cache),
        "--nas-settings-root", str(settings),
    ],
}
write_atomic(path, json.dumps(data, ensure_ascii=False, indent=2) + "\n")
PY

CODEX_CONFIG="$HOME/.codex/config.toml"
touch "$CODEX_CONFIG"
chmod 600 "$CODEX_CONFIG"
python3 - "$CODEX_CONFIG" "$APP_SERVER" "$LIBRARY" "$CACHE" "$SETTINGS" <<'PY'
import re
import sys
import os
import tempfile
from pathlib import Path

path, command, library, cache, settings = map(Path, sys.argv[1:])

def write_atomic(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        backup = path.with_name(path.name + ".lumina-backup")
        if not backup.exists():
            backup.write_bytes(path.read_bytes())
    fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temp_name, 0o600)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)

text = path.read_text(encoding="utf-8")
# Replace only the Lumina table. Other Codex settings and MCP servers remain intact.
text = re.sub(r"(?ms)^\[mcp_servers\.lumina\]\n.*?(?=^\[|\Z)", "", text)
block = "\n[mcp_servers.lumina]\n" + "\n".join([
    f'command = {str(command)!r}',
    "args = [",
    '  "--mcp",',
    f'  "--library", {str(library)!r},',
    f'  "--cache-dir", {str(cache)!r},',
    f'  "--nas-settings-root", {str(settings)!r}',
    "]",
]) + "\n"
write_atomic(path, text.rstrip() + block)
PY

echo "Lumina MCP 已配置"
echo "  素材库: $LIBRARY"
echo "  缓存:   $CACHE"
echo "  Codex:  $HOME/.codex/config.toml"
echo "  Antigravity: $HOME/.gemini/config/mcp_config.json"
echo "请完全退出并重新打开 Codex 和 Antigravity。"
