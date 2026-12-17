#!/usr/bin/env bash
# Reproducer for 0054-fftools-sync_queue-early-release-for-encoded-video.patch
#
# Verifies video-only early release in the encoder sync queue under -shortest
# with high-latency audio filtering (loudnorm + apad):
#   - trim-1.6s, trim-2.6s: short trims exit 0 with matching V and A duration
#   - short-eof: 1.0 s clip without -t (repeated) has no apad overshoot
#   - low-fps: 4.0 s 1 fps clip preserves full audio duration
#   - queue-depth: peak queued video frames stays bounded by BUF_DUR
#   - frame-rate: 24 fps source with -r 24 keeps 24/1 output frame rate
#   - default-unchanged: omitting the option preserves normal -shortest
#   - short-audio-enabled: with the option enabled and unpadded audio ending
#     first (without a high-latency filter), -shortest still stops video
#     promptly once audio finishes (note: delayed unpadded audio such as
#     loudnorm without apad cannot recall already-released video frames)
#   - separate-inputs-0031: cooperates with 0031 head-stream scheduling
#
# Usage: patches/tests/sync-queue-video-buf-duration.sh [ffmpeg]
# Env:   FFMPEG=ffmpeg  FFPROBE=ffprobe  TIMEOUT=60
#        BUF_OPT=-shortest_video_buf_duration  BUF_DUR=0.25  SHORT_EOF_RUNS=5
# Exit:  0 all passed, 1 a case failed, 2 setup error
set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
if [ -z "${FFPROBE:-}" ]; then
    cand="$(dirname "$FFMPEG")/ffprobe"
    if [ "$FFMPEG" != "$(basename "$FFMPEG")" ] && [ -x "$cand" ]; then
        FFPROBE="$cand"
    else
        FFPROBE="ffprobe"
    fi
fi
TIMEOUT="${TIMEOUT:-60}"
BUF_OPT="${BUF_OPT:--shortest_video_buf_duration}"
BUF_DUR="${BUF_DUR:-0.25}"
SHORT_EOF_RUNS="${SHORT_EOF_RUNS:-5}"

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi
if ! "$FFPROBE" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffprobe: $FFPROBE" >&2
    exit 2
fi

if [ -z "${VENC:-}" ]; then
    if "$FFMPEG" -hide_banner -encoders 2>/dev/null | grep -q ' libx264 '; then
        VENC="libx264"
    else
        VENC="mpeg2video"
    fi
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
pass() { echo "PASS: $1 - $2"; }
fail() { echo "FAIL: $1 - $2"; failures=$((failures + 1)); }

probe_stream_dur() {
    local file="$1" sel="$2"
    "$FFPROBE" -v error -select_streams "$sel" -show_packets \
        -show_entries packet=pts_time,duration_time -of csv=p=0 "$file" |
        awk -F, '
            $1 != "" && $1 != "N/A" {
                s = $1 + 0
                d = ($2 != "" && $2 != "N/A") ? ($2 + 0) : 0
                if (!seen || s < min_t) min_t = s
                if (!seen || s + d > max_t) max_t = s + d
                seen = 1
            }
            END { if (seen) printf "%.3f\n", max_t - min_t; else print "0.000" }
        '
}

probe_fps() {
    local file="$1"
    "$FFPROBE" -v error -select_streams v:0 \
        -show_entries stream=r_frame_rate,avg_frame_rate -of csv=p=0 "$file" |
        tr -d '\r'
}

within() {
    awk -v a="$1" -v b="$2" -v tol="$3" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d <= tol) }'
}

# Build synthetic inputs (bounded with -t and timeout)
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error \
    -f lavfi -i "testsrc2=size=320x240:rate=30:duration=10" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=10" \
    -t 10 -c:v "$VENC" -c:a aac -f mpegts "$work/in10s.ts" || {
    echo "ERROR: failed to generate in10s.ts" >&2; exit 2
}

timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error \
    -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=1" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=1" \
    -t 1 -c:v "$VENC" -c:a aac -f mpegts "$work/in1s.ts" || {
    echo "ERROR: failed to generate in1s.ts" >&2; exit 2
}

timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error \
    -f lavfi -i "testsrc2=size=320x240:rate=1:duration=4" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=4" \
    -t 4 -c:v "$VENC" -c:a aac "$work/in1fps.mp4" || {
    echo "ERROR: failed to generate in1fps.mp4" >&2; exit 2
}

timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error \
    -f lavfi -i "testsrc2=size=320x240:rate=24:duration=5" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=5" \
    -t 5 -c:v "$VENC" -c:a aac -f mpegts "$work/in24fps.ts" || {
    echo "ERROR: failed to generate in24fps.ts" >&2; exit 2
}

LOUDNORM="[0:a]loudnorm=I=-16:TP=-1.5:LRA=11,aresample=48000,apad[a]"

