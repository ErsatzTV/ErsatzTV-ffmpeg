#!/usr/bin/env bash
#
# Reproducer for
#   0038-lavfi-vf_libplacebo-add-timing-option.patch
#
# Overlays a 10 fps, 5 s secondary input on a 29.97 fps, 3 s main input with
#
#   libplacebo=inputs=2:timing=first
#
# and compares the output's frame timestamps with the main input's own. They
# must match: no frames for the secondary's timestamps, none after the main
# input ends. timing=all (the default) is run too and must add frames, which
# shows the secondary input really is timed differently.
#
#   unpatched: libplacebo has no timing option; ffmpeg fails
#   patched:   timing=first output frames match the main input's
#
# Usage: libplacebo-timing-first.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg libplacebo-timing-first.sh
#        VULKAN_DEVICE=1 libplacebo-timing-first.sh
#
# Exit: 0 pass, 1 fail, 77 libplacebo or a Vulkan device unavailable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
VULKAN_DEVICE="${VULKAN_DEVICE:-0}"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

echo "ffmpeg:   $FFMPEG"
echo "device:   vulkan:$VULKAN_DEVICE"

main="testsrc2=s=320x240:r=30000/1001:d=3"
secondary="color=red@0.5:s=64x64:r=10:d=5,format=rgba"

# <log> [libplacebo options]; prints the output's pts, one per line
render() {
    local log=$1 options=${2:-}
    timeout -k 5 60 "$FFMPEG" -nostdin -hide_banner -loglevel error \
        -init_hw_device vulkan=vk:"$VULKAN_DEVICE" -filter_hw_device vk \
        -f lavfi -i "$main" -f lavfi -i "$secondary" \
        -filter_complex "[0:v]format=nv12,hwupload[m];[1:v]hwupload[s];[m][s]libplacebo=inputs=2:format=nv12${options},hwdownload,format=nv12" \
        -fps_mode passthrough -f framecrc - 2>"$log" | grep -v '^#' | cut -d, -f3 | tr -d ' '
}

expected="$("$FFMPEG" -nostdin -hide_banner -loglevel error -f lavfi -i "$main" \
    -fps_mode passthrough -f framecrc - | grep -v '^#' | cut -d, -f3 | tr -d ' ')"

if ! filters="$("$FFMPEG" -hide_banner -filters 2>/dev/null)" ||
    ! grep -q ' libplacebo ' <<<"$filters"; then
    echo "SKIP: libplacebo unavailable" >&2
    exit 77
fi

all="$(render "$logdir/all.log")"
if [ -z "$all" ]; then
    echo "SKIP: libplacebo failed without timing (no Vulkan device?)" >&2
    tail -5 "$logdir/all.log" >&2
    exit 77
fi

first="$(render "$logdir/first.log" ":timing=first")"
if [ -z "$first" ]; then
    echo "FAIL: timing=first failed"
    sed 's/^/      /' "$logdir/first.log"
    exit 1
fi

count() { grep -c . <<<"$1"; }
echo "main:         $(count "$expected") frames"
echo "timing=all:   $(count "$all") frames"
echo "timing=first: $(count "$first") frames"

fail=0
if [ "$(count "$all")" -le "$(count "$expected")" ]; then
    echo "FAIL: timing=all added no frames; the secondary input does not test anything"
    fail=1
fi
if [ "$first" != "$expected" ]; then
    echo "FAIL: timing=first timestamps differ from the main input's"
    diff <(echo "$expected") <(echo "$first") | head -10 | sed 's/^/      /'
    fail=1
else
    echo "PASS: timing=first output matches the main input frame for frame"
fi

exit $fail
