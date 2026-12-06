#!/usr/bin/env bash
#
# Generates samples/hevc-640x480-a53cc-midgop.ts: HEVC in MPEG-TS with open
# GOPs of 30 frames and A53 captions on every frame (20 cc triplets, 60 bytes),
# cut at the second packet so it starts mid-GOP the way a tuned-in broadcast
# does. Parameter sets come only with keyframes, so hevcdec cannot decode the
# pictures before the second GOP's CRA, and it skips the RASL pictures after
# it. Without 0042 their captions pile onto the next pictures it decodes.
#
# The captions come from samples/h264-640x480-a53cc.ts, re-encoded with
# libx265, which writes the frames' A53 side data as SEI. Needs libx265.
#
# Usage: make-hevc-a53cc-midgop.sh [/path/to/ffmpeg] [/path/to/ffprobe]

set -euo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
FFPROBE="${2:-${FFPROBE:-ffprobe}}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$here/hevc-640x480-a53cc-midgop.ts"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

"$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -i "$here/h264-640x480-a53cc.ts" -map 0:v \
    -c:v libx265 -a53cc 1 -preset veryfast -crf 30 \
    -x265-params "keyint=30:min-keyint=30:open-gop=1:bframes=3:scenecut=0:repeat-headers=1:log-level=error" \
    -f mpegts "$tmp/full.ts"

# the second packet in decode order is the first one without parameter sets;
# its TS packet starts its PES, and the muxer repeats PAT/PMT often enough to
# find the program
pos=$("$FFPROBE" -v error -select_streams v:0 -show_entries packet=pos \
    -of csv=p=0 "$tmp/full.ts" | sed -n 2p | cut -d, -f1)
[ $((pos % 188)) -eq 0 ] || { echo "unexpected cut offset $pos" >&2; exit 1; }

tail -c +$((pos + 1)) "$tmp/full.ts" > "$out"
echo "wrote $out"
