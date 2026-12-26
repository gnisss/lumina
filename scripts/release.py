#!/usr/bin/env python3
"""Create a checked GitHub release draft. Publication remains an explicit step."""
import hashlib
import json
import os
import re
import subprocess
import zipfile
from pathlib import Path

from privacy import artifact, git, history, require


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def main():
    require(not git("status", "--porcelain").strip(), "请先提交待发布的更改")
    dist = Path(os.environ.get("LUMINA_DIST_DIR", "dist"))
    manifest = dist / "Lumina-update.json"
    artifact(manifest)
    meta = json.loads(manifest.read_bytes())
    tag = meta["tag_name"]
    ext = json.loads(Path("browser-extension/manifest.json").read_bytes())["version"]
    for version in (tag.removeprefix("v"), ext):
        require(re.fullmatch(r"\d+\.\d+\.\d+", version), "版本号格式错误")
    require(tag.startswith("v") and not meta["draft"] and not meta["prerelease"], "请检查发布清单")
    head = git("rev-parse", "HEAD").decode().strip()
    require(git("rev-parse", f"refs/tags/{tag}^{{commit}}").decode().strip() == head, "版本标签与当前提交不一致")
    history(["refs/tags/" + tag])
    image = dist / f"Lumina-{tag[1:]}-arm64.dmg"
    sig = image.with_suffix(".dmg.sig")
    package = dist / f"Lumina-Browser-Extension-{ext}.zip"
    files = [image, sig, package, manifest]
    digest = {}
    for f in files:
        require(f.is_file() and not f.is_symlink(), "缺少发布附件或附件为链接")
        if f != manifest:
            artifact(f)
        digest[f.name] = "sha256:" + hashlib.sha256(f.read_bytes()).hexdigest()
    expected = {a["name"]: a for a in meta["assets"]}
    require(expected[image.name]["digest"] == digest[image.name]
            and expected[image.name]["size"] == image.stat().st_size
            and expected[sig.name]["size"] == sig.stat().st_size == 64, "清单与签名文件不匹配")
    subprocess.run(["swift", "scripts/verify-update.swift", str(image), str(sig)], check=True)
    prefix = package.stem + "/"
    with zipfile.ZipFile(package) as archive:
        files_in_zip = [name for name in archive.namelist() if not name.endswith("/")]
        sources = {prefix + p.relative_to("browser-extension").as_posix(): p
                   for p in map(Path, git("ls-files", "browser-extension").decode().splitlines())}
        require(sorted(files_in_zip) == sorted(sources) and all(
            archive.read(name) == path.read_bytes() for name, path in sources.items()), "插件包与当前提交不一致")
    gh("release", "create", tag, "--draft", "--verify-tag", "--target", head,
       "--title", "Lumina " + tag, "--notes", meta.get("body") or "", *map(str, files))
    result = json.loads(gh("release", "view", tag, "--json", "assets,isDraft,targetCommitish"))
    require(result["isDraft"] and result["targetCommitish"] == head
            and {a["name"]: a["digest"] for a in result["assets"]} == digest, "远端草稿校验失败，请勿发布")
    print("草稿及远端附件校验通过", tag)


if __name__ == "__main__":
    main()
