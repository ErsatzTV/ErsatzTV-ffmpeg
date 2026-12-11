#!/usr/bin/env bash
#
# Reproducer for
#   0051-lavfi-vf_pad_amf-add-d3d11-pad-filter.patch
#
# Upstream FFmpeg has no AMF pad filter, so padding AMF surfaces requires
# downloading to system memory and re-uploading. Patch 0051 adds pad_amf
# using D3D11 compute shaders for 8-bit nv12 and 10-bit p010 AMF surfaces.
#
# Synthetic lavfi input (no sample file):
#   testsrc2 320x240 24 fps, 1 s (24 frames), padded to 480x360 and compared
#   via SSIM against software pad.
#
# Cases:
#   filter-present  ffmpeg -h filter=pad_amf lists the filter
#   nv12            nv12 8-bit centered black pad (bt709, tv); SSIM >= 0.999
#   p010            p010le 10-bit centered black pad (bt709, tv); SSIM >= 0.999
#   p010-color      p010le 10-bit centered red pad (bt709, tv); SSIM >= 0.99
#   nv12-offset     nv12 8-bit explicit x=40:y=20 pad; SSIM >= 0.999
#   nv12-full-range nv12 8-bit full-range black pad; SSIM >= 0.999
#   nv12-encode     vpp_amf + pad_amf -> h264_amf end-to-end smoke check
#
# Usage: pad-amf.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg pad-amf.sh
#        AMF_ADAPTER=2 pad-amf.sh /path/to/ffmpeg
#        CASES="nv12 p010" pad-amf.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-filter-present nv12 p010 p010-color nv12-offset nv12-full-range nv12-encode}"
AMF_ADAPTER="${AMF_ADAPTER:-}"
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
    "$FFMPEG" -nostdin -hide_banner -h filter=pad_amf >"$logdir/help.txt" 2>&1
    if tr -d '\015' <"$logdir/help.txt" | grep -q "Filter pad_amf"; then
        echo "PASS: filter-present - pad_amf filter is available"
        pass=$((pass + 1))
    else
        echo "FAIL: filter-present - pad_amf filter is missing; 0051 is missing"
        fail=$((fail + 1))
    fi
}

run_ssim_case() {
    local name="$1" fmt="$2" cmp_fmt="$3" x="$4" y="$5" color="$6" range="$7" min_ssim="$8"
    local log="$logdir/$name.log"
    local rc ssim_all

    if [ "$AMF_OK" -ne 1 ]; then
        echo "SKIP: $name - no working AMF device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel info \
        "${HW_INIT[@]}" \
        -f lavfi -i "testsrc2=size=$IN_SIZE:rate=24:duration=1" \
        -filter_complex "\
[0:v]setparams=colorspace=bt709:range=${range},format=${fmt},split=2[amf_in][sw_in];\
[amf_in]hwupload,pad_amf=${OUT_W}:${OUT_H}:${x}:${y}:color=${color},hwdownload,format=${fmt},format=${cmp_fmt}[amf_out];\
[sw_in]format=${cmp_fmt},pad=${OUT_W}:${OUT_H}:${x}:${y}:color=${color}[sw_out];\
[amf_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - pad_amf failed for ${fmt} (rc=$rc); 0051 is missing"
        tr -d '\015' <"$log" | grep -E "No such filter|Unsupported input format|Error" | head -3 | sed 's/^/       | /'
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
        echo "PASS: $name - pad_amf ${fmt} (${color}, ${range}) SSIM All=$ssim_all (>= $min_ssim)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $min_ssim"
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
        -f lavfi -i "testsrc2=size=$IN_SIZE:rate=24:duration=1" \
        -vf "format=nv12,hwupload,vpp_amf=w=480:h=270,pad_amf=480:360:-1:-1:color=black" \
        -c:v h264_amf -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 0 ]; then
        echo "PASS: nv12-encode - vpp_amf + pad_amf -> h264_amf succeeded"
        pass=$((pass + 1))
    else
        echo "FAIL: nv12-encode - vpp_amf + pad_amf -> h264_amf failed (rc=$rc)"
        tr -d '\015' <"$log" | head -3 | sed 's/^/       | /'
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        filter-present)  run_filter_present_case ;;
        nv12)            run_ssim_case nv12 nv12 yuv420p -1 -1 black tv "$MIN_SSIM" ;;
        p010)            run_ssim_case p010 p010le yuv420p10le -1 -1 black tv "$MIN_SSIM" ;;
        p010-color)      run_ssim_case p010-color p010le yuv420p10le -1 -1 red tv 0.99 ;;
        nv12-offset)     run_ssim_case nv12-offset nv12 yuv420p 40 20 black tv "$MIN_SSIM" ;;
        nv12-full-range) run_ssim_case nv12-full-range nv12 yuv420p -1 -1 black pc "$MIN_SSIM" ;;
        nv12-encode)     run_encode_case ;;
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
