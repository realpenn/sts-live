#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output="$repo_root/Fixtures/media/two-track.mkv"
ffmpeg_bin="${FFMPEG_BIN:-/opt/homebrew/bin/ffmpeg}"

if [[ ! -x "$ffmpeg_bin" ]]; then
  echo "ffmpeg is required at $ffmpeg_bin" >&2
  exit 1
fi

mkdir -p "$(dirname "$output")"
"$ffmpeg_bin" -hide_banner -loglevel error -nostdin -y \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=15" \
  -f lavfi -i "sine=frequency=880:sample_rate=48000:duration=15" \
  -map 0:a -map 1:a -c:a pcm_s16le \
  -metadata:s:a:0 language=jpn -metadata:s:a:1 language=eng \
  "$output"
