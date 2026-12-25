#!/usr/bin/env bash
set -euo pipefail
# Apple Silicon release tools. Verify cached files too, and never download code at runtime.
dest="${1:?missing tools destination}"
cache="$(cd "$(dirname "$0")/.." && pwd)/.build/video-tools"
mkdir -p "$dest" "$cache"
cd "$cache"
fetch() {
  local file="$1" hash="$2" url="$3"
  if ! echo "$hash  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl --proto '=https' -fsSL --retry 3 --retry-all-errors --max-time 300 "$url" -o "$file.part"
    echo "$hash  $file.part" | shasum -a 256 -c -
    mv "$file.part" "$file"
  fi
}
ff=https://github.com/eugeneware/ffmpeg-static/releases/download/b6.1.1
raw=https://raw.githubusercontent.com
fetch yt-dlp_macos 1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619 https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos
fetch ffmpeg-darwin-arm64.gz 8923876afa8db5585022d7860ec7e589af192f441c56793971276d450ed3bbfa "$ff/ffmpeg-darwin-arm64.gz"
fetch ffprobe-darwin-arm64.gz d986a8ec7b030899fe66a8a288ed809a3543338705a3ce178cfb85869c5d80be "$ff/ffprobe-darwin-arm64.gz"
fetch deno-aarch64-apple-darwin.zip ca251cc3a3e5372d6e3e45fe897f618b85b810996d23397d5c07c2581e7d0b85 https://github.com/denoland/deno/releases/download/v2.9.10/deno-aarch64-apple-darwin.zip
fetch darwin-arm64.LICENSE cb48bf09a11f5fb576cddb0431c8f5ed0a60157a9ec942adffc13907cbe083f2 "$ff/darwin-arm64.LICENSE"
fetch FFmpeg.license.txt 8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903 "$raw/FFmpeg/FFmpeg/n6.1.1/COPYING.GPLv3"
fetch yt-dlp.license.txt 7e12e5df4bae12cb21581ba157ced20e1986a0508dd10d0e8a4ab9a4cf94e85c "$raw/yt-dlp/yt-dlp/2026.12.12/LICENSE"
fetch denoland.license.txt f62497fffecc0852960c8d3e6934b9db86d16396e9b604072e923892cae3a588 "$raw/denoland/deno/v2.9.10/LICENSE.md"
cp darwin-arm64.LICENSE FFmpeg.license.txt denoland.license.txt yt-dlp.license.txt "$dest/"
cp yt-dlp_macos "$dest/yt-dlp"
unzip -p deno-aarch64-apple-darwin.zip deno > "$dest/deno"
for tool in ffmpeg ffprobe; do
  gzip -dc "$tool-darwin-arm64.gz" > "$dest/$tool"
done
for tool in yt-dlp deno ffmpeg ffprobe; do
  chmod 755 "$dest/$tool"
  codesign --verify "$dest/$tool" 2>/dev/null || codesign --force --sign - "$dest/$tool"
done
