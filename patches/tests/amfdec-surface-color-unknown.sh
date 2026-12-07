#!/usr/bin/env bash
#
# Reproducer for
#   0044-avcodec-amfdec-keep-the-stream-color-when-the-surface-reports-none.patch
#
# amfdec (n9.0+, bccaf86a89) copies the colour properties of every decoded AMF
# surface onto the frame, and AMF's "unknown" values become unspecified. AMD
# driver 32.0.32015.7029 (RX 9060 XT) sets ColorProfile to -1 (unknown) on
# every output surface when copy_output is on (ErsatzTV always sets it), so
# each frame loses the colour matrix the bitstream signalled and a zscale
# conversion after hwdownload fails:
#
#   [Parsed_zscale_2] code 3074: no path between colorspaces
#   [fc#1] Error while filtering: Generic error in an external library
#
# Older runtimes (32.0.21045, 31.0.21924) leave ColorProfile off the surface,
# so every case passes there with or without the patch.
#
# Without copy_output the same runtime leaves ColorProfile off and every case
# passes unpatched, so AMF_DEC_OPTS defaults to "-copy_output 1".
#
# The clips are made with this ffmpeg's libx264/libx265, 30 frames each, tagged
# with setparams (-color_primaries/-color_trc given as output options don't
# reach the encoder).
#
# Cases:
#   h264_bt709    H.264 tagged BT.709. The first AMF-decoded frame must carry
#                 the same range, colorspace, primaries and transfer as a
#                 software decode of the same clip.
#   h264_bt601    The same, tagged SMPTE 170M.
#   hevc10_pq     HEVC Main 10 tagged BT.2020 / PQ, compared the same way.
#   tonemap_pq    The HEVC clip through hwdownload and zscale's linearize step
#                 (ErsatzTV's AMF tonemap chain). ffmpeg must exit 0 and
#                 output every frame.
#
# Point INIT_HW_DEVICE at the AMD adapter on multi-GPU Windows boxes, e.g.
#   INIT_HW_DEVICE="-init_hw_device d3d11va=dx:2 -init_hw_device amf=hw@dx"
# AMF_DEC_OPTS sets the decoder options (default "-copy_output 1"). Polaris
# (WX 3200) fails 10-bit HEVC with AMF error 18 under copy_output, patched or
# not; use AMF_DEC_OPTS= there.
#
# Usage: amfdec-surface-color-unknown.sh [/path/to/ffmpeg]
#        FFMPEG=/path/to/ffmpeg amfdec-surface-color-unknown.sh
#        CASES="hevc10_pq tonemap_pq" amfdec-surface-color-unknown.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"

CASES="${CASES:-h264_bt709 h264_bt601 hevc10_pq tonemap_pq}"
INIT_HW_DEVICE="${INIT_HW_DEVICE:--init_hw_device amf=hw}"
AMF_DEC_OPTS="${AMF_DEC_OPTS--copy_output 1}"
TIMEOUT="${TIMEOUT:-60}"
FRAMES=30

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

decoders="$("$FFMPEG" -hide_banner -decoders 2>/dev/null)"
if ! grep -qE '^ V[^ ]* +(h264|hevc)_amf ' <<<"$decoders"; then
    echo "this ffmpeg has no h264_amf/hevc_amf decoder; nothing to test" >&2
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

# make_clip NAME ENCODER PIX_FMT COLORSPACE PRIMARIES TRC [encoder options...]
make_clip() {
    local name="$1" enc="$2" pix="$3" spc="$4" pri="$5" trc="$6"; shift 6
    local out="$logdir/$name.mkv"
    [ -f "$out" ] && return 0
    if ! run_bounded "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -loglevel error -y \
            -f lavfi -i "testsrc2=s=640x360:r=30" -frames:v "$FRAMES" \
            -vf "setparams=range=tv:colorspace=$spc:color_primaries=$pri:color_trc=$trc" \
            -c:v "$enc" -pix_fmt "$pix" "$@" \
            "$out" >"$logdir/$name.make.log" 2>&1; then
        return 1
    fi
}

clip_for() {
    case "$1" in
        h264_bt709) make_clip h264_bt709 libx264 yuv420p bt709 bt709 bt709 && echo h264_bt709 ;;
        h264_bt601) make_clip h264_bt601 libx264 yuv420p smpte170m smpte170m smpte170m && echo h264_bt601 ;;
        hevc10_pq|tonemap_pq)
            make_clip hevc10_pq libx265 yuv420p10le bt2020nc bt2020 smpte2084 -x265-params log-level=error && echo hevc10_pq ;;
    esac
}

first_frame_color() {
    # showinfo prints the colour line right after the frame's "n:   0" line
    awk '/Parsed_showinfo/ && /n: *0 /{f=1; next} f && /Parsed_showinfo/ && /color_range:/{print; exit}' "$1" |
        grep -o 'color_range:[^ ]* color_space:[^ ]* color_primaries:[^ ]* color_trc:[^ ]*'
}

