#!/usr/bin/env bash
#
# Reproducer for
#   0048-lavfi-vf_scale_vt-add-format-option.patch
#
# Upstream scale_vt has no format option and always preserves the input
# hardware frames context sw_format, so VideoToolbox cannot convert between
# 8-bit (nv12) and 10-bit (p010) on the GPU. Patch 0048 adds the format
# option (nv12, p010) to scale_vt.
#
# Synthetic lavfi input (no sample file):
#   testsrc2 320x240 24 fps, 1 s (24 frames), converted via scale_vt and
#   compared via SSIM against software format/scale conversion.
#
# Cases:
#   format-option      ffmpeg -h filter=scale_vt exposes the format option
#   p010-to-nv12       p010le -> scale_vt=format=nv12; SSIM >= 0.99 vs software
#   nv12-to-p010       nv12 -> scale_vt=format=p010le; SSIM >= 0.99 vs software
#   scale-p010-to-nv12 p010le 320x240 -> scale_vt=w=160:h=120:format=nv12; SSIM >= 0.95
#   default-passthrough nv12 320x240 -> scale_vt=w=160:h=120 (no format option); SSIM >= 0.95
#   unsupported-format scale_vt=format=yuv420p fails with "Unsupported output format"
#
# Usage: scale-vt-format.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg scale-vt-format.sh
#        CASES="format-option p010-to-nv12" scale-vt-format.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-format-option p010-to-nv12 nv12-to-p010 scale-p010-to-nv12 default-passthrough unsupported-format}"
IN_SIZE="${IN_SIZE:-320x240}"
TIMEOUT="${TIMEOUT:-60}"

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

has_scale_vt() {
    "$FFMPEG" -nostdin -hide_banner -h filter=scale_vt >"$logdir/help.txt" 2>&1
    grep -q "Filter scale_vt" "$logdir/help.txt"
}

vt_available() {
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        -init_hw_device videotoolbox=vt -filter_hw_device vt \
        -f lavfi -i "color=c=black:size=64x64:rate=24:duration=0.1" \
        -vf "format=nv12,hwupload,hwdownload,format=nv12" \
        -f null - >"$logdir/vt_probe.log" 2>&1
}

if ! has_scale_vt; then
    echo "SKIP: all - scale_vt filter is not built into $FFMPEG"
    exit 77
fi

VT_OK=0
if vt_available; then
    VT_OK=1
fi

run_format_option_case() {
    if grep -qE "^[[:space:]]+format[[:space:]]+<pix_fmt>" "$logdir/help.txt"; then
        echo "PASS: format-option - scale_vt exposes format option"
        pass=$((pass + 1))
    else
        echo "FAIL: format-option - scale_vt does not expose format option; 0048 is missing"
        fail=$((fail + 1))
    fi
}

run_ssim_case() {
    local name="$1" in_fmt="$2" vt_filter="$3" out_fmt="$4" sw_filter="$5" cmp_fmt="$6" min_ssim="$7"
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
[0:v]setparams=colorspace=bt709:range=tv,format=${in_fmt},split=2[vt_in][sw_in];\
[vt_in]hwupload,${vt_filter},hwdownload,format=${out_fmt},format=${cmp_fmt}[vt_out];\
[sw_in]${sw_filter},format=${cmp_fmt}[sw_out];\
[vt_out][sw_out]ssim" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - ${vt_filter} failed (rc=$rc); 0048 is missing"
        grep -E "Option .* not found|Unsupported output format|Error" "$log" | head -3 | sed 's/^/       | /'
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
        echo "PASS: $name - ${vt_filter} SSIM All=$ssim_all (>= $min_ssim)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name - SSIM All=$ssim_all below $min_ssim"
        fail=$((fail + 1))
    fi
}

run_unsupported_format_case() {
    local log="$logdir/unsupported-format.log"
    local rc

    if [ "$VT_OK" -ne 1 ]; then
        echo "SKIP: unsupported-format - no working VideoToolbox device"
        skip=$((skip + 1))
        return
    fi

    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error \
        -init_hw_device videotoolbox=vt -filter_hw_device vt \
        -f lavfi -i "color=c=black:size=64x64:rate=24:duration=0.1" \
        -vf "format=nv12,hwupload,scale_vt=format=yuv420p,hwdownload,format=yuv420p" \
        -f null - >"$log" 2>&1
    rc=$?

    if [ $rc -ne 0 ] && grep -q "Unsupported output format: yuv420p" "$log"; then
        echo "PASS: unsupported-format - scale_vt rejected yuv420p with Unsupported output format"
        pass=$((pass + 1))
    else
        echo "FAIL: unsupported-format - expected Unsupported output format error (rc=$rc); 0048 is missing"
        head -3 "$log" | sed 's/^/       | /'
        fail=$((fail + 1))
    fi
}

for c in $CASES; do
    case "$c" in
        format-option)
            run_format_option_case ;;
        p010-to-nv12)
            run_ssim_case p010-to-nv12 p010le "scale_vt=format=nv12" nv12 "format=nv12" yuv420p 0.99 ;;
        nv12-to-p010)
            run_ssim_case nv12-to-p010 nv12 "scale_vt=format=p010le" p010le "format=p010le" yuv420p10le 0.99 ;;
        scale-p010-to-nv12)
            run_ssim_case scale-p010-to-nv12 p010le "scale_vt=w=160:h=120:format=nv12" nv12 "scale=160:120,format=nv12" yuv420p 0.95 ;;
        default-passthrough)
            run_ssim_case default-passthrough nv12 "scale_vt=w=160:h=120" nv12 "scale=160:120,format=nv12" yuv420p 0.95 ;;
        unsupported-format)
            run_unsupported_format_case ;;
        *)
            echo "ERROR: unknown case: $c" >&2; exit 2 ;;
    esac
done

if [ $fail -gt 0 ]; then
    exit 1
fi
if [ $pass -eq 0 ]; then
    exit 77
fi
exit 0
