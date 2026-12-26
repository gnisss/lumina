#!/usr/bin/env python3
"""Offline checks for Git snapshots, commit metadata and release files."""
import argparse
import os
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from urllib.parse import unquote


def git(*args):
    return subprocess.check_output(["git", *args])


def require(ok, reason):
    if not ok:
        raise SystemExit("隐私检查未通过 · " + reason)


def info(name):
    path = Path(os.fsdecode(git("rev-parse", "--git-common-dir").strip())) / "info" / name
    return path.read_text(encoding="utf-8").strip() if path.is_file() else ""


# Machine-specific strings belong only in .git/info/lumina-private.
local = tuple(v.encode() for v in info("lumina-private").splitlines() if v)
rules = {
    "本机路径": rb"/(?:Users|Volumes|home)/[^/\s\"'<>]+|[a-zA-Z]:[\\/]Users[\\/]",
    "私人邮箱": rb"(?i)\b[\w.%+-]{1,64}@(?!users\.noreply\.github\.com\b|example\.(?:org|com)\b)[a-z0-9.-]+\.[a-z]{2,}\b",
    "令牌或私钥": rb"gh[pousr]_[\w]{24,}|github_pat_[\w]{24,}|sk-[a-zA-Z0-9_-]{20,}|AIza[\w-]{32,}|AKIA[A-Z0-9]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|(?i:bearer\s+[a-z0-9._%+/-]{18,})",
    "硬编码密钥": rb"""(?i)\b(?:api[_-]?key|access[_-]?token|token|password|secret)["']?\s*[:=]\s*["'][a-z0-9_=.+/-]{16,}["']""",
    "内网地址": rb"\b(?:192\.168|10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}\b",
}
rules = {label: re.compile(pattern) for label, pattern in rules.items()}
private_name = re.compile(r"(?i)(^|/)(?:\.lumina|\.env(?:\..*)?|\.DS_Store|api_token|id_rsa|id_ed25519|secrets?|\.git|\.ssh|folders\.json|.*\.(?:sqlite3?|db|log|pem|key|p12|pfx|mobileprovision|bundle))(/|$)")


def scan(data, label, source=""):
    if len(data) < 2_000_000 and b"\0" not in data:
        data = unquote(data.decode("utf-8", "replace")).encode()
    if source == "crates/lumina-server/src/http_api.rs":
        # The server tests must continue rejecting private address examples.
        data = data.replace(b'"http://10.' b'0.0.1/x"', b'').replace(b'"http://192.' b'168.1.5/x"', b'')
    if source == "crates/lumina-server/src/http_api/video_jobs.rs":
        data = data.replace(b'https://user:pw' b'@youtube.com/watch?v=x', b'')
    require(not any(value in data for value in local), label + " 含本机禁止公开的内容")
    for kind, pattern in rules.items():
        match = pattern.search(data)
        if match:
            line = data.count(b"\n", 0, match.start()) + 1
            require(False, f"{label} 第 {line} 行命中{kind}")


def filename(path):
    require(not private_name.search(path), "发现配置、数据库或密钥文件")
    scan(path.encode(), "文件名")


def identity(data):
    require(re.search(rb"<[a-zA-Z0-9+_-]+@users\.noreply\.github\.com>", data), "请使用 GitHub 隐私邮箱")
    scan(data, "提交身份")


def tree(ref, seen):
    for record in git("ls-tree", "-rz", ref).split(b"\0"):
        if not record:
            continue
        entry, raw = record.split(b"\t", 1)
        mode, kind, oid = entry.split()
        name = raw.decode()
        filename(name)
        require(mode in (b"100644", b"100755") and kind == b"blob", "请检查链接或子模块")
        if (name, oid) not in seen:
            seen.add((name, oid))
            data = git("cat-file", "blob", oid)
            require(b"\0" not in data or name == "macos/Resources/AppIcon.icns", "发现未经检查的二进制文件")
            scan(data, name, name)


def history(refs):
    seen = set()
    root = info("lumina-root")
    for ref in refs:
        if git("cat-file", "-t", ref).strip() == b"tag":
            scan(git("cat-file", "tag", ref), "标签")
        if root:
            roots = git("rev-list", "--max-parents=0", ref).decode().splitlines()
            require(roots == [root], "分支包含其他仓库历史")
    for rev in git("rev-list", *refs).splitlines():
        raw = git("cat-file", "commit", rev)
        for line in raw.partition(b"\n\n")[0].splitlines():
            if line.startswith((b"author ", b"committer ")):
                identity(line)
        scan(raw, "提交记录")
        tree(rev, seen)


def artifact(path):
    filename(path.name)
    if path.suffix == ".zip":
        with zipfile.ZipFile(path) as z:
            scan(z.comment, "ZIP 注释")
            for item in z.infolist():
                filename(item.filename)
                require(".." not in Path(item.filename).parts and not item.filename.startswith("/"), "ZIP 路径异常")
                scan(z.read(item) + item.extra + item.comment, item.filename)
    elif path.suffix == ".dmg":
        with tempfile.TemporaryDirectory() as mount:
            subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                            "-mountpoint", mount, str(path.resolve())], check=True, stdout=subprocess.DEVNULL)
            try:
                for p in Path(mount).rglob("*"):
                    name = str(p.relative_to(mount))
                    filename(name)
                    if p.is_symlink():
                        require(name == "Applications" and os.readlink(p) == "/Applications", "DMG 链接异常")
                    elif p.is_file():
                        data = p.read_bytes()
                        if name.startswith("Lumina.app/Contents/Resources/video-tools/"):
                            # Vendored tools contain upstream credits and example addresses.
                            require(not any(v in data for v in local), "第三方工具含本机禁止公开的内容")
                        else:
                            if name.endswith("/MacOS/lumina-server"):
                                data = data.replace(b"appro" b"@openssl.org", b"")
                                # Rust packs public_error's two redaction prefixes and
                                # diagnostics together. Restore the string boundary only
                                # for this exact sequence, not for arbitrary user paths.
                                prefix = "再重试。/Volumes//Users/".encode()
                                message = "素材库读写失败，请检查共享连接、文件和访问权限".encode()
                                data = data.replace(prefix + message, prefix + b"\n" + message)
                            scan(data, name)
            finally:
                subprocess.run(["hdiutil", "detach", mount], check=True, stdout=subprocess.DEVNULL)
    else:
        scan(path.read_bytes(), path.name)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["index", "message", "push", "history", "files"])
    parser.add_argument("args", nargs="*")
    opt = parser.parse_args()
    if opt.mode == "index":
        for role in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
            identity(git("var", role))
        tree(git("write-tree").strip(), set())
    elif opt.mode == "message":
        scan(Path(opt.args[0]).read_bytes(), "提交信息")
    elif opt.mode == "push":
        refs = []
        for line in sys.stdin:
            _, oid, dest, _ = line.split()
            if oid.strip("0"):
                scan(dest.encode(), "远程引用")
                refs.append(oid)
        if refs:
            history(refs)
    elif opt.mode == "history":
        history(opt.args or ["HEAD"])
    else:
        require(opt.args, "未选择发布文件")
        for arg in opt.args:
            artifact(Path(arg))
    print("隐私检查通过 · " + opt.mode)


if __name__ == "__main__":
    main()
