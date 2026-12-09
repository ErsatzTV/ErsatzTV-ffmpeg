#!/usr/bin/env bash
#
# Reproducer for
#   0047-lavfi-vf_pad_cuda-add-10-and-16-bit-format-support.patch
#
# Upstream pad_cuda only accepts 8-bit YUV formats and rejects 10- and 16-bit
# CUDA surfaces ("Unsupported input format."). Patch 0047 adds pad_ushort and
# pad_ushort2 kernels, widens parsed_color with bit-depth/shift scaling, and
# enables 10- and 16-bit YUV formats (p010, p016, yuv420p10le, etc.).
#
# Synthetic lavfi input (no sample file):
#   testsrc2 320x240 24 fps, 1 s (24 frames), padded to 480x360 centered
#   with color=black and compared via SSIM against software pad.
#
# Cases:
#   nv12         nv12 8-bit regression check; SSIM >= 0.999 vs software pad
#   p010         p010le 10-bit semi-planar; SSIM >= 0.999 vs software pad
#   p016         p016le 16-bit semi-planar; SSIM >= 0.999 vs software pad
#   yuv420p10    yuv420p10le 10-bit planar; SSIM >= 0.999 vs software pad
#   p010-color   p010le padded with non-black color (red); SSIM >= 0.99
#
# Usage: pad-cuda-10bit.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg pad-cuda-10bit.sh
#        CASES="p010 yuv420p10" pad-cuda-10bit.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-nv12 p010 p016 yuv420p10 p010-color}"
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

has_pad_cuda() {
    "$FFMPEG" -nostdin -hide_banner -h filter=pad_cuda >"$logdir/help.txt" 2>&1
    grep -q "Filter pad_cuda" "$logdir/help.txt"
}

cuda_available() {
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        -init_hw_device cuda=nv -filter_hw_device nv \
        -f lavfi -i "color=c=black:size=64x64:rate=24:duration=0.1" \
        -vf "format=nv12,hwupload_cuda,hwdownload,format=nv12" \
        -f null - >"$logdir/cuda_probe.log" 2>&1
}

if ! has_pad_cuda; then
    echo "SKIP: all - pad_cuda filter is not built into $FFMPEG"
    exit 77
fi

CUDA_OK=0
if cuda_available; then
    CUDA_OK=1
fi

run_ssim_case() {
    local name="$1" fmt="$2" cmp_fmt="$3" color="$4" min_ssim="$5"
    local log="$logdir/$name.log"
    local rc ssim_all

    if [ "$CUDA_OK" -ne 1 ]; then
        echo "SKIP: $name - no working CUDA device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel info \
        -init_hw_device cuda=nv -filter_hw_device nv \
        -f lavfi -i "testsrc2=size=$IN_SIZE:rate=24:duration=1" \
        -filter_complex "\
[0:v]setparams=colorspace=bt709:range=tv,format=${fmt},split=2[c_in][sw_in];\
[c_in]hwupload_cuda,pad_cuda=${OUT_W}:${OUT_H}:-1:-1:color=${color},hwdownload,format=${fmt},format=${cmp_fmt}[cuda_out];\
[sw_in]format=${cmp_fmt},pad=${OUT_W}:${OUT_H}:-1:-1:color=${color}[sw_out];\
[cuda_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - pad_cuda rejected ${fmt} (rc=$rc); 0047 is missing"
        grep -E "Unsupported input format|Impossible to convert|Error" "$log" | head -3 | sed 's/^/       | /'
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
        echo "PASS: $name - pad_cuda ${fmt} (${color}) SSIM All=$ssim_all (>= $min_ssim)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $min_ssim"
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        nv12)       run_ssim_case nv12 nv12 yuv420p black "$MIN_SSIM" ;;
        p010)       run_ssim_case p010 p010le yuv420p10le black "$MIN_SSIM" ;;
        p016)       run_ssim_case p016 p016le yuv420p16le black "$MIN_SSIM" ;;
        yuv420p10)  run_ssim_case yuv420p10 yuv420p10le yuv420p10le black "$MIN_SSIM" ;;
        p010-color) run_ssim_case p010-color p010le yuv420p10le red 0.99 ;;
        *)          echo "ERROR: unknown case: $c" >&2; exit 2 ;;
    esac
done

if [ $fail -gt 0 ]; then
    exit 1
fi
if [ $pass -eq 0 ]; then
    exit 77
fi
exit 0
