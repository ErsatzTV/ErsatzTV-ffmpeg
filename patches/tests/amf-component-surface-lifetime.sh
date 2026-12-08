#!/usr/bin/env bash
#
# Reproducer for
#   0045-lavfi-lavc-amf-keep-components-alive-until-their-surfaces-are-released.patch
#
# AMF filter components (vpp_amf / AMFVideoConverter) and AMF decoders (with
# copy_output=0) attach raw, non-refcounted AMFSurfaceObserver pointers to the
# AMFSurfaces they emit. When filter_thread or decoder_thread exits on EOF and
# calls Terminate()/Release() while downstream threads (e.g. h264_amf encoder)
# are still releasing those surfaces, AMFSurfaceImpl::NotifyObservers can invoke
# OnSurfaceDataRelease() on a destroyed pool/CRITICAL_SECTION (0xC0000005 in
# ntdll!RtlpWaitOnCriticalSection or amfrtdrv64.dll).
#
# Because ~AMFRenderTargetSurfacePoolOwner() calls RemoveObserver() during
# teardown, a plain ffmpeg run only crashes inside a narrow race window. This
# test uses cdb.exe with breakpoints strictly in amfrtdrv64.dll (resolved
# dynamically from the loaded driver's PE tables and string/vtable xrefs, with
# no hardcoded ffmpeg or per-driver offsets) to deterministically check the
# root-cause teardown invariant:
#
# Cases:
#   vpp     amfdec (-copy_output 1) -> vpp_amf -> h264_amf. PASS when every
#           ~AMFRenderTargetSurfacePoolOwner() call enters with zero outstanding
#           active surfaces (m_ActiveSurfaces._Mysize == 0). Set TRIGGER_CRASH=1
#           (with Full Page Heap enabled on ffmpeg.exe) to also force the exact
#           0xC0000005 UAF access violation on unpatched builds.
#   amfdec  amfdec (-copy_output 0) -> h264_amf (no vpp_amf). PASS when dec0
#           does not delete AMFVideoDecoderUVDImpl's observer CRITICAL_SECTION
#           while enc0 is still alive/draining.
#
# Windows only (Git Bash or MSYS2; needs cdb.exe from WinDbg / Windows SDK
# and Python 3). If the loaded amfrtdrv64.dll layout cannot be resolved cleanly,
# the affected case SKIPs (exit 77) rather than producing a false PASS.
#
# Point INIT_HW_DEVICE at the AMD adapter on multi-GPU boxes, e.g.
#   INIT_HW_DEVICE="-init_hw_device d3d11va=dx:1 -init_hw_device amf=hw@dx"
#
# Usage: amf-component-surface-lifetime.sh [/path/to/ffmpeg]
#        CASES="vpp" TRIGGER_CRASH=1 amf-component-surface-lifetime.sh /path/to/ffmpeg
#
# Exit: 0 all runnable cases passed, 1 any case failed, 77 nothing was runnable.

set -uo pipefail

FFMPEG="${1:-${FFMPEG:-ffmpeg}}"

CASES="${CASES:-vpp amfdec}"
INIT_HW_DEVICE="${INIT_HW_DEVICE:--init_hw_device d3d11va=dx -init_hw_device amf=hw@dx}"
TIMEOUT="${TIMEOUT:-30}"
TRIGGER_CRASH="${TRIGGER_CRASH:-0}"
CDB="${CDB:-}"
PYTHON="${PYTHON:-}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sample="${SAMPLE:-$here/../samples/h264-1920x1080-coded-1088.mkv}"

logdir="$(mktemp -d)"
trap 'rm -rf "$logdir"' EXIT

to_win_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s\n' "$1"
    fi
}

to_posix_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -u "$1"
    else
        printf '%s\n' "$1"
    fi
}

