#!/usr/bin/env bash
#
# Generates samples/vp9-320x240.webm: 1 s of synthetic 8-bit VP9 (profile 0).
# Any VP9 stream reproduces the copy_output surface failure on affected AMF
# runtimes; this one is just small.
#
# Needs libvpx. Usage: make-vp9-320x240.sh [/path/to/ffmpeg]

set -euo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$here/vp9-320x240.webm"

"$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -f lavfi -i testsrc2=s=320x240:r=30:d=1 \
    -pix_fmt yuv420p -c:v libvpx-vp9 -deadline good -cpu-used 4 -b:v 300k -g 30 \
    -map_metadata -1 -fflags +bitexact "$out"

echo "wrote $out"
