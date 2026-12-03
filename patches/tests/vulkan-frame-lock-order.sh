#!/usr/bin/env bash
#
# Reproducer for
#   0037-avutil-vulkan-lock-shared-frames-in-a-fixed-order.patch
#
# When a Vulkan decoder's output and DPB images coincide (NVIDIA), its
# references are frames it already returned. bwdif_vulkan holds three of them
# as inputs and locks them oldest first; the decoder locks its references
# newest first. Each thread waits for a lock the other holds, and ffmpeg hangs
# with no error. Drivers with a separate DPB (e.g. RADV) never hang.
#
# Builds an H.264 source with several references and B-frames (libx264), then
# runs
#
#   Vulkan decode -> bwdif_vulkan -> h264_vulkan
#
# RUNS times with -threads 1, each with a time limit.
#
#   unpatched: some or all runs hang (NVIDIA)
#   patched:   every run finishes
#
# Usage: vulkan-frame-lock-order.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg vulkan-frame-lock-order.sh
#        RUNS=20 VULKAN_DEVICE=1 vulkan-frame-lock-order.sh
#
# Exit: 0 every run finishes, 1 any run hangs or fails, 77 libx264, Vulkan
#       H.264 decode/encode or bwdif_vulkan unavailable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
RUNS="${RUNS:-10}"
LIMIT="${LIMIT:-30}"
VULKAN_DEVICE="${VULKAN_DEVICE:-0}"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

echo "ffmpeg:   $FFMPEG"
echo "device:   vulkan:$VULKAN_DEVICE"

src="$logdir/src.mkv"
if ! "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=s=1920x1080:r=30:d=4" \
    -c:v libx264 -preset veryfast -refs 4 -bf 3 -g 60 -pix_fmt yuv420p \
    "$src" >"$logdir/src.log" 2>&1; then
    echo "SKIP: libx264 encode failed" >&2
    tail -5 "$logdir/src.log" >&2
    exit 77
fi

run() { # <log>
    timeout -k 5 "$LIMIT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
        -threads 1 -init_hw_device vulkan=vk:"$VULKAN_DEVICE" \
        -hwaccel vulkan -hwaccel_device vk -hwaccel_output_format vulkan \
        -i "$src" -vf bwdif_vulkan=0 -c:v h264_vulkan -b:v 8M \
        -f mpegts - >/dev/null 2>"$1"
}

# without bwdif_vulkan, to tell a missing capability from the bug
if ! timeout -k 5 "$LIMIT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -threads 1 -init_hw_device vulkan=vk:"$VULKAN_DEVICE" \
    -hwaccel vulkan -hwaccel_device vk -hwaccel_output_format vulkan \
    -i "$src" -c:v h264_vulkan -b:v 8M -f mpegts - >/dev/null 2>"$logdir/probe.log"; then
    echo "SKIP: Vulkan H.264 decode or h264_vulkan unavailable" >&2
    tail -5 "$logdir/probe.log" >&2
    exit 77
fi
filters="$("$FFMPEG" -hide_banner -filters 2>/dev/null)"
if ! grep -q ' bwdif_vulkan ' <<<"$filters"; then
    echo "SKIP: bwdif_vulkan unavailable" >&2
    exit 77
fi

fail=0
for i in $(seq "$RUNS"); do
    log="$logdir/run$i.log"
    { run "$log"; } 2>/dev/null # bash reports a killed run on its own stderr
    rc=$?
    case $rc in
    0) echo "PASS: run $i" ;;
    124 | 137)
        echo "FAIL: run $i: hung for ${LIMIT}s"
        fail=1
        ;;
    *)
        echo "FAIL: run $i: exit $rc"
        sed 's/^/      /' "$log"
        fail=1
        ;;
    esac
done

exit $fail