find_cdb() {
    if [ -n "$CDB" ]; then
        [ -f "$CDB" ] && { printf '%s\n' "$CDB"; return 0; }
        return 1
    fi
    local c loc
    for c in \
        /c/Program\ Files/WindowsApps/Microsoft.WinDbg_*_x64__8wekyb3d8bbwe/amd64/cdb.exe \
        "/c/Program Files (x86)/Windows Kits/10/Debuggers/x64/cdb.exe" \
        "/c/Program Files/Windows Kits/10/Debuggers/x64/cdb.exe"
    do
        if [ -f "$c" ]; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    if command -v powershell.exe >/dev/null 2>&1; then
        loc="$(powershell.exe -NoProfile -Command '(Get-AppxPackage Microsoft.WinDbg | Select-Object -First 1).InstallLocation' 2>/dev/null | tr -d '\r')"
        if [ -n "$loc" ]; then
            c="$(to_posix_path "$loc")/amd64/cdb.exe"
            if [ -f "$c" ]; then
                printf '%s\n' "$c"
                return 0
            fi
        fi
    fi
    command -v cdb.exe 2>/dev/null || return 1
}

find_python() {
    if [ -n "$PYTHON" ]; then
        "$PYTHON" -c "import sys; assert sys.version_info[0] == 3" >/dev/null 2>&1 && { printf '%s\n' "$PYTHON"; return 0; }
        return 1
    fi
    local p
    for p in python3 python; do
        if command -v "$p" >/dev/null 2>&1 && "$p" -c "import sys; assert sys.version_info[0] == 3" >/dev/null 2>&1; then
            command -v "$p"
            return 0
        fi
    done
    return 1
}

run_cdb() {
    if command -v timeout >/dev/null 2>&1; then
        MSYS2_ARG_CONV_EXCL='*' timeout "$TIMEOUT" "$CDB_BIN" "$@" </dev/null >/dev/null 2>&1
    else
        MSYS2_ARG_CONV_EXCL='*' "$CDB_BIN" "$@" </dev/null >/dev/null 2>&1
    fi
}

if ! "$FFMPEG" -version >/dev/null 2>&1; then
    echo "ERROR: cannot run ffmpeg: $FFMPEG" >&2
    exit 2
fi

if [ ! -f "$sample" ]; then
    echo "ERROR: sample not found: $sample" >&2
    exit 2
fi

CDB_BIN="$(find_cdb || true)"
if [ -z "$CDB_BIN" ]; then
    echo "no cdb.exe found; this check needs Windows + WinDbg / Windows SDK debuggers" >&2
    exit 77
fi

PYTHON_BIN="$(find_python || true)"
if [ -z "$PYTHON_BIN" ]; then
    echo "no Python 3 found; needed to resolve amfrtdrv64.dll RVAs dynamically" >&2
    exit 77
fi

if ! "$FFMPEG" -hide_banner -filters 2>/dev/null | grep -E '^ [^ ]* +vpp_amf ' >/dev/null; then
    echo "this ffmpeg has no vpp_amf filter; nothing to test" >&2
    exit 77
fi

ffmpeg_win="$(to_win_path "$FFMPEG")"
sample_win="$(to_win_path "$sample")"

# Probe which amfrtdrv64.dll this ffmpeg + INIT_HW_DEVICE actually loads.
probe_amfrtdrv64() {
    local log="$logdir/probe.log"
    local cf="$logdir/probe_cdb.txt"
    local log_win cf_win
    log_win="$(to_win_path "$log")"
    cf_win="$(to_win_path "$cf")"

    cat >"$cf" <<'EOF'
sxe -c ".echo === AMFRTDRV64_LOADED ===; lmvm amfrtdrv64; q" ld:amfrtdrv64
g
EOF

    # shellcheck disable=SC2086
    run_cdb -G -logo "$log_win" -cf "$cf_win" \
        "$ffmpeg_win" -threads 1 -nostdin -hide_banner -loglevel error \
        $INIT_HW_DEVICE -f lavfi -i color=black:s=64x64:d=0.04 -frames:v 1 -f null -

    if ! grep -qE '^=== AMFRTDRV64_LOADED ===' "$log"; then
        return 1
    fi
    DRV_PATH="$(sed -n 's/^[[:space:]]*Image path:[[:space:]]*//p' "$log" | tr -d '\r' | head -1)"
    DRV_VER="$(sed -n 's/^[[:space:]]*File version:[[:space:]]*//p' "$log" | tr -d '\r' | head -1)"
    [ -n "$DRV_PATH" ]
}

