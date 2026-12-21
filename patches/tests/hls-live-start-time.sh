#!/usr/bin/env bash
#
# Reproducer for 0055-avformat-hls-start-live-streams-at-the-first-packet.patch
#
# The hls demuxer starts a live playlist 3 segments from the end, but reported
# the start of the segment list as start_time. ffmpeg subtracts start_time, so
# the output started with a gap as long as the skipped segments.
#
# The inputs are live playlists (no EXT-X-ENDLIST) with 2 s segments, made with
# lavfi. "shallow" lists 7 segments (8 s gap), "deep" lists 22 (38 s gap).
#
#   start-time     start_time is the timestamp of the first packet, not the
#                  start of the segment list
#   shallow-audio  -t 4 writes 4 s of audio; unpatched: empty
#   shallow-video  -t 4 writes 4 s of moving video; unpatched: empty
#   deep-igndts    the same with H.264 B-frames, AAC and -fflags +igndts;
#                  unpatched: empty or copies of one frame. Needs libx264.
#   seek           a seek to the third segment of the deep playlist lands there.
#                  Also passes unpatched; it fails if the seek origin moves
#                  together with start_time.
#
# Usage: hls-live-start-time.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg CASES="shallow-audio seek" hls-live-start-time.sh
#
# Env: CASES, TIMEOUT (seconds for each ffmpeg run, default 30).
#
# Exit: 0 all cases that could run passed, 1 a case failed, 2 cannot run ffmpeg
# or make the inputs, 77 no case could run.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
CASES="${CASES:-start-time shallow-audio shallow-video deep-igndts seek}"
TIMEOUT="${TIMEOUT:-30}"

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

# macOS has no timeout(1)
if command -v timeout >/dev/null 2>&1; then
    # a live playlist never ends, and ffmpeg can ignore SIGTERM while it polls
    run() { timeout -k 2 "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner "$@"; }
else
    run() { perl -e 'alarm shift; exec @ARGV' "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner "$@"; }
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2

passed=0
failed=0
pass() { echo "PASS: $1 - $2"; passed=$((passed + 1)); }
fail() { echo "FAIL: $1 - $2; 0055 is missing"; failed=$((failed + 1)); }
skip() { echo "SKIP: $1 - $2"; }

# make_live <name> <segments listed> <duration> <video encoder args...>
make_live() {
    local name="$1" size="$2" duration="$3"
    shift 3
    [ -f "$name.m3u8" ] && return 0
    run -loglevel error -f lavfi -i "testsrc2=s=320x240:r=30000/1001" \
        -f lavfi -i "sine=f=440:r=48000" -t "$duration" -c:a mp2 "$@" -g 60 \
        -output_ts_offset 1000 -f hls -hls_time 2.002 -hls_list_size "$size" \
        -hls_flags omit_endlist -hls_segment_filename "${name}_%02d.ts" "$name.m3u8" &&
        return 0
    echo "ERROR: cannot make the $name playlist" >&2
    exit 2
}

mpeg2=(-c:v mpeg2video -b:v 1M -bf 2 -sc_threshold 1000000000)
make_shallow() { make_live shallow 7 24.024 "${mpeg2[@]}"; }
make_deep() { make_live deep 0 44.044 "${mpeg2[@]}"; }

# check_video <case> <playlist> <input args...>: 4 s of video, about 120 frames
check_video() {
    local name="$1" playlist="$2" distinct
    shift 2
    rm -f out.ts
    run -loglevel error "$@" -i "$playlist" \
        -filter_complex "[0:a]aresample=async=1,apad[a]" -map 0:v -map "[a]" \
        -c:v mpeg2video -b:v 1M -c:a mp2 -t 4 -shortest -y out.ts
    distinct=$(run -loglevel error -i out.ts -map 0:v -f framemd5 - 2>/dev/null |
        awk '!/^#/ { print $NF }' | sort -u | wc -l | tr -d ' ')
    if [ "$distinct" -ge 100 ]; then
        pass "$name" "$distinct distinct frames in 4 s"
    else
        fail "$name" "$distinct distinct frames in 4 s, expected about 120"
    fi
}

for case in $CASES; do
    case "$case" in
    start-time)
        make_shallow
        # the list starts at segment 5 of 12, playback at segment 9
        start=$(run -i shallow.m3u8 -map 0:a -t 0.1 -f null - 2>&1 |
            sed -n 's/.*start: \([0-9.]*\).*/\1/p' | head -n 1)
        if awk -v s="${start:-0}" 'BEGIN { exit !(s >= 1018 && s <= 1021) }'; then
            pass "$case" "start_time $start is in the first segment that is played"
        else
            fail "$case" "start_time ${start:-unknown}, expected about 1019"
        fi
        ;;
    shallow-audio)
        make_shallow
        rm -f out.raw
        run -loglevel error -i shallow.m3u8 -map 0:a -t 4 -ac 1 -ar 48000 \
            -c:a pcm_s16le -f s16le -y out.raw
        bytes=$(wc -c <out.raw 2>/dev/null | tr -d ' ')
        if [ "${bytes:-0}" -ge 380000 ]; then
            pass "$case" "$bytes bytes of PCM for 4 s"
        else
            fail "$case" "${bytes:-0} bytes of PCM for 4 s, expected 384000"
        fi
        ;;
    shallow-video)
        make_shallow
        check_video "$case" shallow.m3u8
        ;;
    deep-igndts)
        if [[ "$("$FFMPEG" -hide_banner -encoders 2>/dev/null)" != *" libx264 "* ]]; then
            skip "$case" "no libx264"
            continue
        fi
        make_live deep264 0 44.044 -c:a aac -c:v libx264 -preset ultrafast \
            -x264-params bframes=2:b-adapt=0 -sc_threshold 0
        check_video "$case" deep264.m3u8 -fflags +igndts
        ;;
    seek)
        make_deep
        # the third segment covers about 1005.4 to 1007.4
        pts=$(run -loglevel error -seek_timestamp 1 -ss 1006 -copyts -i deep.m3u8 \
            -map 0:v -c copy -frames:v 1 -f framecrc - |
            awk -F, '/^#tb 0/ { split($0, tb, /[ \/]/) } !/^#/ { print $3 * tb[3] / tb[4]; exit }')
        if awk -v p="${pts:-0}" 'BEGIN { exit !(p >= 1003 && p <= 1008) }'; then
            pass "$case" "seek to 1006 starts at $pts"
        else
            echo "FAIL: $case - seek to 1006 starts at ${pts:-nothing}; the seek origin is wrong"
            failed=$((failed + 1))
        fi
        ;;
    *)
        echo "ERROR: unknown case: $case" >&2
        exit 2
        ;;
    esac
done

[ "$failed" -gt 0 ] && exit 1
[ "$passed" -gt 0 ] || exit 77
exit 0
