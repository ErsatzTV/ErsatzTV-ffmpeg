# Patches

The builds apply every `NNNN-*.patch` in this folder, in number order, with `git apply` on the FFmpeg tag in
[`release.json`](../release.json). Each patch must apply on top of all the patches with lower numbers.

Each patch has:

- A manifest in [`manifests/`](manifests): what the patch fixes, how it was verified, and when to remove it.
- A reproducer in [`tests/`](tests): a script that fails without the patch and passes with it.
- The samples that the reproducer needs, in [`samples/`](samples), if any.

## Patch files

- **Numbers.** A new patch gets the next number after the highest number that was ever used. Numbers of removed
  patches are not used again. `git log --diff-filter=D --name-only -- 'patches/*.patch'` lists them.
- **Name.** `NNNN-<area>-<what the patch does>.patch`, in lowercase, from the subject line. For example,
  `0042-avcodec-hevcdec-drop-captions-of-skipped-pictures.patch`.
- **Upstream backports.** Use `git format-patch` output from the upstream commit, without changes. Keep the
  `From`, `Date` and `Subject` headers.
- **Ports from other projects** (for example jellyfin-ffmpeg). The first lines name the source with a link and the
  commit or PR. Then give the original description.
- **Patches written here.** Start with a commit message in prose: what goes wrong, the mechanism, the error lines
  that a user sees, and why the fix has its shape. Then give the diff. Write it so that it can go upstream without
  changes: FFmpeg code style, the smallest diff that fixes the bug, and comments only for what the code cannot
  show.

## Manifests

`manifests/NNNN-<id>.yaml`. The manifest has the same number as its patch.

| Field | Contents |
|---|---|
| `id` | Short kebab-case name. Reproducers and other manifests use it. |
| `patch` | The patch file name. |
| `based_on` | The FFmpeg tag that the patch was made for, for example `n9.1`. |
| `author` | Only if someone outside this repo wrote the patch: name and source. |
| `status` | `local`: written here, not upstream yet. `carried`: from somewhere else, for example an upstream commit that is not in a release yet, a pending upstream PR or an out-of-tree project. |
| `upstream` | `issue`: link to the upstream ticket or PR, or `null`. `commits`: upstream commits that contain the fix, with a comment that tells where they are (for example "master 2026-12-05; not in release/9.1"). Optional: `source` and `tracks` for out-of-tree code. A comment can tell why nothing was reported yet. |
| `dependencies` | The `id`s of the patches that this patch needs, each with a comment that tells why. `[]` if it applies on plain FFmpeg. |
| `platforms` | Where the bug occurs: `all`, or values like `linux-vaapi`, `linux-qsv`, `windows-qsv`, `linux-amf`, `windows-amf`, `linux-vulkan`, `windows-vulkan`, `windows-d3d11va`, `windows-cuda`, `macos-videotoolbox`, `linux-arm64-rkmpp`. Add a comment for platforms that were not tested. |
| `reproducer` | `tests/<id>.sh`, or `null` with a comment that tells why there is no reproducer and what tests the patch instead. |
| `samples` | The sample paths. Use the `path` and `sha256` form when the comment must describe the sample or where it came from. |
| `failure_without_patch` | Exact output lines: the error that ffmpeg prints, and the reproducer's `FAIL:` lines. |
| `success_with_patch` | The reproducer's `PASS:` lines, and other output that shows the fix. |
| `notes` | Start with a `MECHANISM:` entry. Other entries: why the fix has its shape, scope (what the patch covers and what it does not), how it interacts with other patches. |
| `last_verified` | `version`, `date`, `builds.without_patch`, `builds.with_patch` and `how`. See below. |
| `remove_when` | The upstream change that makes the patch unnecessary. |

### Scope

A manifest describes only the bug that its patch fixes. A fact belongs in the manifest only if it explains the
mechanism, the shape of the fix, the samples or the verification of this patch. Do not include other bugs that you
found during the investigation, behavior that the patch does not change, or other failures of a test suite. Give
suite results as counts, for example "6025 tests, no new failures".

### `last_verified`

- `without_patch` is the newest build of `main` (a develop build, `n<version>-etv.dev.<sha>`), or stock FFmpeg.
  Do not use the last release. Releases are often older than `main`, and `main` can have patches that change the
  result.
- `with_patch` is that build plus this patch, for example `n9.1-etv.dev.6a42eb64 + 0045`.
- `how` names the reproducer and the hardware: GPU model (and PCI ID if it matters), OS and version, and driver or
  runtime versions. Tell which platforms and cases were not tested.
- For patches to software code (decoders, `fftools`, filters), also run [`scripts/fate-sweep.sh`](../scripts/fate-sweep.sh)
  and give the result.

## Reproducers

`tests/<id>.sh`, in bash. They run on Linux, macOS and Windows (Git Bash). Copy the structure of an existing
reproducer, for example [`tests/hevcdec-skipped-picture-captions.sh`](tests/hevcdec-skipped-picture-captions.sh):

- A header comment that names the patch file, describes the sample, lists the cases and the pass criteria, and
  shows the usage and the exit codes.
- The ffmpeg path comes from `$1` or `FFMPEG`, with `ffmpeg` as the default. Other settings come from environment
  variables with defaults: `CASES`, `TIMEOUT`, devices such as `VAAPI_DEVICE`.
- Samples come from `$here/../samples`. Temporary files go in `mktemp -d`, with a `trap` that removes them.
- Every ffmpeg run has a bounded output (`-t`, `-frames:v` or a finite input) and runs under `timeout`.
- Each case prints one line: `PASS: <case> - <what was checked>`, `SKIP: <case> - <why>` or
  `FAIL: <case> - <what went wrong>; NNNN is missing`.
- Exit codes: `0` all cases that could run passed, `1` a case failed, `77` no case could run (for example, no
  hardware).
- The reproducer must fail with the `without_patch` build and pass with the `with_patch` build. Run both before
  you record them in the manifest.

CI runs some reproducers on each build (see [`build.yml`](../.github/workflows/build.yml)). These reproducers need
no GPU.

## Samples

- Each new sample is synthetic: made with `lavfi` sources and FFmpeg's encoders, made by a script, or made from
  another sample in this folder. Do not commit parts of real recordings, broadcasts, discs or other media that you
  did not make.
- Each new sample has a generator, `samples/make-<sample name>.sh` (or `.py`). The header comment tells what the
  sample has and why. The script writes the sample next to itself.
- A sample is at most 512 KB. Use the smallest resolution and duration that show the bug: 320x240 and 1 to 2
  seconds is usually enough.
- Name: `<codec>-<width>x<height>-<what the sample is for>.<ext>`, for example `hevc-640x480-a53cc-midgop.ts`.
- Use an existing sample if it shows the bug. Several manifests share samples.
- If you must test with real media to find the bug, write the result in the manifest in general terms (for example
  "a 20 s re-encode of an ATSC broadcast recording"), and make a synthetic sample that shows the same bug for the
  reproducer.

## Removing a patch

When upstream FFmpeg has the fix in the version that the builds use:

1. Delete the patch and its manifest.
2. Keep the reproducer if CI runs it, or if it tests behavior that ErsatzTV needs. Change its header to "Reproducer
   for the dropped NNNN-….patch", and add the upstream commits and "kept as a regression test".
3. Delete the samples and generators that nothing else uses.
4. Add an entry to the release notes, for example "Includes upstream fixes for …".