resolve_driver_rvas() {
    local dll_path="$1"
    "$PYTHON_BIN" - "$dll_path" <<'PYEOF'
import bisect, pathlib, struct, sys

data = pathlib.Path(sys.argv[1]).read_bytes()
pe = struct.unpack_from('<I', data, 0x3c)[0]
nsec = struct.unpack_from('<H', data, pe + 6)[0]
opt_sz = struct.unpack_from('<H', data, pe + 20)[0]
img_base = struct.unpack_from('<Q', data, pe + 24 + 24)[0]
pdata_rva, pdata_sz = struct.unpack_from('<II', data, pe + 24 + 112 + 3 * 8)

sec_off = pe + 24 + opt_sz
secs = []
for i in range(nsec):
    o = sec_off + i * 40
    name = data[o:o+8].rstrip(b'\0').decode(errors='replace')
    vsize, vaddr, rsize, rptr = struct.unpack_from('<IIII', data, o + 8)
    secs.append((name, vaddr, vsize, rptr, rsize))

def off_to_rva(off):
    for _, vaddr, _, rptr, rsize in secs:
        if rptr <= off < rptr + rsize:
            return vaddr + (off - rptr)
    return None

def rva_to_off(rva):
    for _, vaddr, vsize, rptr, rsize in secs:
        if vaddr <= rva < vaddr + max(vsize, rsize):
            return rptr + (rva - vaddr)
    return None

p_off = rva_to_off(pdata_rva)
funcs = []
for o in range(p_off, p_off + pdata_sz, 12):
    b, e, _ = struct.unpack_from('<III', data, o)
    if b:
        funcs.append((b, e))
starts = [f[0] for f in funcs]

def find_func(rva):
    i = bisect.bisect_right(starts, rva) - 1
    if i >= 0 and funcs[i][0] <= rva < funcs[i][1]:
        return funcs[i]
    return None

_, tvaddr, _, trptr, trsize = [s for s in secs if s[0] == '.text'][0]
text = data[trptr:trptr + trsize]

def find_lea_xrefs(target_rva):
    res = []
    pos = 0
    while True:
        pos = text.find(b'\x8d', pos)
        if pos == -1:
            break
        if pos >= 1 and text[pos - 1] in (0x48, 0x4c) and pos + 6 <= len(text) and (text[pos + 1] & 0xc7) == 0x05:
            disp = struct.unpack_from('<i', text, pos + 2)[0]
            insn_rva = tvaddr + pos - 1
            if insn_rva + 7 + disp == target_rva:
                res.append(insn_rva)
        pos += 1
    return res

def find_all_vtable_slots(func_rva):
    ptr = struct.pack('<Q', img_base + func_rva)
    slots = []
    idx = 0
    while True:
        idx = data.find(ptr, idx)
        if idx == -1:
            break
        r = off_to_rva(idx)
        if r is not None:
            slots.append(r)
        idx += 8
    return slots

# 1) AMFRenderTargetSurfacePoolOwner:
#    OnSurfaceDataRelease references both AMFRenderTargetSurfaceHolder and
#    AMFRenderTargetSurfacePoolOwner and sits at slot 0 of the AMFSurfaceObserver
#    vtable (which has direct LEA xrefs from PoolOwner ctor and dtor).
pool_obs = pool_dtor = pool_after_free = pool_obs_off = pool_active_size_off = None
str_funcs = {}
for s in ('AMFRenderTargetSurfaceHolder', 'AMFRenderTargetSurfacePoolOwner'):
    idx = data.find(s.encode('utf-16le') + b'\x00\x00')
    if idx != -1:
        str_funcs[s] = {find_func(x) for x in find_lea_xrefs(off_to_rva(idx)) if find_func(x)}

if len(str_funcs) == 2:
    for fa, fb in sorted(str_funcs['AMFRenderTargetSurfaceHolder'] & str_funcs['AMFRenderTargetSurfacePoolOwner']):
        for vrva in find_all_vtable_slots(fa):
            vxrefs = find_lea_xrefs(vrva)
            vrefs = sorted({find_func(x) for x in vxrefs if find_func(x)})
            if not vrefs:
                continue
            pool_obs = fa
            # Extract observer subobject offset inside PoolOwner from:
            #   lea reg, [rip + vtbl_obs] ; mov [reg + disp8], reg
            for xrva in vxrefs:
                xoff = rva_to_off(xrva)
                win = data[xoff + 7:xoff + 24]
                for k in range(len(win) - 3):
                    # 48/49/4c/4d 89 modrm disp8 (mod=01 -> (modrm & 0xc0) == 0x40)
                    if win[k] in (0x48, 0x49, 0x4c, 0x4d) and win[k + 1] == 0x89 and (win[k + 2] & 0xc0) == 0x40:
                        d = win[k + 3]
                        if 0x08 <= d <= 0x40 and (d % 8) == 0:
                            pool_obs_off = d
                            break
                if pool_obs_off is not None:
                    break
            # Extract m_ActiveSurfaces._Mysize offset relative to observer from:
            #   dec qword ptr [r?? + disp8] (48/49 ff 48 disp8) inside OnSurfaceDataRelease
            obytes = data[rva_to_off(fa):rva_to_off(fb)]
            for k in range(len(obytes) - 4):
                if obytes[k] in (0x48, 0x49) and obytes[k + 1] == 0xff and (obytes[k + 2] & 0xf8) == 0x48:
                    d = obytes[k + 3]
                    if 0x10 <= d <= 0x70 and (d % 8) == 0:
                        if pool_obs_off is not None:
                            pool_active_size_off = pool_obs_off + d
                        break
            # Find destructor among vrefs: called by scalar deleting dtor
            # (test reg, 1 -> mov edx, size -> call operator delete).
            for va, vb in vrefs:
                p2 = 0
                while True:
                    p2 = text.find(b'\xe8', p2)
                    if p2 == -1:
                        break
                    if p2 + 5 <= len(text) and tvaddr + p2 + 5 + struct.unpack_from('<i', text, p2 + 1)[0] == va:
                        cf = find_func(tvaddr + p2)
                        if cf and (cf[1] - cf[0]) <= 0x80:
                            cbytes = data[rva_to_off(cf[0]):rva_to_off(cf[1])]
                            after_call = (tvaddr + p2 + 5) - cf[0]
                            tail = cbytes[after_call:]
                            # look for mov edx, imm32 (0x40..0x400) followed by call rel32
                            for m in range(len(tail) - 5):
                                if tail[m] == 0xba:
                                    sz = struct.unpack_from('<I', tail, m + 1)[0]
                                    if 0x40 <= sz <= 0x400:
                                        cpos = tail.find(b'\xe8', m + 5)
                                        if cpos != -1:
                                            pool_dtor = va
                                            pool_after_free = cf[0] + after_call + cpos + 5
                                            break
                            if pool_dtor is not None:
                                break
                    p2 += 1
                if pool_dtor is not None:
                    break
            break
        if pool_obs is not None:
            break

# 2) AMFVideoDecoderUVDImpl::OnSurfaceDataRelease:
#    References L"TextureArrayIndex", calls AMFCriticalSection::Lock(0xFFFFFFFF),
#    and sits at slot 0 of its AMFSurfaceObserver vtable.
dec_obs = dec_cs_ptr_off = None
needle = 'TextureArrayIndex'.encode('utf-16le') + b'\x00\x00'
idx = 0
fn_set = set()
while True:
    idx = data.find(needle, idx)
    if idx == -1:
        break
    for x in find_lea_xrefs(off_to_rva(idx)):
        fn = find_func(x)
        if fn:
            fn_set.add(fn)
    idx += 2

for fa, fb in sorted(fn_set):
    fbytes = data[rva_to_off(fa):rva_to_off(fb)]
    ipos = fbytes.find(b'\xba\xff\xff\xff\xff')
    if ipos == -1:
        continue
    for vrva in find_all_vtable_slots(fa):
        if find_lea_xrefs(vrva):
            for k in range(max(0, ipos - 48), ipos - 6):
                if fbytes[k] in (0x48, 0x49, 0x4c, 0x4d) and fbytes[k + 1] == 0x8d and (fbytes[k + 2] & 0xc0) == 0x80:
                    disp = struct.unpack_from('<i', fbytes, k + 3)[0]
                    if 0x40 <= disp <= 0x1000:
                        dec_obs = fa
                        dec_cs_ptr_off = disp + 8
                        break
            break
    if dec_obs is not None:
        break

def fmt(v):
    return hex(v) if v is not None else ''

print(f'RVA_POOL_OBS={fmt(pool_obs)}')
print(f'RVA_POOL_DTOR={fmt(pool_dtor)}')
print(f'RVA_POOL_AFTER_FREE={fmt(pool_after_free)}')
print(f'POOL_OBS_OFF={fmt(pool_obs_off)}')
print(f'POOL_ACTIVE_SIZE_OFF={fmt(pool_active_size_off)}')
print(f'RVA_DEC_OBS={fmt(dec_obs)}')
print(f'DEC_CS_PTR_OFF={fmt(dec_cs_ptr_off)}')
PYEOF
}

