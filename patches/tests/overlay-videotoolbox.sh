#!/usr/bin/env bash
#
# Reproducer for
#   0050-lavfi-vf_overlay_videotoolbox-add-metal-overlay-filter.patch
#
# Upstream FFmpeg has no VideoToolbox overlay filter, so compositing overlays
# onto VideoToolbox surfaces requires downloading to system memory and
# re-uploading. Patch 0050 ports jellyfin-ffmpeg's overlay_videotoolbox filter
# using Metal compute shaders for nv12/p010 main surfaces with
# nv12/p010/ayuv64/bgra overlays.
#
# Synthetic lavfi inputs (no sample file):
#   main:    testsrc2 320x240 24 fps, 1 s (24 frames)
#   overlay: color 120x80 24 fps, 1 s (semi-transparent or opaque), compared
#            via SSIM against software overlay.
#
# Cases:
#   filter-present    ffmpeg -h filter=overlay_videotoolbox lists the filter
#   nv12-bgra         nv12 main + semi-transparent bgra overlay; SSIM >= 0.99
#   p010-bgra         p010le main + semi-transparent bgra overlay; SSIM >= 0.99
#   nv12-bgra-offset  nv12 main + bgra overlay at x=40:y=20; SSIM >= 0.99
#   nv12-nv12         nv12 main + opaque nv12 overlay; SSIM >= 0.98
#   p010-p010         p010le main + opaque p010le overlay; SSIM >= 0.98
#   nv12-ayuv64       nv12 main + semi-transparent ayuv64le overlay; SSIM >= 0.98
#   eof-pass          shorter bgra overlay with eof_action=pass; SSIM >= 0.99
#   unsupported-main  yuv420p main is rejected with Unsupported main input format
#
# Usage: overlay-videotoolbox.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg overlay-videotoolbox.sh
#        CASES="nv12-bgra p010-bgra" overlay-videotoolbox.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-filter-present nv12-bgra p010-bgra nv12-bgra-offset nv12-nv12 p010-p010 nv12-ayuv64 eof-pass unsupported-main}"
MAIN_SIZE="${MAIN_SIZE:-320x240}"
OVL_SIZE="${OVL_SIZE:-120x80}"
TIMEOUT="${TIMEOUT:-60}"
MIN_SSIM="${MIN_SSIM:-0.99}"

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
    "$FFMPEG" -nostdin -hide_banner -h filter=overlay_videotoolbox >"$logdir/help.txt" 2>&1
    if grep -q "Filter overlay_videotoolbox" "$logdir/help.txt"; then
        echo "PASS: filter-present - overlay_videotoolbox filter is available"
        pass=$((pass + 1))
    else
        echo "FAIL: filter-present - overlay_videotoolbox filter is missing; 0050 is missing"
        fail=$((fail + 1))
    fi
}

run_ssim_case() {
    local name="$1" main_fmt="$2" ovl_fmt="$3" cmp_fmt="$4" sw_ovl_fmt="$5"
    local x="$6" y="$7" ovl_color="$8" ovl_dur="$9" extra_opts="${10}" min_ssim="${11}"
    local log="$logdir/$name.log"
    local rc ssim_all sw_opts=""

    if [ "$VT_OK" -ne 1 ]; then
        echo "SKIP: $name - no working VideoToolbox device"
        skip=$((skip + 1))
        return
    fi

    if [ -n "$extra_opts" ]; then
        sw_opts=":${extra_opts}"
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel info \
        -init_hw_device videotoolbox=vt -filter_hw_device vt \
        -f lavfi -i "testsrc2=size=$MAIN_SIZE:rate=24:duration=1" \
        -f lavfi -i "color=c=${ovl_color}:size=$OVL_SIZE:rate=24:duration=${ovl_dur}" \
        -filter_complex "\
[0:v]setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv,format=${main_fmt},split=2[m_vt][m_sw];\
[1:v]setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv,format=${ovl_fmt},split=2[o_vt][o_sw];\
[m_vt]hwupload[m_hw];\
[o_vt]hwupload[o_hw];\
[m_hw][o_hw]overlay_videotoolbox=x=${x}:y=${y}${sw_opts},hwdownload,format=${main_fmt},format=${cmp_fmt}[vt_out];\
[m_sw]format=${cmp_fmt}[m_ref];\
[o_sw]format=${sw_ovl_fmt}[o_ref];\
[m_ref][o_ref]overlay=x=${x}:y=${y}${sw_opts}:format=auto,format=${cmp_fmt}[sw_out];\
[vt_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - overlay_videotoolbox failed for ${main_fmt}+${ovl_fmt} (rc=$rc); 0050 is missing"
        grep -E "No such filter|Unsupported|Error" "$log" | head -3 | sed 's/^/       | /'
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
        echo "PASS: $name - overlay_videotoolbox ${main_fmt}+${ovl_fmt} SSIM All=$ssim_all (>= $min_ssim)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $min_ssim"
        fail=$((fail + 1))
    fi
}

run_unsupported_main_case() {
    local log="$logdir/unsupported-main.log"
    local rc

    if [ "$VT_OK" -ne 1 ]; then
        echo "SKIP: unsupported-main - no working VideoToolbox device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        -init_hw_device videotoolbox=vt -filter_hw_device vt \
        -f lavfi -i "testsrc2=size=$MAIN_SIZE:rate=24:duration=0.2" \
        -f lavfi -i "color=c=red@0.5:size=$OVL_SIZE:rate=24:duration=0.2" \
        -filter_complex "\
[0:v]format=yuv420p,hwupload[m];\
[1:v]format=bgra,hwupload[o];\
[m][o]overlay_videotoolbox=x=0:y=0,hwdownload,format=yuv420p" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -ne 0 ] && grep -q "Unsupported main input format" "$log"; then
        echo "PASS: unsupported-main - overlay_videotoolbox rejected yuv420p with Unsupported main input format"
        pass=$((pass + 1))
    else
        echo "FAIL: unsupported-main - expected Unsupported main input format error (rc=$rc); 0050 is missing"
        head -3 "$log" | sed 's/^/       | /'
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        filter-present)    run_filter_present_case ;;
        nv12-bgra)         run_ssim_case nv12-bgra nv12 bgra yuv420p bgra 0 0 "red@0.5" 1 "" "$MIN_SSIM" ;;
        p010-bgra)         run_ssim_case p010-bgra p010le bgra yuv420p10le bgra 0 0 "red@0.5" 1 "" "$MIN_SSIM" ;;
        nv12-bgra-offset)  run_ssim_case nv12-bgra-offset nv12 bgra yuv420p bgra 40 20 "blue@0.5" 1 "" "$MIN_SSIM" ;;
        nv12-nv12)         run_ssim_case nv12-nv12 nv12 nv12 yuv420p yuv420p 20 10 "green" 1 "" 0.98 ;;
        p010-p010)         run_ssim_case p010-p010 p010le p010le yuv420p10le yuv420p10le 20 10 "green" 1 "" 0.98 ;;
        nv12-ayuv64)       run_ssim_case nv12-ayuv64 nv12 ayuv64le yuv420p yuva420p 20 10 "red@0.5" 1 "" 0.98 ;;
        eof-pass)          run_ssim_case eof-pass nv12 bgra yuv420p bgra 20 10 "red@0.5" 0.5 "eof_action=pass" "$MIN_SSIM" ;;
        unsupported-main)  run_unsupported_main_case ;;
        *)                 echo "ERROR: unknown case: $c" >&2; exit 2 ;;
    esac
done

if [ $fail -gt 0 ]; then
    exit 1
fi
if [ $pass -eq 0 ]; then
    exit 77
fi
exit 0
