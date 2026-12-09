# AGENTS.md

This repo builds the FFmpeg that ErsatzTV uses: docker images and native builds with one patch set. Read
[`README.md`](README.md) for the release scheme, [`docs/building.md`](docs/building.md) for builds and
[`patches/README.md`](patches/README.md) for the format of patches, manifests, reproducers and samples. This file
adds the rules for agents.

Everything in this repo is public: patches, manifests, reproducers, samples, release notes, docs, commit messages
and PR descriptions.

## Privacy

Do not write these in any file, commit message or PR:

- Hostnames, IP addresses, machine names or nicknames, user names, serial numbers.
- Local paths: home folders (`/home/…`, `/Users/…`, `C:\Users\…`), media library mounts, download folders,
  temporary folders from logs.
- Private CI systems, dashboards or build machines, by name or URL. Name the public test suite instead, for
  example "next's qsv suite".
- Documents outside this repo that readers cannot open: private notes, plans, investigation write-ups, chat
  threads, local paths to any of these.
- Names of test clips, and details that identify where a clip came from (title, show, station, disc). Describe
  the clip by its properties: "a DVD MPEG-2 clip", "an ATSC broadcast recording with CEA-708 captions".

You can write these:

- Hardware and software versions: GPU model and PCI ID, CPU generation, OS and version, driver and runtime
  versions (for example iHD, Mesa, `amfrtdrv64.dll`), FFmpeg build IDs such as `n9.1-etv.dev.6a42eb64`.
- Links to public upstream projects: FFmpeg commits, tickets, PRs and mailing list posts, jellyfin-ffmpeg patches
  and PRs, vendor SDK docs, Mesa and kernel issues.
- Issues, PRs and test suites in public ErsatzTV repos (ErsatzTV, next) and Tunarr.

Before you hand back a change, remove paths and hostnames from the log lines that you copied, and search the diff:

```sh
git diff | grep -nE '/home/|/Users/|[A-Za-z]:\\Users|/media/|([0-9]{1,3}\.){3}[0-9]{1,3}'
```

Then read the added lines for machine names, clip names and references to private documents.

## Patches

- Each patch comes with a manifest and a reproducer (or `reproducer: null` with the reason). Add samples only if
  the reproducer needs them. One patch per PR, except when two patches only work together.
- Decide if the patch is a bug fix or a feature. ErsatzTV assumes that a release has all bug fixes. A feature (a
  new option, filter or behavior that ErsatzTV uses) needs a way for ErsatzTV to detect it, for example an option
  that `ffmpeg -h filter=<name>` shows. Tell this in the manifest notes.
- Write patches so that they can go upstream: FFmpeg code style, the smallest diff, few comments.
- A manifest describes only its own bug. Put other findings from the investigation in an issue or your own notes,
  not in the manifest. See [Scope](patches/README.md#scope).
- Write the exact error lines in `failure_without_patch`, with paths and hostnames removed.

## Verification

- The build without the patch is the newest develop build of `main`, not the last release. Record the builds in
  `last_verified`. See [`last_verified`](patches/README.md#last_verified).
- Run the reproducer with both builds. It must fail without the patch and pass with it. Do not record a result
  that you did not see.
- For patches to software code, run [`scripts/fate-sweep.sh`](scripts/fate-sweep.sh).
- Write in `last_verified.how` which platforms and cases were not tested.
- If a result looks flaky with a quick local build, compare with a CI build before you blame the patch or the
  test.
- Bound every ffmpeg test run: `-t`, `-frames:v` or a finite input, and `timeout`. Sources such as `lavfi`,
  `-stream_loop -1` and `apad` never end by themselves.

## Samples

Samples are synthetic, each has a generator script, and each is at most 512 KB. Do not commit parts of real media.
See [Samples](patches/README.md#samples).

## Release notes

`release-notes/<tag>.md` is for users. Name the symptom first, then add the error text that a user sees as a
sub-item ("This caused …"). Do not give patch numbers, mechanisms or test details; those go in the manifest. Copy
the style of the newest file in [`release-notes/`](release-notes).

## Commits and PRs

- Subject line: `fix:`, `feat:`, `build:`, `docs:` or `test:`, with an optional scope such as `fix(qsvdec):`,
  then a short lowercase summary, for example `fix: drop hevc captions of skipped pictures`.
- PRs are squash-merged. The PR description gets the same privacy check as the files.