DRV_PATH=""
DRV_VER=""
if ! probe_amfrtdrv64; then
    echo "SKIP: amfrtdrv64.dll did not load (no AMD AMF runtime on this device?)"
    exit 77
fi

RVA_POOL_OBS=""
RVA_POOL_DTOR=""
RVA_POOL_AFTER_FREE=""
POOL_OBS_OFF=""
POOL_ACTIVE_SIZE_OFF=""
RVA_DEC_OBS=""
DEC_CS_PTR_OFF=""

eval "$(resolve_driver_rvas "$DRV_PATH" | tr -d '\r')"

pass=0; fail=0; skip=0

run_vpp_case() {
    if [ -z "$RVA_POOL_OBS" ] || [ -z "$RVA_POOL_DTOR" ] || [ -z "$RVA_POOL_AFTER_FREE" ] || \
       [ -z "$POOL_OBS_OFF" ] || [ -z "$POOL_ACTIVE_SIZE_OFF" ]; then
        echo "SKIP: vpp - could not resolve AMFRenderTargetSurfacePoolOwner RVAs in amfrtdrv64.dll (${DRV_VER:-unknown})"
        skip=$((skip + 1))
        return
    fi

    local log="$logdir/vpp.log"
    local cdb_cf="$logdir/vpp_cdb.txt"
    local on_load="$logdir/vpp_on_load.txt"
    local on_dtor="$logdir/vpp_on_dtor.txt"
    local on_obs="$logdir/vpp_on_obs.txt"
    local on_free="$logdir/vpp_on_free.txt"

    local log_win cdb_cf_win on_load_win on_dtor_win on_obs_win on_free_win
    log_win="$(to_win_path "$log")"
    cdb_cf_win="$(to_win_path "$cdb_cf")"
    on_load_win="$(to_win_path "$on_load")"
    on_dtor_win="$(to_win_path "$on_dtor")"
    on_obs_win="$(to_win_path "$on_obs")"
    on_free_win="$(to_win_path "$on_free")"

    cat >"$on_free" <<'EOF'
.echo === VPP_POOL_FREED ===
bc 3
~* u
g
EOF

    if [ "$TRIGGER_CRASH" = "1" ]; then
        cat >"$on_obs" <<'EOF'
.if (@rcx == @$t1) { .echo === VPP_ENC_IN_OBSERVER ===; ~.; bc 2; ~* u; ~. f }
g
EOF
        cat >"$on_dtor" <<EOF
.printf "=== VPP_DTOR PoolOwner=%p ActiveSurfaces=%I64u ===\n", @rcx, poi(@rcx+$POOL_ACTIVE_SIZE_OFF)
~.
.if (poi(@rcx+$POOL_ACTIVE_SIZE_OFF) > 0) { r @\$t1 = @rcx + $POOL_OBS_OFF; bc 1; ~. f; bp2 amfrtdrv64+$RVA_POOL_OBS "\$\$><$on_obs_win"; bp3 amfrtdrv64+$RVA_POOL_AFTER_FREE "\$\$><$on_free_win" }
g
EOF
    else
        cat >"$on_dtor" <<EOF
.printf "=== VPP_DTOR PoolOwner=%p ActiveSurfaces=%I64u ===\n", @rcx, poi(@rcx+$POOL_ACTIVE_SIZE_OFF)
~.
g
EOF
    fi

    cat >"$on_load" <<EOF
.echo === AMFRTDRV64_LOADED ===
r @\$t1 = 0
bp1 amfrtdrv64+$RVA_POOL_DTOR "\$\$><$on_dtor_win"
g
EOF

    cat >"$cdb_cf" <<EOF
sxe -c "\$\$><$on_load_win" ld:amfrtdrv64
sxe -c ".echo === VPP_ACCESS_VIOLATION ===; .exr -1; ~.; r; !ext.heap -p -a @rcx; k 20; q" av
g
EOF

    # shellcheck disable=SC2086
    run_cdb -G -logo "$log_win" -cf "$cdb_cf_win" \
        "$ffmpeg_win" -threads 1 -nostdin -hide_banner -loglevel error \
        $INIT_HW_DEVICE -filter_hw_device hw \
        -hwaccel amf -hwaccel_output_format amf -copy_output 1 \
        -i "$sample_win" \
        -filter_complex '[0:v:0]vpp_amf=w=1280:h=720,setsar=1[v]' \
        -map '[v]' -c:v h264_amf -b:v 5000k -t 1000ms -f null -
    local rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: vpp - cdb/ffmpeg timed out after ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if ! grep -qE '^=== AMFRTDRV64_LOADED ===' "$log"; then
        echo "SKIP: vpp - amfrtdrv64.dll did not load"
        skip=$((skip + 1))
        return
    fi

    local dtor_count max_active
    dtor_count="$(grep -cE '^=== VPP_DTOR PoolOwner=' "$log" || true)"
    if [ "$dtor_count" -eq 0 ]; then
        echo "SKIP: vpp - did not observe AMFRenderTargetSurfacePoolOwner teardown"
        skip=$((skip + 1))
        return
    fi

    max_active="$(sed -n 's/^=== VPP_DTOR PoolOwner=[^ ]* ActiveSurfaces=\([0-9]*\) ===$/\1/p' "$log" | tr -d '\r' | sort -nr | head -1)"

    if grep -qE '^=== VPP_ACCESS_VIOLATION ===' "$log"; then
        echo "FAIL: vpp - triggered 0xC0000005 UAF Access Violation (ActiveSurfaces=${max_active:-?} at PoolOwner dtor); 0045 is missing"
        fail=$((fail + 1))
        return
    fi

    if [ "${max_active:-0}" -gt 0 ]; then
        echo "FAIL: vpp - PoolOwner destroyed while ActiveSurfaces=$max_active were still held downstream; 0045 is missing"
        fail=$((fail + 1))
        return
    fi

    echo "PASS: vpp - all $dtor_count PoolOwner teardowns had ActiveSurfaces=0"
    pass=$((pass + 1))
}

