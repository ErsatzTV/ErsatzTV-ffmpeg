#!/usr/bin/env bash
#
# Reproducer for
#   0035-avcodec-amfdec-fail-on-query-output-errors.patch
#
# With copy_output, some AMF runtimes fail to allocate every VP9 output copy
# (Raven Ridge / Vega 6, driver 31.0.21927: CreateTexture2D E_INVALIDARG,
# QueryOutput returns AMF_DIRECTX_FAILED). amfdec logged "Unknown result from
# QueryOutput 18" and returned EAGAIN, so ffmpeg never ended: it hangs, or at
# EOF aborts on "Assertion pkt failed at fftools/ffmpeg_dec.c".
#
# Cases:
#   copy    vp9_amf with -copy_output 1. PASS when ffmpeg exits nonzero
#           with the decode error and the copy_output hint. SKIP when the
#           runtime decodes every frame, since the error path is unreachable
#           there (RDNA2 driver 32.0.21045 does).
#   nocopy  vp9_amf without copy_output must still decode every frame.
#
# Needs VP9 hardware decode. Point INIT_HW_DEVICE at the AMD adapter on
# multi-GPU Windows boxes, e.g.
#   INIT_HW_DEVICE="-init_hw_device d3d11va=dx:1 -init_hw_device amf=hw@dx"
#
# Usage: amfdec-query-output-errors.sh [/path/to/ffmpeg]
#        CASES="copy" amfdec-query-output-errors.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"

CASES="${CASES:-copy nocopy}"
INIT_HW_DEVICE="${INIT_HW_DEVICE:--init_hw_device d3d11va=dx -init_hw_device amf=hw@dx}"
TIMEOUT="${TIMEOUT:-30}"
EXPECTED_FRAMES="${EXPECTED_FRAMES:-30}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sample="$here/../samples/vp9-320x240.webm"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

if [ ! -f "$sample" ]; then
    echo "ERROR: sample not found: $sample" >&2
    exit 2
fi

if ! "$FFMPEG" -hide_banner -decoders 2>/dev/null | grep -E '^ V[^ ]* +vp9_amf ' >/dev/null; then
    echo "this ffmpeg has no vp9_amf decoder; nothing to test" >&2
    exit 77
fi

pass=0; fail=0; skip=0

run_bounded() {
    local secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
        return $?
    fi

    "$@" &
    local pid=$! waited=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$secs" ]; then
            kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid"
    return $?
}

run_case() {
    local name="$1"; shift
    local log="$logdir/$name.log"
    local rc decoded

    # shellcheck disable=SC2086
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel verbose \
        $INIT_HW_DEVICE -hwaccel amf -hwaccel_output_format amf "$@" \
        -i "$sample" -map 0:v:0 -f null - >"$log" 2>&1
    rc=$?
    decoded=$(grep -o '[0-9]* frames decoded' "$log" | head -1 | cut -d' ' -f1)

    if [ $rc -eq 124 ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s; 0035 is missing"
        sed -n 's/^/       | /p' <<<"$(tail -3 "$log")"
        fail=$((fail + 1))
        return
    fi

    if grep -q "Assertion .* failed" "$log"; then
        echo "FAIL: $name - ffmpeg aborted (exit $rc); 0035 is missing"
        sed -n 's/^/       | /p' <<<"$(grep -E "Unknown result|Assertion" "$log" | tail -2)"
        fail=$((fail + 1))
        return
    fi

    if ! grep -q "dec:vp9_amf" "$log" || grep -q "Error while opening decoder" "$log"; then
        echo "SKIP: $name - ffmpeg did not decode with vp9_amf (no VP9 hardware decode?)"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|not (supported|available|found)|failed|cannot" "$log" | tail -3)"
        skip=$((skip + 1))
        return
    fi

    if [ $rc -eq 0 ] && [ "${decoded:-0}" -ge "$EXPECTED_FRAMES" ]; then
        if [ "$name" = copy ]; then
            echo "SKIP: $name - this runtime decodes all $decoded frames with copy_output; the error path is unreachable"
            skip=$((skip + 1))
        else
            echo "PASS: $name - $decoded frames decoded"
            pass=$((pass + 1))
        fi
        return
    fi

    if [ "$name" = copy ] && [ $rc -ne 0 ] &&
            grep -q "Failed to receive a decoded frame: AMF error" "$log" &&
            grep -q "may not support copy_output" "$log"; then
        echo "PASS: $name - ffmpeg failed with exit $rc after ${decoded:-0} frames:"
        sed -n 's/^/       | /p' <<<"$(grep -E "AMF error|copy_output for" "$log" | head -2)"
        pass=$((pass + 1))
        return
    fi

    echo "FAIL: $name - ffmpeg exited $rc, ${decoded:-0}/$EXPECTED_FRAMES frames decoded"
    sed -n 's/^/       | /p' <<<"$(grep -iE "error|failed|unknown result" "$log" | tail -3)"
    fail=$((fail + 1))
}

echo "ffmpeg:  $FFMPEG"
echo "version: $("$FFMPEG" -version 2>/dev/null | head -1)"
echo "device:  $INIT_HW_DEVICE"
echo

for case in $CASES; do
    case "$case" in
        copy)   run_case copy -copy_output 1 ;;
        nocopy) run_case nocopy ;;
        *) echo "unknown case: $case" >&2; exit 2 ;;
    esac
done

echo
echo "$pass passed, $fail failed, $skip skipped"

[ $fail -gt 0 ] && exit 1
[ $pass -eq 0 ] && exit 77
exit 0