# 1 & 2. trim-1.6s and trim-2.6s
for dur in 1.6 2.6; do
    out="$work/trim_${dur}.ts"
    err="$work/trim_${dur}.err"
    timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
        -i "$work/in10s.ts" -filter_complex "$LOUDNORM" \
        -map 0:v -map "[a]" -c:v "$VENC" -c:a aac -t "$dur" \
        -shortest "$BUF_OPT" "$BUF_DUR" -f mpegts "$out" 2>"$err"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        msg=$(head -n 1 "$err" | tr -d '\r')
        fail "trim-${dur}s" "exited $rc ($msg)"
        continue
    fi
    vd=$(probe_stream_dur "$out" v:0)
    ad=$(probe_stream_dur "$out" a:0)
    if within "$vd" "$dur" 0.25 && within "$ad" "$dur" 0.25 && within "$vd" "$ad" 0.25; then
        pass "trim-${dur}s" "V=${vd}s A=${ad}s"
    else
        fail "trim-${dur}s" "V=${vd}s A=${ad}s (expected ~${dur}s)"
    fi
done

# 3. short-eof (repeated to catch timing races)
eof_ok=1
eof_summary=""
for run in $(seq 1 "$SHORT_EOF_RUNS"); do
    out="$work/eof_${run}.ts"
    err="$work/eof_${run}.err"
    timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
        -i "$work/in1s.ts" -filter_complex "$LOUDNORM" \
        -map 0:v -map "[a]" -c:v "$VENC" -c:a aac \
        -shortest "$BUF_OPT" "$BUF_DUR" -f mpegts "$out" 2>"$err"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        msg=$(head -n 1 "$err" | tr -d '\r')
        fail "short-eof" "run $run exited $rc ($msg)"
        eof_ok=0
        break
    fi
    vd=$(probe_stream_dur "$out" v:0)
    ad=$(probe_stream_dur "$out" a:0)
    eof_summary="${eof_summary} ${vd}/${ad}"
    if ! within "$vd" 1.0 0.20 || ! within "$ad" "$vd" 0.20; then
        fail "short-eof" "run $run V=${vd}s A=${ad}s (overshoot or truncation)"
        eof_ok=0
        break
    fi
done
if [ "$eof_ok" -eq 1 ]; then
    pass "short-eof" "${SHORT_EOF_RUNS} runs V/A:${eof_summary}"
fi

# 4. low-fps (4.0 s 1 fps)
out="$work/lowfps.ts"
err="$work/lowfps.err"
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -i "$work/in1fps.mp4" -filter_complex "$LOUDNORM" \
    -map 0:v -map "[a]" -c:v "$VENC" -c:a aac \
    -shortest "$BUF_OPT" "$BUF_DUR" -f mpegts "$out" 2>"$err"
rc=$?
if [ "$rc" -ne 0 ]; then
    msg=$(head -n 1 "$err" | tr -d '\r')
    fail "low-fps" "exited $rc ($msg)"
else
    vd=$(probe_stream_dur "$out" v:0)
    ad=$(probe_stream_dur "$out" a:0)
    if within "$vd" 4.0 0.25 && within "$ad" 4.0 0.25 && within "$vd" "$ad" 0.25; then
        pass "low-fps" "V=${vd}s A=${ad}s"
    else
        fail "low-fps" "V=${vd}s A=${ad}s (expected ~4.0s)"
    fi
fi

# 5. queue-depth on 10 s 30 fps source
log="$work/qdepth.log"
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel debug -y \
    -i "$work/in10s.ts" -filter_complex "$LOUDNORM" \
    -map 0:v -map "[a]" -c:v "$VENC" -c:a aac -t 10 \
    -shortest "$BUF_OPT" "$BUF_DUR" -f null - 2>"$log"
rc=$?
if [ "$rc" -ne 0 ]; then
    msg=$(grep -a -m1 'Unrecognized\|Error' "$log" | tr -d '\r')
    fail "queue-depth" "exited $rc ($msg)"
else
    peak=$(grep -a -o 'sq: send 0\|sq: receive 0' "$log" |
        awk '/send/ { h++ } /receive/ { h-- } h > m { m = h } END { print m + 0 }')
    max_allowed=$(awk -v d="$BUF_DUR" 'BEGIN { printf "%d\n", int(d * 30 + 0.999) + 4 }')
    if [ "$peak" -gt 0 ] && [ "$peak" -le "$max_allowed" ]; then
        pass "queue-depth" "peak=${peak} frames (limit <= ${max_allowed} for ${BUF_DUR}s at 30fps)"
    else
        fail "queue-depth" "peak=${peak} frames (limit <= ${max_allowed} for ${BUF_DUR}s at 30fps)"
    fi
fi

