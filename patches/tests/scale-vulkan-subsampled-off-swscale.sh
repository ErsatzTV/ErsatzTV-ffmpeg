#!/usr/bin/env bash
#
# Reproducer for
#   0040-avfilter-scale_vulkan-keep-subsampled-conversions-off-swscale.patch
#
# Since 9.0, scale_vulkan hands every format conversion that keeps a dimension
# to swscale's Vulkan backend, which cannot write subsampled formats. ErsatzTV
# next's VAAPI tonemap path converts libplacebo's rgba output with
#
#   scale_vulkan=format=nv12:out_range=limited
#
# at the same size, so it fails on every 9.x build without the patch.
#
# Uploads bt709 rgba, converts it at the same size to nv12 and to yuv420p, and
# to nv12 at 320x480 (one dimension kept), and compares each with swscale's
# conversion. A conversion that changes both dimensions already uses the
# shader on every build; it is run first as the control.
#
#   unpatched: "Failed initializing scaling graph (Operation not supported)"
#   patched:   every conversion matches swscale
#
# Usage: scale-vulkan-subsampled-off-swscale.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg scale-vulkan-subsampled-off-swscale.sh
#        VULKAN_DEVICE=1 scale-vulkan-subsampled-off-swscale.sh
#
# Exit: 0 pass, 1 fail, 77 scale_vulkan or a Vulkan device unavailable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
VULKAN_DEVICE="${VULKAN_DEVICE:-0}"
# chroma differs from swscale's by siting and filtering (about 32-40 dB)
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

# <name> <w> <h> <format>; prints the psnr line, 1 if ffmpeg fails
convert() {
    local log="$logdir/$1.log" w=$2 h=$3 fmt=$4
    timeout -k 5 60 "$FFMPEG" -nostdin -hide_banner -loglevel info \
        -init_hw_device vulkan=vk:"$VULKAN_DEVICE" -filter_hw_device vk \
        -f lavfi -i "$src" -f lavfi -i "$src" \
        -filter_complex "[0:v]format=rgba,setparams=colorspace=bt709,hwupload,scale_vulkan=w=$w:h=$h:format=$fmt:out_range=limited,hwdownload,format=${fmt}[a];[1:v]scale=$w:$h:flags=bilinear:out_color_matrix=bt709:out_range=tv,format=${fmt}[b];[a][b]psnr" \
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

if ! control="$(convert control 640 480 nv12)" || [ -z "$control" ]; then
    echo "SKIP: scale_vulkan rgba -> nv12 with scaling failed (no Vulkan device?)" >&2
    grep -v 'not a conformant' "$logdir/control.log" | tail -5 >&2
    exit 77
fi
if [ -n "$(low_planes "$control")" ]; then
    echo "ERROR: control conversion does not match swscale; cannot judge: $control" >&2
    exit 2
fi
echo "control 640x480 nv12: $control"

fail=0
for c in "same-nv12 320 240 nv12" "same-yuv420p 320 240 yuv420p" "keep-w-nv12 320 480 nv12"; do
    read -r name w h fmt <<<"$c"
    if ! line="$(convert "$name" "$w" "$h" "$fmt")" || [ -z "$line" ]; then
        echo "FAIL: rgba -> $fmt ${w}x${h}: conversion failed"
        grep -v 'not a conformant' "$logdir/$name.log" | grep -i 'error\|fail' | head -3 | sed 's/^/      /'
        fail=1
        continue
    fi
    low="$(low_planes "$line")"
    if [ -n "$low" ]; then
        echo "FAIL: rgba -> $fmt ${w}x${h}: plane(s) ${low}below $MIN_PSNR dB: $line"
        fail=1
    else
        echo "PASS: rgba -> $fmt ${w}x${h}: $line"
    fi
done

exit $fail
