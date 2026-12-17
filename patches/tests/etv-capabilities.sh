#!/usr/bin/env bash
# Reproducer for 0053-fftools-ffmpeg-add-etv-capabilities-report.patch
#
# Checks that `ffmpeg -hide_banner -etv_capabilities` exits 0 and emits
# schema_version 1 JSON containing all 19 named behavior capabilities.
#
# Usage: patches/tests/etv-capabilities.sh [ffmpeg]
# Env:   FFMPEG=ffmpeg  TIMEOUT=15
# Exit:  0 all passed, 1 a case failed
set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"
TIMEOUT="${TIMEOUT:-15}"

expected_caps=(
    paced_input_handles_sparse_subtitles
    shortest_schedules_separate_inputs
    qsv_decode_reliable
    qsv_fixed_pool_d3d11_reliable
    vaapi_hevc_surface_alignment
    vaapi_libplacebo_tonemap_safe
    skipped_picture_captions_reliable
    videotoolbox_caption_sei_reliable
    videotoolbox_hw_decode_fallback_reliable
    amf_decode_reliable
    amf_vpp_reliable
    amf_hevc_metadata_reliable
    cuda_pad_extended_formats
    hw_overlay_honors_visible_size
    vulkan_temporal_filter_lock_safe
    scale_vulkan_honors_frame_size
    rkmpp_forced_idr_exact
    rkmpp_nv15_swscale_safe
    shortest_video_early_release
)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

timeout "$TIMEOUT" "$FFMPEG" -hide_banner -etv_capabilities >"$tmp/out.json" 2>"$tmp/err.txt"
rc=$?
if [ "$rc" -ne 0 ]; then
    err=$(head -n 1 "$tmp/err.txt" | tr -d '\r')
    echo "FAIL: etv-capabilities - exited $rc ($err); 0053 is missing"
    exit 1
fi

out=$(tr -d '\r' < "$tmp/out.json")
if ! printf '%s\n' "$out" | grep -q '"schema_version": 1'; then
    echo "FAIL: etv-capabilities - missing schema_version 1; 0053 is missing"
    exit 1
fi

missing=()
for cap in "${expected_caps[@]}"; do
    if ! printf '%s\n' "$out" | grep -q "\"$cap\""; then
        missing+=("$cap")
    fi
done

if [ "${#missing[@]}" -gt 0 ]; then
    echo "FAIL: etv-capabilities - missing capabilities: ${missing[*]}; 0053 is incomplete"
    exit 1
fi

if command -v jq >/dev/null 2>&1; then
    if ! printf '%s\n' "$out" | jq -e '.schema_version == 1 and (.capabilities | type == "array")' >/dev/null 2>&1; then
        echo "FAIL: etv-capabilities - output is not valid JSON matching schema v1"
        exit 1
    fi
fi

echo "PASS: etv-capabilities - schema_version 1 with all ${#expected_caps[@]} capabilities"
