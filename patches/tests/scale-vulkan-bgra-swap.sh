#!/usr/bin/env bash
#
# Reproducer for
#   0041-avfilter-scale_vulkan-fix-swapped-red-and-blue-converting-bgra.patch
#
# Vulkan stores bgra and bgr0 frames in RGBA images, so scale_vulkan's RGB to
# YUV shader reads blue as red for them.
#
# Uploads the same bt709 picture as rgba (the control), bgra and bgr0,
# converts each to nv12 at 640x480 with scale_vulkan, and compares it with
# swscale's conversion. Both dimensions change, so every 9.x build takes the
# shader path, with or without 0040.
#
#   unpatched: bgra and bgr0 about 20 dB luma, under 10 dB chroma
#   patched:   bgra and bgr0 match swscale like rgba
#
# Usage: scale-vulkan-bgra-swap.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg scale-vulkan-bgra-swap.sh
#        VULKAN_DEVICE=1 scale-vulkan-bgra-swap.sh
#
# Exit: 0 pass, 1 fail, 77 scale_vulkan or a Vulkan device unavailable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
VULKAN_DEVICE="${VULKAN_DEVICE:-0}"
# chroma differs from swscale's by siting and filtering (about 32-35 dB)
MIN_PSNR="${MIN_PSNR:-25}"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

echo "ffmpeg:   $FFMPEG"
echo "device:   vulkan:$VULKAN_DEVICE"

src="testsrc2=s=320x240:r=30:d=1"

# <input format>; prints the psnr line, 1 if ffmpeg fails
convert() {
    local log="$logdir/$1.log"
    timeout -k 5 60 "$FFMPEG" -nostdin -hide_banner -loglevel info \
        -init_hw_device vulkan=vk:"$VULKAN_DEVICE" -filter_hw_device vk \
        -f lavfi -i "$src" -f lavfi -i "$src" \
        -filter_complex "[0:v]format=$1,setparams=colorspace=bt709,hwupload,scale_vulkan=w=640:h=480:format=nv12:out_range=limited,hwdownload,format=nv12[a];[1:v]scale=640:480:flags=bilinear:out_color_matrix=bt709:out_range=tv,format=nv12[b];[a][b]psnr" \
        -f null - >"$log" 2>&1 || return 1
    grep -o 'PSNR y:.*' "$log" | tail -1
}

# psnr prints inf for identical planes
low_planes() {
    awk -v min="$MIN_PSNR" '{
        for (i = 1; i <= NF; i++)
            if ($i ~ /^[yuv]:/) {
                split($i, kv, ":")
                if (kv[2] != "inf" && kv[2] + 0 < min) print kv[1]
            }
    }' <<<"$1" | tr '\n' ' '
}

if ! control="$(convert rgba)" || [ -z "$control" ]; then
    echo "SKIP: scale_vulkan rgba -> nv12 failed (no Vulkan device?)" >&2
    grep -v 'not a conformant' "$logdir/rgba.log" | tail -5 >&2
    exit 77
fi
if [ -n "$(low_planes "$control")" ]; then
    echo "ERROR: rgba control does not match swscale; cannot judge: $control" >&2
    exit 2
fi
echo "control rgba: $control"

fail=0
for fmt in bgra bgr0; do
    if ! line="$(convert "$fmt")" || [ -z "$line" ]; then
        echo "FAIL: $fmt -> nv12: conversion failed"
        grep -v 'not a conformant' "$logdir/$fmt.log" | grep -i 'error\|fail' | head -3 | sed 's/^/      /'
        fail=1
        continue
    fi
    low="$(low_planes "$line")"
    if [ -n "$low" ]; then
        echo "FAIL: $fmt -> nv12: plane(s) ${low}below $MIN_PSNR dB (red and blue swapped): $line"
        fail=1
    else
        echo "PASS: $fmt -> nv12: $line"
    fi
done

exit $fail
