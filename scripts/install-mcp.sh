#!/usr/bin/env bash
set -euo pipefail
umask 077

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

python3 - "$APP_SERVER" "$LIBRARY" "$CACHE" "$SETTINGS" <<'PY'
import json, os, re, sys, tempfile
from pathlib import Path
try:
    import tomllib
except ImportError:
    try:
        import tomli as tomllib
    except ImportError:
        raise SystemExit("配置未修改。请使用 Python 3.11 或更高版本，或安装 tomli。")

command, library, cache, settings = sys.argv[1:]
entry = {"command": command, "args": ["--mcp", "--library", library, "--cache-dir", cache, "--nas-settings-root", settings]}
codex = Path.home() / ".codex/config.toml"
gemini = Path.home() / ".gemini/config/mcp_config.json"
originals = {p: p.read_bytes() if p.exists() else None for p in [codex, gemini]}
text = (originals[codex] or b"").decode()
try:
    expected = tomllib.loads(text)
    expected.setdefault("mcp_servers", {})["lumina"] = entry
    config = json.loads(originals[gemini] if originals[gemini] is not None else b"{}")
    config.setdefault("mcpServers", {})["lumina"] = entry
except (ValueError, AttributeError, TypeError) as exc:
    raise SystemExit(f"原配置格式有误，未修改文件。{exc}")

# Preserve comments and formatting outside our table. Never write unless the
# parsed result matches the original configuration with only Lumina replaced.
table = re.compile(r'''(?m)^[ \t]*\[[ \t]*(?:mcp_servers|"mcp_servers"|'mcp_servers')[ \t]*\.[ \t]*(?:lumina|"lumina"|'lumina')[ \t]*\][ \t]*(?:#[^\n]*)?$''')
match = table.search(text)
if match:
    following = re.compile(r"(?m)^[ \t]*\[").search(text, match.end())
    text = text[:match.start()] + (text[following.start():] if following else "")
text = text.rstrip() + "\n\n[mcp_servers.lumina]\n" + "".join(
    f"{k} = {json.dumps(v, ensure_ascii=False)}\n" for k, v in entry.items())
output = {codex: text.encode(), gemini: (json.dumps(config, ensure_ascii=False, indent=2) + "\n").encode()}
try:
    if tomllib.loads(text) != expected or json.loads(output[gemini]) != config:
        raise ValueError("存在不兼容的配置项")
except ValueError as exc:
    raise SystemExit(f"新配置验证失败，未修改文件。{exc}")

def atomic(path, data):
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)

for path, old in originals.items():
    backup = path.with_name(path.name + ".lumina-backup")
    if backup.is_symlink() or path.is_symlink():
        raise SystemExit("配置或备份为符号链接，未替换文件。")
    if backup.exists():
        backup.chmod(0o600)
    elif old is not None:
        atomic(backup, old)

written = []
try:
    for path, data in output.items():
        if (path.read_bytes() if path.exists() else None) != originals[path]:
            raise SystemExit("配置已被其他程序修改，请重新运行安装器。")
        atomic(path, data)
        written.append(path)
except BaseException:
    for path in reversed(written):
        if originals[path] is None:
            path.unlink(missing_ok=True)
        else:
            atomic(path, originals[path])
    raise
PY

echo "Lumina MCP 已配置"
echo "  素材库: $LIBRARY"
echo "  缓存:   $CACHE"
echo "  Codex:  $HOME/.codex/config.toml"
echo "  Antigravity: $HOME/.gemini/config/mcp_config.json"
echo "请完全退出并重新打开 Codex 和 Antigravity。"