# 6. frame-rate (24 fps with -r 24)
out="$work/fps24.ts"
err="$work/fps24.err"
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -i "$work/in24fps.ts" -filter_complex "$LOUDNORM" \
    -map 0:v -map "[a]" -r 24 -c:v "$VENC" -c:a aac -t 5 \
    -shortest "$BUF_OPT" "$BUF_DUR" -f mpegts "$out" 2>"$err"
rc=$?
if [ "$rc" -ne 0 ]; then
    msg=$(head -n 1 "$err" | tr -d '\r')
    fail "frame-rate" "exited $rc ($msg)"
else
    fps=$(probe_fps "$out")
    if [ "$fps" = "24/1,24/1" ]; then
        pass "frame-rate" "r_frame_rate,avg_frame_rate=${fps}"
    else
        fail "frame-rate" "r_frame_rate,avg_frame_rate=${fps} (expected 24/1,24/1)"
    fi
fi

# 7. default-unchanged (no early-release option; audio genuinely ends before video)
out="$work/default.ts"
err="$work/default.err"
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=320x240:rate=30:duration=6" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
    -c:v "$VENC" -c:a aac -shortest -f mpegts "$out" 2>"$err"
rc=$?
if [ "$rc" -ne 0 ]; then
    msg=$(head -n 1 "$err" | tr -d '\r')
    fail "default-unchanged" "exited $rc ($msg)"
else
    vd=$(probe_stream_dur "$out" v:0)
    ad=$(probe_stream_dur "$out" a:0)
    if within "$vd" 2.0 0.25 && within "$ad" 2.0 0.25; then
        pass "default-unchanged" "V=${vd}s A=${ad}s"
    else
        fail "default-unchanged" "V=${vd}s A=${ad}s (expected ~2.0s)"
    fi
fi

# 8. short-audio-enabled (option enabled, unpadded audio ends before video without loudnorm)
# Note: when audio is delayed until demuxer EOF (e.g. loudnorm without apad),
# already-released video frames cannot be recalled. When audio is flowing and
# finishes first, -shortest still stops video promptly.
out="$work/short_audio_enabled.ts"
err="$work/short_audio_enabled.err"
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=320x240:rate=30:duration=6" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
    -c:v "$VENC" -c:a aac -shortest "$BUF_OPT" "$BUF_DUR" -f mpegts "$out" 2>"$err"
rc=$?
if [ "$rc" -ne 0 ]; then
    msg=$(head -n 1 "$err" | tr -d '\r')
    fail "short-audio-enabled" "exited $rc ($msg)"
else
    vd=$(probe_stream_dur "$out" v:0)
    ad=$(probe_stream_dur "$out" a:0)
    if within "$vd" 2.0 0.35 && within "$ad" 2.0 0.25; then
        pass "short-audio-enabled" "V=${vd}s A=${ad}s"
    else
        fail "short-audio-enabled" "V=${vd}s A=${ad}s (expected ~2.0s)"
    fi
fi

# 9. separate-inputs-0031 (combined check with 0031 head-stream scheduling)
out="$work/sep.ts"
log="$work/sep.log"
timeout "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel debug -y \
    -i "$work/in10s.ts" -i "$work/in10s.ts" \
    -filter_complex "[1:a]loudnorm=I=-16:TP=-1.5:LRA=11,aresample=48000,apad[a]" \
    -map 0:v -map "[a]" -c:v "$VENC" -c:a aac -t 8 \
    -shortest "$BUF_OPT" "$BUF_DUR" -f mpegts "$out" 2>"$log"
rc=$?
if [ "$rc" -ne 0 ]; then
    msg=$(grep -a -m1 'Unrecognized\|Error' "$log" | tr -d '\r')
    fail "separate-inputs-0031" "exited $rc ($msg)"
else
    vd=$(probe_stream_dur "$out" v:0)
    ad=$(probe_stream_dur "$out" a:0)
    peak=$(grep -a -o 'sq: send 0\|sq: receive 0' "$log" |
        awk '/send/ { h++ } /receive/ { h-- } h > m { m = h } END { print m + 0 }')
    max_allowed=$(awk -v d="$BUF_DUR" 'BEGIN { printf "%d\n", int(d * 30 + 0.999) + 4 }')
    if within "$vd" 8.0 0.25 && within "$ad" 8.0 0.25 && [ "$peak" -le "$max_allowed" ]; then
        pass "separate-inputs-0031" "V=${vd}s A=${ad}s peak=${peak} frames"
    else
        fail "separate-inputs-0031" "V=${vd}s A=${ad}s peak=${peak} frames (expected ~8.0s, peak <= ${max_allowed})"
    fi
fi

if [ "$failures" -ne 0 ]; then
    echo "FAILED: ${failures} case(s) failed"
    exit 1
fi
echo "ALL PASSED"
