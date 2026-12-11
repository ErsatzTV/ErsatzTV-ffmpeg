#!/usr/bin/env bash
#
# Reproducer for
#   0052-lavfi-vf_overlay_amf-add-d3d11-overlay-filter.patch
#
# Upstream FFmpeg has no AMF overlay filter, so compositing overlays onto AMF
# surfaces requires downloading to system memory and re-uploading. Patch 0052
# adds overlay_amf using D3D11 compute shaders for nv12/p010 main surfaces
# with bgra/rgba overlays.
#
# Synthetic lavfi inputs (no sample file):
#   main:    testsrc2 320x240 24 fps, 1 s (24 frames)
#   overlay: color 120x80 24 fps, 1 s (semi-transparent), compared via SSIM
#            against software overlay.
#
# Cases:
#   filter-present    ffmpeg -h filter=overlay_amf lists the filter
#   nv12-bgra         nv12 main + semi-transparent bgra overlay; SSIM >= 0.99
#   p010-bgra         p010le main + semi-transparent bgra overlay; SSIM >= 0.99
#   nv12-rgba         nv12 main + semi-transparent rgba overlay; SSIM >= 0.99
#   nv12-bgra-offset  nv12 main + bgra overlay at x=40:y=20; SSIM >= 0.99
#   nv12-bgra-center  nv12 main + bgra overlay at x=(W-w)/2:y=(H-h)/2; SSIM >= 0.99
#   eof-pass          shorter bgra overlay with eof_action=pass; SSIM >= 0.99
#   unsupported-main  yuv420p main is rejected with Unsupported main input format
#   nv12-encode       vpp_amf + overlay_amf -> h264_amf end-to-end smoke check
#
# Usage: overlay-amf.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg overlay-amf.sh
#        AMF_ADAPTER=2 overlay-amf.sh /path/to/ffmpeg
#        CASES="nv12-bgra p010-bgra" overlay-amf.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-filter-present nv12-bgra p010-bgra nv12-rgba nv12-bgra-offset nv12-bgra-center eof-pass unsupported-main nv12-encode}"
AMF_ADAPTER="${AMF_ADAPTER:-}"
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

HW_INIT=(-init_hw_device amf=hw -filter_hw_device hw)
if [ -n "$AMF_ADAPTER" ]; then
    HW_INIT=(-init_hw_device "d3d11va=dx:${AMF_ADAPTER}" -init_hw_device amf=hw@dx -filter_hw_device hw)
fi

run_bounded() {
    local secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
        return $?
    fi
    "$@"
}

has_amf() {
    "$FFMPEG" -nostdin -hide_banner -hwaccels 2>/dev/null | tr -d '\015' | grep -qx "amf"
}

amf_available() {
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        "${HW_INIT[@]}" \
        -f lavfi -i "color=c=black:size=64x64:rate=24:duration=0.1" \
        -vf "format=nv12,hwupload,hwdownload,format=nv12" \
        -f null - >"$logdir/amf_probe.log" 2>&1
}

if ! has_amf; then
    echo "SKIP: all - amf hwaccel is not built into $FFMPEG"
    exit 77
fi

AMF_OK=0
if amf_available; then
    AMF_OK=1
fi

run_filter_present_case() {
    "$FFMPEG" -nostdin -hide_banner -h filter=overlay_amf >"$logdir/help.txt" 2>&1
    if tr -d '\015' <"$logdir/help.txt" | grep -q "Filter overlay_amf"; then
        echo "PASS: filter-present - overlay_amf filter is available"
        pass=$((pass + 1))
    else
        echo "FAIL: filter-present - overlay_amf filter is missing; 0052 is missing"
        fail=$((fail + 1))
    fi
}

