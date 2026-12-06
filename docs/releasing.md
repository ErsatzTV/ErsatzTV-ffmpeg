# Release ErsatzTV FFmpeg

These steps are for maintainers.

## Make a release

1. Increase `revision` in [`release.json`](../release.json). For a new FFmpeg version, also change the version, tag, commit and tarball checksum, and set `revision` to 1. Make sure that all patches apply to the new version. If the release adds or changes a patch, or changes the FFmpeg version, [run the FATE sweep](#run-the-fate-sweep).

   For a new FFmpeg version, also publish the upstream tarball as the `upstream-<version>` release. The Docker builds download it from there when ffmpeg.org fails, and CI fails while it is missing. Check the checksum before you upload it:

   ```sh
   v=9.1
   curl -LfO "https://ffmpeg.org/releases/ffmpeg-$v.tar.bz2"
   echo "$(jq -r .ffmpeg.tarball_sha256 release.json)  ffmpeg-$v.tar.bz2" | sha256sum -c -
   gh release create "upstream-$v" "ffmpeg-$v.tar.bz2" --target main --prerelease --latest=false \
     --title "FFmpeg $v source" --notes "Unmodified ffmpeg.org release tarball, used as a download fallback."
   ```

   A change to the nv-codec-headers version changes the minimum NVIDIA driver. Update the expected driver in [`verify-ffmpeg.sh`](../scripts/verify-ffmpeg.sh), `NVENCAPI_MIN_DRIVER` in ErsatzTV Next and the README together. Otherwise CI fails.

2. Add `release-notes/<tag>.md`. Write the changes that users can see.
3. Merge to `main`. Make sure that CI passes. CI checks that `release-notes/<tag>.md` exists. A change to only the revision, the release notes or the docs does not build anything, because it does not change the builds. Then the builds of the previous `main` commit must have passed.
4. Tag the `native/FFmpeg-Builds` submodule commit in the fork as `etv/<tag>`. The release workflow stops if this tag is missing or points to a different commit. A ruleset prevents changes to `etv/*` tags, so do this step immediately before the next step.

   ```sh
   git -C native/FFmpeg-Builds tag -a etv/9.1-N -m "Submodule pin of ErsatzTV-ffmpeg 9.1-N"
   git -C native/FFmpeg-Builds push origin etv/9.1-N
   ```

5. Push the tag. The tag must agree with `release.json`. Do not tag a commit that has `[no ci]` in its message.

   ```sh
   git tag 9.1-N
   git push origin 9.1-N
   ```

The [release workflow](../.github/workflows/release.yml) builds and tests all targets. Then it publishes a prerelease. The prerelease is not `latest`.

If the workflow fails, look at the publish job:

- If the publish job did not start, you can move the tag. Disable the "release tags" ruleset, move the tag, then enable the ruleset again. If the fix changes the `native/FFmpeg-Builds` submodule, use the next revision, because the fork's `etv/<tag>` tag cannot move.
- If the publish job started, do not move the tag. Use the next revision.

## Before the first release with a new signing setup

The release workflow signs and notarizes the macOS builds with the Apple organization secrets. Before you tag a release after a change to these secrets, to the certificate, or to [`sign.sh`](../native/macos/sign.sh) or the entitlements in [`native/macos/`](../native/macos), do a dry run on `main`:

```sh
gh workflow run ci.yml --ref main -f sign=true
```

The dry run signs and notarizes the macOS builds and checks the signatures. It does not publish anything.

## Make a develop build

A develop build lets you test a commit in ErsatzTV and ErsatzTV Next before you spend a revision on it. Run the [develop workflow](../.github/workflows/develop.yml) on any branch:

```sh
gh workflow run develop.yml --ref <branch>
```

The workflow builds, tests, signs and notarizes the head commit like a release. Then it publishes:

- A release `<ffmpeg version>-<short commit>-develop`, for example `9.1-0916c581-develop`, in [ErsatzTV/ffmpeg-develop-builds](https://github.com/ErsatzTV/ffmpeg-develop-builds), with the same assets as a release.
- A docker image `ghcr.io/ersatztv/ersatztv-ffmpeg-develop:<tag>`.

`ffmpeg -version` shows `etv.dev.<short commit>`. A commit is built once; the workflow stops if its develop build already exists. Only the newest 100 develop builds are kept.

If the branch changes the `native/FFmpeg-Builds` submodule, push that commit to the fork first.

A develop build is not evidence for a release. Do the hardware tests again on the release files.

## Run the FATE sweep

[FATE](https://ffmpeg.org/fate.html) is the FFmpeg test suite. The sweep runs it with and without the patch set, and shows the tests that fail only with the patches. Run it on a Linux computer with a C compiler, `nasm`, `make`, `rsync`, `curl` and `jq`:

```sh
sh scripts/fate-sweep.sh <new empty directory outside the repo>
```

The script keeps the FATE samples (approximately 1.4 GB) in `~/.cache/ersatztv-ffmpeg/fate-suite`. The first run downloads them. A run takes approximately 10 minutes on a 12-thread computer, most of it for the two builds.

The script exits with 0 if no test fails only with the patches. If a test fails only with the patches, the script lists it and exits with 1. The test output is in `<directory>/patched/tests/data/fate/<test>.err` and `.diff`.

FATE uses a plain configure without hardware libraries, so it does not test the hardware patches. Use the reproducers in [`patches/tests/`](../patches/tests) and the ErsatzTV Next integration tests for those.

## Test the macOS builds on hardware

The GitHub macOS runners cannot use VideoToolbox. Before you promote a release that changes the macOS builds, do these tests on at least one Apple silicon Mac and one Intel Mac. Use macOS 15, the oldest supported version, on at least one of them. A release changes the macOS builds if it changes a patch that applies to macOS, `native/macos/`, the configure flags, or the Xcode version.

Use the files from the published prerelease, not CI artifacts. Do these steps on each Mac:

1. Download the archive for the Mac and `SHA256SUMS` with `gh release download 9.1-N`. Make sure that the checksum is correct.
2. Check the archive, its signature and its notarization:

   ```sh
   sh scripts/check-native-package.sh <archive> <macos64|macosarm64> 9.1 etv.N pkg signed
   ```

3. Run the software and VideoToolbox integration tests of ErsatzTV Next with the extracted programs:

   ```sh
   export ETV_TEST_FFMPEG=$PWD/pkg/<archive name>/bin/ffmpeg
   export ETV_TEST_FFPROBE=$PWD/pkg/<archive name>/bin/ffprobe
   cargo test -p ffpipeline --test software -- --ignored --test-threads 1
   cargo test -p ffpipeline --test videotoolbox -- --ignored --test-threads 1
   ```

   The software tests must all pass. The VideoToolbox tests must pass, except for two known VideoToolbox limits that other FFmpeg builds also have: the interlaced H.264 tests on Apple silicon, and `copy_still_image` on Intel.

4. Run the readrate test with the macOS bash, and the VideoToolbox high reference count test:

   ```sh
   /bin/bash patches/tests/readrate-sparse-stream-stall.sh "$ETV_TEST_FFMPEG"
   sh patches/tests/videotoolbox-h264-high-refs.sh "$ETV_TEST_FFMPEG" "$(mktemp -d)/out"
   ```

5. Make sure that an `https` input works with certificate verification:

   ```sh
   "$ETV_TEST_FFMPEG" -tls_verify 1 -i https://<a valid https media URL> -t 1 -f null -
   "$ETV_TEST_FFMPEG" -tls_verify 1 -i https://self-signed.badssl.com/ -f null -
   ```

   The first command must work. The second command must fail with "certificate verify failed".

6. Make sure that a subtitle burn-in with `fontsdir` draws text, also when the font is not in `fontsdir`.

Keep a record of the results: the Mac, its macOS version, the archive checksum, the ErsatzTV Next commit, and the test counts.

After a change to the signing setup, also do this test on one Mac: download the archive with Safari, open it with Archive Utility, and run `bin/ffmpeg -version`. macOS must not show a Gatekeeper warning.

## Promote a release

If the release changes the macOS builds, do the [hardware tests](#test-the-macos-builds-on-hardware) first. Do not promote the release if a test fails.

The first promotion of a new FFmpeg series moves `latest` to the new series, and the Proxmox install scripts follow GitHub's latest release. Promote it only after an ErsatzTV release that runs on the new series.

Get the index digest from the Build section of the release notes. The release workflow writes this section. Then do these steps:

1. Make sure that the digest agrees with the fixed tag:

   ```sh
   docker buildx imagetools inspect ghcr.io/ersatztv/ersatztv-ffmpeg:9.1-N
   ```

2. Make sure that the release workflow built the image:

   ```sh
   gh attestation verify oci://ghcr.io/ersatztv/ersatztv-ffmpeg@sha256:<index digest> --repo ErsatzTV/ErsatzTV-ffmpeg
   ```

3. Log in to `ghcr.io` with a token that has `write:packages`.
4. Move the floating tags:

   ```sh
   docker buildx imagetools create \
     -t ghcr.io/ersatztv/ersatztv-ffmpeg:9.1 \
     -t ghcr.io/ersatztv/ersatztv-ffmpeg:latest \
     ghcr.io/ersatztv/ersatztv-ffmpeg@sha256:<index digest>
   ```

5. Make sure that both tags have the index digest:

   ```sh
   docker buildx imagetools inspect ghcr.io/ersatztv/ersatztv-ffmpeg:9.1
   docker buildx imagetools inspect ghcr.io/ersatztv/ersatztv-ffmpeg:latest
   ```

6. Make the release the latest release:

   ```sh
   gh release edit 9.1-N --prerelease=false --latest
   ```

7. Make sure that GitHub shows the new release as latest:

   ```sh
   gh api repos/ErsatzTV/ErsatzTV-ffmpeg/releases/latest --jq .tag_name
   ```

Do not promote an older revision after a newer one.
