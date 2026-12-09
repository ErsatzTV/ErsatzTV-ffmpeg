#!/usr/bin/env bash
#
# Reproducer for
#   0046-lavfi-vf_overlay_cuda-add-nv12-p010-p016-support.patch
#
# Upstream overlay_cuda only accepts yuva420p overlays on a yuv420p main
# surface, rejecting nv12+yuva420p ("Can't overlay yuva420p on nv12") and
# 10/16-bit mains ("Unsupported main input format: p010le" / "p016le").
# Patch 0046 adds nv12+yuva420p, p010, and p016 main support and exposes the
# alpha_format option (straight/premultiplied) for feature detection.
#
# Synthetic lavfi inputs (no sample file):
#   main:    testsrc2 320x240 24 fps, 1 s (24 frames), uploaded to CUDA
#   overlay: semi-transparent 50% white 160x120 box in yuva420p limited range
#
# Cases:
#   alpha-option  ffmpeg -h filter=overlay_cuda lists the alpha_format option
#   nv12          nv12 main + yuva420p overlay via overlay_cuda; SSIM >= 0.999
#                 against software overlay
#   p010          p010le main + yuva420p overlay via overlay_cuda; SSIM >= 0.999
#                 against software overlay
#   p016          p016le main + yuva420p overlay via overlay_cuda; succeeds and
#                 produces 24 frames
#
# Usage: overlay-cuda-nv12-p010.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg overlay-cuda-nv12-p010.sh
#        CASES="nv12 p010" overlay-cuda-nv12-p010.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-alpha-option nv12 p010 p016}"
SIZE="${SIZE:-320x240}"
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

has_overlay_cuda() {
    "$FFMPEG" -nostdin -hide_banner -h filter=overlay_cuda >"$logdir/help.txt" 2>&1
    grep -q "Filter overlay_cuda" "$logdir/help.txt"
}

cuda_available() {
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        -init_hw_device cuda=nv -filter_hw_device nv \
        -f lavfi -i "color=c=black:size=64x64:rate=24:duration=0.1" \
        -vf "format=nv12,hwupload_cuda,hwdownload,format=nv12" \
        -f null - >"$logdir/cuda_probe.log" 2>&1
}

if ! has_overlay_cuda; then
    echo "SKIP: all - overlay_cuda filter is not built into $FFMPEG"
    exit 77
fi

CUDA_OK=0
if cuda_available; then
    CUDA_OK=1
fi

run_alpha_option() {
    if grep -q "alpha_format" "$logdir/help.txt"; then
        echo "PASS: alpha-option - overlay_cuda exposes alpha_format option"
        pass=$((pass + 1))
    else
        echo "FAIL: alpha-option - overlay_cuda does not expose alpha_format; 0046 is missing"
        fail=$((fail + 1))
    fi
}

run_ssim_case() {
    local name="$1" main_fmt="$2" sw_fmt="$3" sw_ov_fmt="$4"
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
        -f lavfi -i "testsrc2=size=$SIZE:rate=24:duration=1" \
        -f lavfi -i "color=c=white@0.5:size=160x120:rate=24:duration=1" \
        -filter_complex "\
[0:v]format=${main_fmt},split=2[m_c_in][m_sw_in];\
[m_c_in]hwupload_cuda[m_c];\
[1:v]format=yuva420p,format=color_ranges=tv,split=2[o_c_in][o_sw];\
[o_c_in]hwupload_cuda[o_c];\
[m_c][o_c]overlay_cuda=x=40:y=30,hwdownload,format=${main_fmt},format=${sw_fmt}[cuda_out];\
[m_sw_in]format=${sw_fmt}[m_sw];\
[m_sw][o_sw]overlay=x=40:y=30:format=${sw_ov_fmt}[sw_out];\
[cuda_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - overlay_cuda rejected ${main_fmt}+yuva420p (rc=$rc); 0046 is missing"
        grep -E "Can't overlay|Unsupported main input format|Impossible to convert|Error" "$log" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
        return
    fi

    ssim_all=$(grep "SSIM " "$log" | tail -n 1 | sed -n 's/.*All:\([0-9.]*\).*/\1/p')
    if [ -z "$ssim_all" ]; then
        echo "FAIL: $name - no SSIM summary in output"
        fail=$((fail + 1))
        return
    fi

    if awk -v s="$ssim_all" -v min="$MIN_SSIM" 'BEGIN { exit !(s + 0 >= min + 0) }'; then
        echo "PASS: $name - overlay_cuda ${main_fmt}+yuva420p SSIM All=$ssim_all (>= $MIN_SSIM)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $MIN_SSIM"
        fail=$((fail + 1))
    fi
}

run_p016_case() {
    local name="p016"
    local log="$logdir/$name.log"
    local rc frames

    if [ "$CUDA_OK" -ne 1 ]; then
        echo "SKIP: $name - no working CUDA device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel info \
        -init_hw_device cuda=nv -filter_hw_device nv \
        -f lavfi -i "testsrc2=size=$SIZE:rate=24:duration=1" \
        -f lavfi -i "color=c=white@0.5:size=160x120:rate=24:duration=1" \
        -filter_complex "\
[0:v]format=p016le,hwupload_cuda[m_c];\
[1:v]format=yuva420p,format=color_ranges=tv,hwupload_cuda[o_c];\
[m_c][o_c]overlay_cuda=x=40:y=30,hwdownload,format=p016le[out]" \
        -map "[out]" -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - overlay_cuda rejected p016le+yuva420p (rc=$rc); 0046 is missing"
        grep -E "Can't overlay|Unsupported main input format|Impossible to convert|Error" "$log" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
        return
    fi

    frames=$(grep -Eo 'frame=[[:space:]]*[0-9]+' "$log" | tail -n 1 | grep -Eo '[0-9]+')
    if [ "${frames:-0}" -eq 24 ]; then
        echo "PASS: $name - overlay_cuda p016le+yuva420p produced 24 frames"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - expected 24 frames, got ${frames:-none}"
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        alpha-option) run_alpha_option ;;
        nv12)         run_ssim_case nv12 nv12 yuv420p yuv420 ;;
        p010)         run_ssim_case p010 p010le yuv420p10le yuv420p10 ;;
        p016)         run_p016_case ;;
        *)            echo "ERROR: unknown case: $c" >&2; exit 2 ;;
    esac
done

if [ $fail -gt 0 ]; then
    exit 1
fi
if [ $pass -eq 0 ]; then
    exit 77
fi
exit 0