run_ssim_case() {
    local name="$1" main_fmt="$2" ovl_fmt="$3" cmp_fmt="$4"
    local x="$5" y="$6" ovl_color="$7" ovl_dur="$8" extra_opts="$9" min_ssim="${10}"
    local log="$logdir/$name.log"
    local rc ssim_all sw_opts=""

    if [ "$AMF_OK" -ne 1 ]; then
        echo "SKIP: $name - no working AMF device"
        skip=$((skip + 1))
        return
    fi

    if [ -n "$extra_opts" ]; then
        sw_opts=":${extra_opts}"
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel info \
        "${HW_INIT[@]}" \
        -f lavfi -i "testsrc2=size=$MAIN_SIZE:rate=24:duration=1" \
        -f lavfi -i "color=c=${ovl_color}:size=$OVL_SIZE:rate=24:duration=${ovl_dur}" \
        -filter_complex "\
[0:v]setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv,format=${main_fmt},split=2[m_amf][m_sw];\
[1:v]format=${ovl_fmt},split=2[o_amf][o_sw];\
[m_amf]hwupload[m_hw];\
[o_amf]hwupload[o_hw];\
[m_hw][o_hw]overlay_amf=x=${x}:y=${y}${sw_opts},hwdownload,format=${main_fmt},format=${cmp_fmt}[amf_out];\
[m_sw]format=${cmp_fmt}[m_ref];\
[m_ref][o_sw]overlay=x=${x}:y=${y}${sw_opts}:format=auto,format=${cmp_fmt}[sw_out];\
[amf_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - overlay_amf failed for ${main_fmt}+${ovl_fmt} (rc=$rc); 0052 is missing"
        tr -d '\015' <"$log" | grep -E "No such filter|Unsupported|Error" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
        return
    fi

    ssim_all=$(tr -d '\015' <"$log" | grep "SSIM " | tail -n 1 | sed -n 's/.*All:\([0-9.]*\).*/\1/p')
    if [ -z "$ssim_all" ]; then
        echo "FAIL: $name - no SSIM summary in output"
        fail=$((fail + 1))
        return
    fi

    if awk -v s="$ssim_all" -v min="$min_ssim" 'BEGIN { exit !(s + 0 >= min + 0) }'; then
        echo "PASS: $name - overlay_amf ${main_fmt}+${ovl_fmt} SSIM All=$ssim_all (>= $min_ssim)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $min_ssim"
        fail=$((fail + 1))
    fi
}

run_unsupported_main_case() {
    local log="$logdir/unsupported-main.log"
    local rc

    if [ "$AMF_OK" -ne 1 ]; then
        echo "SKIP: unsupported-main - no working AMF device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        "${HW_INIT[@]}" \
        -f lavfi -i "testsrc2=size=$MAIN_SIZE:rate=24:duration=0.2" \
        -f lavfi -i "color=c=red@0.5:size=$OVL_SIZE:rate=24:duration=0.2" \
        -filter_complex "\
[0:v]format=yuv420p,hwupload[m];\
[1:v]format=bgra,hwupload[o];\
[m][o]overlay_amf=x=0:y=0,hwdownload,format=yuv420p" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -ne 0 ] && tr -d '\015' <"$log" | grep -q "Unsupported main input format"; then
        echo "PASS: unsupported-main - overlay_amf rejected yuv420p with Unsupported main input format"
        pass=$((pass + 1))
    else
        echo "FAIL: unsupported-main - expected Unsupported main input format error (rc=$rc); 0052 is missing"
        tr -d '\015' <"$log" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
    fi
}

run_encode_case() {
    local log="$logdir/nv12-encode.log"
    local rc

    if [ "$AMF_OK" -ne 1 ]; then
        echo "SKIP: nv12-encode - no working AMF device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        "${HW_INIT[@]}" \
        -f lavfi -i "testsrc2=size=$MAIN_SIZE:rate=24:duration=1" \
        -f lavfi -i "color=c=red@0.5:size=$OVL_SIZE:rate=24:duration=1" \
        -filter_complex "\
[0:v]format=nv12,hwupload,vpp_amf=w=480:h=360[m];\
[1:v]format=bgra,hwupload[o];\
[m][o]overlay_amf=x=40:y=20" \
        -c:v h264_amf -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 0 ]; then
        echo "PASS: nv12-encode - vpp_amf + overlay_amf -> h264_amf succeeded"
        pass=$((pass + 1))
    else
        echo "FAIL: nv12-encode - vpp_amf + overlay_amf -> h264_amf failed (rc=$rc)"
        tr -d '\015' <"$log" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        filter-present)    run_filter_present_case ;;
        nv12-bgra)         run_ssim_case nv12-bgra nv12 bgra yuv420p 0 0 "red@0.5" 1 "" "$MIN_SSIM" ;;
        p010-bgra)         run_ssim_case p010-bgra p010le bgra yuv420p10le 0 0 "red@0.5" 1 "" "$MIN_SSIM" ;;
        nv12-rgba)         run_ssim_case nv12-rgba nv12 rgba yuv420p 0 0 "green@0.5" 1 "" "$MIN_SSIM" ;;
        nv12-bgra-offset)  run_ssim_case nv12-bgra-offset nv12 bgra yuv420p 40 20 "blue@0.5" 1 "" "$MIN_SSIM" ;;
        nv12-bgra-center)  run_ssim_case nv12-bgra-center nv12 bgra yuv420p "(W-w)/2" "(H-h)/2" "red@0.5" 1 "" "$MIN_SSIM" ;;
        eof-pass)          run_ssim_case eof-pass nv12 bgra yuv420p 20 10 "red@0.5" 0.5 "eof_action=pass" "$MIN_SSIM" ;;
        unsupported-main)  run_unsupported_main_case ;;
        nv12-encode)       run_encode_case ;;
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