run_amfdec_case() {
    if [ -z "$RVA_DEC_OBS" ] || [ -z "$DEC_CS_PTR_OFF" ]; then
        echo "SKIP: amfdec - could not resolve AMFVideoDecoderUVDImpl::OnSurfaceDataRelease in amfrtdrv64.dll (${DRV_VER:-unknown})"
        skip=$((skip + 1))
        return
    fi

    local log="$logdir/amfdec.log"
    local cdb_cf="$logdir/amfdec_cdb.txt"
    local on_load="$logdir/amfdec_on_load.txt"
    local on_obs="$logdir/amfdec_on_obs.txt"
    local on_del="$logdir/amfdec_on_del.txt"

    local log_win cdb_cf_win on_load_win on_obs_win on_del_win
    log_win="$(to_win_path "$log")"
    cdb_cf_win="$(to_win_path "$cdb_cf")"
    on_load_win="$(to_win_path "$on_load")"
    on_obs_win="$(to_win_path "$on_obs")"
    on_del_win="$(to_win_path "$on_del")"

    cat >"$on_del" <<'EOF'
.if (@rcx == @$t0) { .echo === AMFDEC_CS_DELETED ===; ~.; .echo === AMFDEC_THREADS_AT_DELETE ===; ~; bc 1 }
g
EOF

    cat >"$on_obs" <<EOF
r @\$t0 = poi(@rcx + $DEC_CS_PTR_OFF)
.printf "=== AMFDEC_OBS Observer=%p CS=%p ===\n", @rcx, @\$t0
bc 0
bp1 ntdll!RtlDeleteCriticalSection "\$\$><$on_del_win"
g
EOF

    cat >"$on_load" <<EOF
.echo === AMFRTDRV64_LOADED ===
r @\$t0 = 1
bp0 amfrtdrv64+$RVA_DEC_OBS "\$\$><$on_obs_win"
g
EOF

    cat >"$cdb_cf" <<EOF
sxe -c "\$\$><$on_load_win" ld:amfrtdrv64
sxe -c ".echo === AMFDEC_ACCESS_VIOLATION ===; .exr -1; ~.; k 20; q" av
g
EOF

    # shellcheck disable=SC2086
    run_cdb -G -logo "$log_win" -cf "$cdb_cf_win" \
        "$ffmpeg_win" -threads 1 -nostdin -hide_banner -loglevel error \
        $INIT_HW_DEVICE \
        -hwaccel amf -hwaccel_output_format amf -copy_output 0 \
        -i "$sample_win" \
        -map 0:v:0 -c:v h264_amf -b:v 5000k -t 1000ms -f null -
    local rc=$?

    if [ $rc -eq 124 ]; then
        echo "FAIL: amfdec - cdb/ffmpeg timed out after ${TIMEOUT}s"
        fail=$((fail + 1))
        return
    fi

    if ! grep -qE '^=== AMFRTDRV64_LOADED ===' "$log"; then
        echo "SKIP: amfdec - amfrtdrv64.dll did not load"
        skip=$((skip + 1))
        return
    fi

    if grep -qE '^=== AMFDEC_ACCESS_VIOLATION ===' "$log"; then
        echo "FAIL: amfdec - triggered 0xC0000005 Access Violation; 0045 is missing"
        fail=$((fail + 1))
        return
    fi

    if ! grep -qE '^=== AMFDEC_CS_DELETED ===' "$log"; then
        echo "SKIP: amfdec - did not observe amfdec observer CS deletion"
        skip=$((skip + 1))
        return
    fi

    local deleted_on_dec0=0 enc_still_alive=0
    if awk '/^=== AMFDEC_CS_DELETED ===/{f=1; next} f{print; exit}' "$log" | grep -q '"dec0:'; then
        deleted_on_dec0=1
    fi
    if awk '/^=== AMFDEC_THREADS_AT_DELETE ===/{f=1; next} f{print}' "$log" | grep -q '"enc0:'; then
        enc_still_alive=1
    fi

    if [ $deleted_on_dec0 -eq 1 ] && [ $enc_still_alive -eq 1 ]; then
        echo "FAIL: amfdec - dec0 destroyed decoder observer CS while enc0 was still alive/draining; 0045 is missing"
        fail=$((fail + 1))
        return
    fi

    echo "PASS: amfdec - decoder observer CS destroyed cleanly after downstream surfaces released"
    pass=$((pass + 1))
}

echo "ffmpeg:  $FFMPEG"
echo "version: $("$FFMPEG" -version 2>/dev/null | head -1)"
echo "device:  $INIT_HW_DEVICE"
echo "cdb:     $CDB_BIN"
echo "driver:  ${DRV_VER:-unknown} ($DRV_PATH)"
echo "rvas:    pool_obs=$RVA_POOL_OBS pool_dtor=$RVA_POOL_DTOR after_free=$RVA_POOL_AFTER_FREE obs_off=$POOL_OBS_OFF active_off=$POOL_ACTIVE_SIZE_OFF dec_obs=$RVA_DEC_OBS dec_cs_off=$DEC_CS_PTR_OFF"
echo

for case in $CASES; do
    case "$case" in
        vpp)    run_vpp_case ;;
        amfdec) run_amfdec_case ;;
        *) echo "unknown case: $case" >&2; exit 2 ;;
    esac
done

echo
echo "$pass passed, $fail failed, $skip skipped"

[ $fail -gt 0 ] && exit 1
[ $pass -eq 0 ] && exit 77
exit 0
