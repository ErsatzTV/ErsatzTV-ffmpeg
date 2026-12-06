#!/usr/bin/env bash
#
# Reproducer for
#   0039-avfilter-scale_vulkan-normalize-sampling-by-the-actual-texture-size.patch
#
# VAAPI decodes 1920x1080 H.264 into a 1920x1088 frames context. Mapped to
# Vulkan, each frame is a 1920x1080 image, but n9.1's scale_vulkan normalizes
# its sampling by the frames context size, so luma is read from the top
# 1080/1088 of the image, stretched, and the bottom rows are lost.
#
# Runs
#
#   VAAPI decode -> hwmap to Vulkan -> scale_vulkan (same size, shader path)
#   -> hwdownload
#
# and compares every frame with a software decode of the same file. The
# control uploads the software decode instead (a 1080-high frames context)
# and must match on every build.
#
#   unpatched: luma PSNR about 31 dB; the control matches
#   patched:   identical to the software decode
#
# Usage: scale-vulkan-texture-size.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg scale-vulkan-texture-size.sh
#        DRM_DEVICE=/dev/dri/renderD129 scale-vulkan-texture-size.sh
#
# Exit: 0 pass, 1 fail, 77 VAAPI, Vulkan or the VAAPI-to-Vulkan map
#       unavailable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
DRM_DEVICE="${DRM_DEVICE:-/dev/dri/renderD128}"
MIN_PSNR="${MIN_PSNR:-45}"

here="$(cd "$(dirname "$0")" && pwd)"
sample="$here/../samples/h264-1920x1080-coded-1088.mkv"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

echo "ffmpeg:   $FFMPEG"
echo "device:   $DRM_DEVICE"

# <name> <filters from the decode to the Vulkan frames> [decode options];
# prints the psnr line, 1 if ffmpeg fails
compare() {
    local log="$logdir/$1.log" upload=$2
    shift 2
    timeout -k 5 120 "$FFMPEG" -nostdin -hide_banner -loglevel info \
        -init_hw_device drm=dr:"$DRM_DEVICE" \
        -init_hw_device vaapi=va@dr -init_hw_device vulkan=vk@dr \
        -filter_hw_device vk "$@" -i "$sample" -i "$sample" \
        -filter_complex "[0:v]$upload,scale_vulkan=w=1920:h=1080,hwdownload,format=nv12[a];[1:v]format=nv12[b];[a][b]psnr" \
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

if ! control="$(compare control "format=nv12,hwupload")" || [ -z "$control" ]; then
    echo "SKIP: Vulkan scale_vulkan failed on $DRM_DEVICE" >&2
    grep -v 'not a conformant' "$logdir/control.log" | tail -5 >&2
    exit 77
fi
if [ -n "$(low_planes "$control")" ]; then
    echo "ERROR: hwupload control does not match the software decode; cannot judge: $control" >&2
    exit 2
fi
echo "control (hwupload):  $control"

if ! line="$(compare mapped "hwmap=derive_device=vulkan" \
    -hwaccel vaapi -hwaccel_device va -hwaccel_output_format vaapi)" || [ -z "$line" ]; then
    echo "SKIP: VAAPI -> Vulkan pipeline failed on $DRM_DEVICE" >&2
    grep -v 'not a conformant' "$logdir/mapped.log" | tail -5 >&2
    exit 77
fi
echo "VAAPI mapped:        $line"

low="$(low_planes "$line")"
if [ -n "$low" ]; then
    echo "FAIL: plane(s) ${low}below $MIN_PSNR dB; sampled by the frames context size"
    exit 1
fi
echo "PASS: mapped VAAPI frames match the software decode"
exit 0
