#!/usr/bin/env bash
#
# Reproducer for
#   0036-lavfi-vf_vpp_amf-use-dx11-compute-device.patch
#
# vf_vpp_amf left AMF_VIDEO_CONVERTER_COMPUTE_DEVICE at auto, and on a DX11
# context the AMF runtime then runs the converter on OpenCL. The crash this
# patch avoids (Vega APUs under memory pressure, 0xC0000005 in opencl.dll)
# takes minutes of system memory pressure to hit, so this checks the cause
# instead: whether ffmpeg loads opencl.dll or amdocl64.dll while vpp_amf runs.
#
# Cases:
#   scale  AMF decode -> vpp_amf scale to 1280x720 -> hwdownload, paced at 1x
#          so the process can be inspected. PASS when every frame comes out
#          and neither OpenCL module was ever loaded.
#
# Windows only (Git Bash or MSYS2; uses tasklist). Point INIT_HW_DEVICE at the
# AMD adapter on multi-GPU boxes, e.g.
#   INIT_HW_DEVICE="-init_hw_device d3d11va=dx:1 -init_hw_device amf=hw@dx"
#
# Usage: vpp-amf-dx11-compute-device.sh [/path/to/ffmpeg]
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"

CASES="${CASES:-scale}"
INIT_HW_DEVICE="${INIT_HW_DEVICE:--init_hw_device d3d11va=dx -init_hw_device amf=hw@dx}"
TIMEOUT="${TIMEOUT:-30}"
LOOPS="${LOOPS:-2}"
EXPECTED_FRAMES="${EXPECTED_FRAMES:-$((50 * (LOOPS + 1)))}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sample="$here/../samples/h264-1920x1080-coded-1088.mkv"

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

if ! command -v tasklist >/dev/null 2>&1; then
    echo "no tasklist; this check needs Windows (Git Bash or MSYS2)" >&2
    exit 77
fi

if ! "$FFMPEG" -hide_banner -filters 2>/dev/null | grep -E '^ [^ ]* +vpp_amf ' >/dev/null; then
    echo "this ffmpeg has no vpp_amf filter; nothing to test" >&2
    exit 77
fi

pass=0; fail=0; skip=0

opencl_modules() {
    # MSYS tasklist needs // for its / switches
    tasklist //M //FI "PID eq $1" //FO CSV //NH 2>/dev/null |
        tr ',' '\n' | tr -d '"\r' | grep -ioE '^(opencl|amdocl64)\.dll$' | sort -fu | tr '\n' ' '
}

run_case() {
    local name="$1"; shift
    local log="$logdir/$name.log"
    local pid winpid rc frames seen="" waited=0

    # shellcheck disable=SC2086
    "$FFMPEG" -nostdin -hide_banner -nostats -loglevel verbose \
        $INIT_HW_DEVICE -hwaccel amf -hwaccel_output_format amf \
        -re -stream_loop "$LOOPS" -i "$sample" \
        -map 0:v:0 -vf "$1" -f null - >"$log" 2>&1 &
    pid=$!
    winpid=$(cat "/proc/$pid/winpid" 2>/dev/null || echo "$pid")

    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$((TIMEOUT * 2))" ]; then
            kill -9 "$pid" 2>/dev/null
            break
        fi
        seen="$seen $(opencl_modules "$winpid")"
        sleep 0.5
        waited=$((waited + 1))
    done
    wait "$pid"
    rc=$?
    seen=$(tr ' ' '\n' <<<"$seen" | grep . | sort -fu | tr '\n' ' ')
    frames=$(grep -oE 'Output stream #0:0 \(video\): [0-9]+ frames' "$log" | grep -oE '[0-9]+ frames' | cut -d' ' -f1)

    if [ "$waited" -ge "$((TIMEOUT * 2))" ]; then
        echo "FAIL: $name - ffmpeg did not exit within ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if grep -qE "Parsed_vpp_amf.*(CreateComponent|Init\(\)) failed|Device creation failed|Error (opening|initializing|reinitializing) filter" "$log"; then
        echo "SKIP: $name - vpp_amf could not start on this device (exit $rc)"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|failed" "$log" | tail -3)"
        skip=$((skip + 1))
        return
    fi

    if [ $rc -ne 0 ] || [ "${frames:-0}" -lt "$EXPECTED_FRAMES" ]; then
        echo "FAIL: $name - ffmpeg exited $rc, ${frames:-0}/$EXPECTED_FRAMES frames${seen:+, loaded $seen}"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|failed" "$log" | tail -3)"
        fail=$((fail + 1))
        return
    fi

    if [ -n "$seen" ]; then
        echo "FAIL: $name - ffmpeg loaded ${seen% }; vpp_amf ran on OpenCL, 0036 is missing"
        fail=$((fail + 1))
        return
    fi

    if grep -q "ComputeDevice) failed" "$log"; then
        echo "PASS: $name - $frames frames, no OpenCL (runtime rejected ComputeDevice, but did not load OpenCL)"
    else
        echo "PASS: $name - $frames frames, opencl.dll and amdocl64.dll never loaded"
    fi
    pass=$((pass + 1))
}

echo "ffmpeg:  $FFMPEG"
echo "version: $("$FFMPEG" -version 2>/dev/null | head -1)"
echo "device:  $INIT_HW_DEVICE"
echo

for case in $CASES; do
    case "$case" in
        scale) run_case scale "vpp_amf=w=1280:h=720,hwdownload,format=nv12" ;;
        *) echo "unknown case: $case" >&2; exit 2 ;;
    esac
done

echo
echo "$pass passed, $fail failed, $skip skipped"

[ $fail -gt 0 ] && exit 1
[ $pass -eq 0 ] && exit 77
exit 0
