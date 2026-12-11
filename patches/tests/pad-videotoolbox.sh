#!/usr/bin/env bash
#
# Reproducer for
#   0049-lavfi-vf_pad_videotoolbox-add-metal-pad-filter.patch
#
# Upstream FFmpeg has no VideoToolbox pad filter, so padding VideoToolbox
# surfaces requires downloading to system memory and re-uploading. Patch 0049
# adds pad_videotoolbox using Metal compute shaders for 8- and 10-bit YUV
# VideoToolbox surfaces (nv12, p010, yuv420p, nv16, p210, nv24, p410).
#
# Synthetic lavfi input (no sample file):
#   testsrc2 320x240 24 fps, 1 s (24 frames), padded to 480x360 and compared
#   via SSIM against software pad.
#
# Cases:
#   filter-present  ffmpeg -h filter=pad_videotoolbox lists the filter
#   nv12            nv12 8-bit centered black pad; SSIM >= 0.999 vs software pad
#   p010            p010le 10-bit centered black pad; SSIM >= 0.999 vs software pad
#   yuv420p         yuv420p 8-bit centered black pad; SSIM >= 0.999 vs software pad
#   p010-color      p010le 10-bit centered red pad; SSIM >= 0.99 vs software pad
#   nv12-offset     nv12 8-bit explicit x=40:y=20 pad; SSIM >= 0.999 vs software pad
#   nv12-full-range nv12 8-bit full-range black pad; SSIM >= 0.999 vs software pad
#
# Usage: pad-videotoolbox.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg pad-videotoolbox.sh
#        CASES="nv12 p010" pad-videotoolbox.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-filter-present nv12 p010 yuv420p p010-color nv12-offset nv12-full-range}"
IN_SIZE="${IN_SIZE:-320x240}"
OUT_W="${OUT_W:-480}"
OUT_H="${OUT_H:-360}"
TIMEOUT="${TIMEOUT:-60}"
MIN_SSIM="${MIN_SSIM:-0.999}"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

pass=0; fail=0; skip=0

run_bounded() {
    local secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
        return $?
    fi
    "$@"
}

has_videotoolbox() {
    "$FFMPEG" -nostdin -hide_banner -hwaccels 2>/dev/null | grep -qx "videotoolbox"
}

vt_available() {
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        -init_hw_device videotoolbox=vt -filter_hw_device vt \
        -f lavfi -i "color=c=black:size=64x64:rate=24:duration=0.1" \
        -vf "format=nv12,hwupload,hwdownload,format=nv12" \
        -f null - >"$logdir/vt_probe.log" 2>&1
}

if ! has_videotoolbox; then
    echo "SKIP: all - videotoolbox hwaccel is not built into $FFMPEG"
    exit 77
fi

VT_OK=0
if vt_available; then
    VT_OK=1
fi

run_filter_present_case() {
    "$FFMPEG" -nostdin -hide_banner -h filter=pad_videotoolbox >"$logdir/help.txt" 2>&1
    if grep -q "Filter pad_videotoolbox" "$logdir/help.txt"; then
        echo "PASS: filter-present - pad_videotoolbox filter is available"
        pass=$((pass + 1))
    else
        echo "FAIL: filter-present - pad_videotoolbox filter is missing; 0049 is missing"
        fail=$((fail + 1))
    fi
}

run_ssim_case() {
    local name="$1" fmt="$2" cmp_fmt="$3" x="$4" y="$5" color="$6" range="$7" min_ssim="$8"
    local log="$logdir/$name.log"
    local rc ssim_all

    if [ "$VT_OK" -ne 1 ]; then
        echo "SKIP: $name - no working VideoToolbox device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel info \
        -init_hw_device videotoolbox=vt -filter_hw_device vt \
        -f lavfi -i "testsrc2=size=$IN_SIZE:rate=24:duration=1" \
        -filter_complex "\
[0:v]setparams=colorspace=bt709:range=${range},format=${fmt},split=2[vt_in][sw_in];\
[vt_in]hwupload,pad_videotoolbox=${OUT_W}:${OUT_H}:${x}:${y}:color=${color},hwdownload,format=${fmt},format=${cmp_fmt}[vt_out];\
[sw_in]format=${cmp_fmt},pad=${OUT_W}:${OUT_H}:${x}:${y}:color=${color}[sw_out];\
[vt_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - pad_videotoolbox failed for ${fmt} (rc=$rc); 0049 is missing"
        grep -E "No such filter|Unsupported input format|Error" "$log" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
        return
    fi

    ssim_all=$(grep "SSIM " "$log" | tail -n 1 | sed -n 's/.*All:\([0-9.]*\).*/\1/p')
    if [ -z "$ssim_all" ]; then
        echo "FAIL: $name - no SSIM summary in output"
        fail=$((fail + 1))
        return
    fi

    if awk -v s="$ssim_all" -v min="$min_ssim" 'BEGIN { exit !(s + 0 >= min + 0) }'; then
        echo "PASS: $name - pad_videotoolbox ${fmt} (${color}, ${range}) SSIM All=$ssim_all (>= $min_ssim)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $min_ssim"
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        filter-present)  run_filter_present_case ;;
        nv12)            run_ssim_case nv12 nv12 yuv420p -1 -1 black tv "$MIN_SSIM" ;;
        p010)            run_ssim_case p010 p010le yuv420p10le -1 -1 black tv "$MIN_SSIM" ;;
        yuv420p)         run_ssim_case yuv420p yuv420p yuv420p -1 -1 black tv "$MIN_SSIM" ;;
        p010-color)      run_ssim_case p010-color p010le yuv420p10le -1 -1 red tv 0.99 ;;
        nv12-offset)     run_ssim_case nv12-offset nv12 yuv420p 40 20 black tv "$MIN_SSIM" ;;
        nv12-full-range) run_ssim_case nv12-full-range nv12 yuv420p -1 -1 black pc "$MIN_SSIM" ;;
        *)               echo "ERROR: unknown case: $c" >&2; exit 2 ;;
    esac
done

if [ $fail -gt 0 ]; then
    exit 1
fi
if [ $pass -eq 0 ]; then
    exit 77
fi
exit 0
