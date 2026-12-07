#!/usr/bin/env bash
#
# Reproducer for
#   0043-avcodec-rkmppenc-drain-in-flight-frames-before-forcing-idr.patch
#
# rkmppenc forces a keyframe with MPP_ENC_SET_IDR_FRAME, a context-level flag
# that MPP gives to the next frame its encoder thread dequeues. In async mode
# (the default without -flags low_delay) earlier frames are still queued, so
# one of them takes the IDR and the keyframe lands 1-2 frames early. HLS
# segments then split late, at the next real keyframe.
#
# Cases:
#   h264, hevc      30000/1001 fps, -force_key_frames every 2 s, -g 1000.
#                   Keyframes must be packets 0, 60, 120, 180 and 240
#                   (0, 2.002, 4.004, 6.006, 8.008 s).
#   h264_low_delay, hevc_low_delay
#                   The same with -flags low_delay (MPP_TIMEOUT_BLOCK, one frame
#                   in flight). Controls: these pass with and without the patch.
#   mjpeg_frames    mjpeg_rkmpp encodes all 30 frames (the patch keeps its EOS
#                   send/get loop).
#   h264_one_frame  A 1-frame h264_rkmpp encode returns one keyframe and EOF.
#
#   unpatched: h264 and hevc fail, forced keyframes 0-2 packets early and
#              varying run to run (0 58 118 178 238, 0 59 119 180 238; h264
#              sometimes doubles one, 59 and 60); the other cases pass
#   patched:   every case passes
#
# Usage: rkmppenc-forced-idr.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg rkmppenc-forced-idr.sh
#        CASES="h264 hevc" rkmppenc-forced-idr.sh
#
# ffprobe is taken from next to ffmpeg, or set FFPROBE.
#
# Exit: 0 all runnable cases passed, 1 any case failed, 2 cannot run ffmpeg,
# 77 no rkmpp encoder is usable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
FFPROBE="${FFPROBE:-$(dirname "$FFMPEG")/ffprobe}"
CASES="${CASES:-h264 hevc h264_low_delay hevc_low_delay mjpeg_frames h264_one_frame}"
TIMEOUT="${TIMEOUT:-120}"

WANT_KEYS="0 60 120 180 240"

if ! "$FFMPEG" -hide_banner -version >/dev/null 2>&1; then
    echo "ffmpeg not runnable: $FFMPEG" >&2
    exit 2
fi
if ! "$FFPROBE" -hide_banner -version >/dev/null 2>&1; then
    echo "ffprobe not runnable: $FFPROBE" >&2
    exit 2
fi

if command -v timeout >/dev/null 2>&1; then
    BOUND=(timeout "$TIMEOUT")
else
    BOUND=()
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0; skip=0

report() {
    if [ "$2" = 1 ]; then
        pass=$((pass + 1)); echo "PASS  $1  $3"
    else
        fail=$((fail + 1)); echo "FAIL  $1  $3"
    fi
}

have_encoder() {
    "$FFMPEG" -hide_banner -encoders 2>/dev/null | grep -E "^ V[^ ]* +$1 " >/dev/null
}

# encode <name> <encoder> <src> [ffmpeg output options...]
encode() {
    local name="$1" enc="$2" src="$3"; shift 3
    "${BOUND[@]}" "$FFMPEG" -nostdin -hide_banner -nostats -loglevel error -y \
        -f lavfi -i "$src" -vf format=nv12 -c:v "$enc" "$@" \
        "$WORK/$name.nut" >"$WORK/$name.log" 2>&1
}

# packets <file>: one line per video packet, "K" for keyframes. rkmppenc emits
# no B-frames, so packet order is frame order.
packets() {
    "$FFPROBE" -v error -select_streams v:0 -show_entries packet=flags \
        -of csv=p=0 "$1" 2>/dev/null
}

key_indices() {
    packets "$1" | awk '/K/ { printf "%s%d", sep, NR - 1; sep = " " } END { print "" }'
}

forced_idr() {
    local name="$1" enc="$2"; shift 2
    if ! have_encoder "$enc"; then
        skip=$((skip + 1)); echo "SKIP  $name  no $enc encoder"
        return
    fi
    if ! encode "$name" "$enc" "testsrc2=s=1280x720:r=30000/1001:d=10" \
        -b:v 5M -g 1000 -force_key_frames 'expr:gte(t,n_forced*2)' "$@"; then
        if grep -q -i "failed to init\|mpp_service\|Failed to create" "$WORK/$name.log"; then
            skip=$((skip + 1)); echo "SKIP  $name  $enc not usable: $(head -1 "$WORK/$name.log")"
            return
        fi
        report "$name" 0 "encode failed: $(head -2 "$WORK/$name.log" | tr '\n' ' ')"
        return
    fi
    local keys
    keys="$(key_indices "$WORK/$name.nut")"
    if [ "$keys" = "$WANT_KEYS" ]; then
        report "$name" 1 "keyframes at packets $keys"
    else
        report "$name" 0 "keyframes at packets ${keys:-none} (want $WANT_KEYS)"
    fi
}

for c in $CASES; do
    case "$c" in
        h264) forced_idr "$c" h264_rkmpp ;;
        hevc) forced_idr "$c" hevc_rkmpp ;;
        h264_low_delay) forced_idr "$c" h264_rkmpp -flags low_delay ;;
        hevc_low_delay) forced_idr "$c" hevc_rkmpp -flags low_delay ;;
        mjpeg_frames)
            if ! have_encoder mjpeg_rkmpp; then
                skip=$((skip + 1)); echo "SKIP  $c  no mjpeg_rkmpp encoder"
                continue
            fi
            if ! encode "$c" mjpeg_rkmpp "testsrc2=s=1280x720:r=30:d=1"; then
                report "$c" 0 "encode failed: $(head -2 "$WORK/$c.log" | tr '\n' ' ')"
                continue
            fi
            n="$(packets "$WORK/$c.nut" | wc -l)"
            [ "$n" -eq 30 ]; report "$c" "$(( $? == 0 ))" "$n of 30 frames"
            ;;
        h264_one_frame)
            if ! have_encoder h264_rkmpp; then
                skip=$((skip + 1)); echo "SKIP  $c  no h264_rkmpp encoder"
                continue
            fi
            if ! encode "$c" h264_rkmpp "testsrc2=s=1280x720:r=30" -frames:v 1; then
                report "$c" 0 "encode failed: $(head -2 "$WORK/$c.log" | tr '\n' ' ')"
                continue
            fi
            n="$(packets "$WORK/$c.nut" | wc -l)"
            keys="$(key_indices "$WORK/$c.nut")"
            [ "$n" -eq 1 ] && [ "$keys" = 0 ]
            report "$c" "$(( $? == 0 ))" "$n packet(s), keyframes at packets ${keys:-none}"
            ;;
        *) echo "unknown case: $c" >&2 ;;
    esac
done

echo "---- $pass passed, $fail failed, $skip skipped"
if [ $((pass + fail)) -eq 0 ]; then
    exit 77
fi
[ "$fail" -eq 0 ]