amf_decode() {
    local clip="$1" log="$2"; shift 2
    # shellcheck disable=SC2086
    run_bounded "$TIMEOUT" \
        "$FFMPEG" -nostdin -hide_banner -nostats -loglevel verbose \
        $INIT_HW_DEVICE -filter_hw_device hw \
        -hwaccel amf -hwaccel_output_format amf $AMF_DEC_OPTS \
        -i "$logdir/$clip.mkv" -map 0:v:0 "$@" -f null - >"$log" 2>&1
}

decoded_with_amf() {
    grep -qE "dec:(h264|hevc)_amf" "$1" && ! grep -q "Error while opening decoder" "$1"
}

# Polaris can't copy 10-bit HEVC output (0035 turns that into a clean exit)
copy_output_refused() {
    grep -q "AMF error 18" "$1"
}

run_compare() {
    local name="$1" clip="$2" fmt="$3"
    local log="$logdir/$name.log" ref="$logdir/$name.ref.log" rc got want

    amf_decode "$clip" "$log" -frames:v 2 -vf "hwdownload,format=$fmt,showinfo"
    rc=$?

    if ! decoded_with_amf "$log"; then
        echo "SKIP: $name - ffmpeg did not decode with AMF"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|not (supported|available|found)|no such|failed" "$log" | tail -3)"
        skip=$((skip + 1)); return
    fi
    if copy_output_refused "$log"; then
        echo "SKIP: $name - the runtime can't copy this output (AMF error 18); try AMF_DEC_OPTS="
        skip=$((skip + 1)); return
    fi
    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - ffmpeg exited $rc"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|failed" "$log" | tail -3)"
        fail=$((fail + 1)); return
    fi

    run_bounded "$TIMEOUT" "$FFMPEG" -nostdin -hide_banner -nostats -loglevel verbose \
        -i "$logdir/$clip.mkv" -map 0:v:0 -frames:v 2 -vf showinfo -f null - >"$ref" 2>&1
    got="$(first_frame_color "$log")"
    want="$(first_frame_color "$ref")"
    if [ -z "$want" ]; then
        echo "FAIL: $name - no software reference"
        fail=$((fail + 1)); return
    fi
    if [ "$got" != "$want" ]; then
        echo "FAIL: $name - AMF frame colour differs from software decode"
        echo "       | amf       $got"
        echo "       | software  $want"
        fail=$((fail + 1)); return
    fi
    echo "PASS: $name - $got"
    pass=$((pass + 1))
}

run_tonemap() {
    local name="$1" clip="$2"
    local log="$logdir/$name.log" rc out

    amf_decode "$clip" "$log" \
        -vf "hwdownload,format=p010,zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
    rc=$?

    if ! decoded_with_amf "$log"; then
        echo "SKIP: $name - ffmpeg did not decode with AMF"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|not (supported|available|found)|no such|failed" "$log" | tail -3)"
        skip=$((skip + 1)); return
    fi
    if copy_output_refused "$log"; then
        echo "SKIP: $name - the runtime can't copy this output (AMF error 18); try AMF_DEC_OPTS="
        skip=$((skip + 1)); return
    fi
    if grep -q "no path between colorspaces" "$log"; then
        echo "FAIL: $name - zscale: no path between colorspaces (frame lost its colour matrix; 0044 is missing)"
        fail=$((fail + 1)); return
    fi
    if [ $rc -ne 0 ]; then
        echo "FAIL: $name - ffmpeg exited $rc"
        sed -n 's/^/       | /p' <<<"$(grep -iE "error|failed" "$log" | tail -3)"
        fail=$((fail + 1)); return
    fi
    out=$(grep -o 'frame= *[0-9]*' "$log" | tail -1 | grep -o '[0-9]*$')
    if [ -z "$out" ]; then
        out=$(grep -oE '[0-9]+ frames encoded' "$log" | tail -1 | cut -d' ' -f1)
    fi
    if [ "${out:-0}" -lt "$FRAMES" ]; then
        echo "FAIL: $name - ${out:-0}/$FRAMES frames output"
        fail=$((fail + 1)); return
    fi
    echo "PASS: $name - $out frames tonemapped"
    pass=$((pass + 1))
}

echo "ffmpeg:  $FFMPEG"
echo "version: $("$FFMPEG" -version 2>/dev/null | head -1)"
echo "device:  $INIT_HW_DEVICE ${AMF_DEC_OPTS}"
echo

for case in $CASES; do
    if ! clip="$(clip_for "$case")" || [ -z "$clip" ]; then
        case "$case" in
            h264_bt709|h264_bt601|hevc10_pq|tonemap_pq)
                echo "SKIP: $case - could not make the clip (no libx264/libx265?)"
                skip=$((skip + 1)); continue ;;
            *) echo "unknown case: $case" >&2; exit 2 ;;
        esac
    fi
    case "$case" in
        h264_bt709|h264_bt601) run_compare "$case" "$clip" nv12 ;;
        hevc10_pq)             run_compare "$case" "$clip" p010 ;;
        tonemap_pq)            run_tonemap "$case" "$clip" ;;
    esac
done

echo
echo "$pass passed, $fail failed, $skip skipped"

[ $fail -gt 0 ] && exit 1
[ $pass -eq 0 ] && exit 77
exit 0
