# Patched CEF for IronRDP

This repository holds ordered patches and build automation, not a CEF fork.
GitHub Actions builds pinned upstream CEF/Chromium with the IronRDP patches on
GitHub-hosted or WarpBuild runners and publishes the unmodified CEF
`--minimal` binary distributions as GitHub releases. Releases are standard CEF
distributions; nothing here depends on a particular consumer.

CI verifies patch identity, pinned checkouts and the patched `libcef` exports.
Before publishing, it also loads each library on a native runner and checks
the disabled-clipboard getters without initializing CEF. **It does not run
IronRDP's tests.** IronRDP runs its browser suites against a release in its
own CI (Windows x64); other platforms are not validated at runtime.

## Pins and provenance

`pins.json` records the immutable CEF, Chromium and depot_tools revisions, plus
the Git blob of CEF's `automate-git.py`. It is the source of truth, and the
update workflow advances it along the CEF branch:

- `cef_branch`, `cef_commit` and `cef_version`: the CEF release branch (`8078`,
  the 156 milestone) and the release on it.
- `chromium_tag` and `chromium_commit`, checked against CEF's
  `CHROMIUM_BUILD_COMPATIBILITY.txt`, and `depot_tools_commit` from the same file.

The patches add what IronRDP's browser needs; they were taken from IronRDP's
`server/cef/patches` and are maintained here. IronRDP is licensed under MIT or
Apache-2.0; both license texts are included. `scripts/candidate.ps1` verifies
their Git blob identities; update those deliberately when changing patches.

| Order | Tree | Patch |
| --- | --- | --- |
| 1 | CEF | `isolated-clipboard.patch` |
| 2 | CEF | `remote-devices-cef.patch` |
| 3 | Chromium | `remote-devices-chromium.patch` |
| 4 | Chromium | `in-process-audio-shutdown.patch` |
| 5 | Chromium | `missing-build-deps.patch` |
| 6 | Chromium, POSIX only | `disable-chromium-shutdown-signals.patch` |

`pwsh scripts/check-patches.ps1` (run by the `Check` workflow) fetches
only the touched pinned upstream files and applies all patches in order.

## Building in GitHub Actions

Dispatch **Build patched CEF** (`build.yml`) on `master`. To try patches
before they land, dispatch it on another branch with `publish` unticked and
only the targets you need, for example
`gh workflow run build.yml --ref my-branch -f linux=false -f macos=false -f arm64=false -f publish=false`;
each target's candidate is kept as a run artifact for 14 days. Such a build
starts from master's seeds and Siso caches but replaces neither. Inputs:

- `linux`, `windows`, `macos` and `x64`, `arm64`: the platforms and
  architectures to build, all ticked by default; every ticked platform builds
  for every ticked architecture (untick `macos` to build Linux and Windows
  only, or `x64` to build arm64 only). From the command line, pass for example
  `-f macos=false`.
- `publish`: create one release when every requested target succeeds; only
  `master` and `auto/cef-*` branches publish.
- `runners`: where to build (`scripts/runners.ps1`).
  - `warpbuild` (default): the Devolutions `warpbuild` runner group. Linux
    builds on `warp-ubuntu-latest-x64-<n>x` (Ubuntu 24.04) as RDM uses, and
    Windows on `warp-windows-2025-vs2026-x64-<n>x` (Windows Server 2025 with
    Visual Studio 2026); the arm64 targets cross-compile there. Cross-compiling arm64
    also builds an x64 copy of much of Chromium for the build's own tools, so
    the arm64 targets run on the 32 vCPU runners and the x64 ones on the 16
    vCPU runners, which finishes them all about when macOS does. Both macOS
    targets build on WarpBuild's Apple Silicon `warp-macos-26-arm64-12x` (12
    vCPU, 28 GB); the 6x has too little disk for a CEF tree. For CEF 156.0.31 a
    clean six-target build on 16 vCPUs took 3 h 29 min and $73; this layout
    should take about 2 h 36 min (macos-x64's time) for about $77.
  - `github`: the Devolutions org's larger GitHub-hosted runners that RDM uses
    (`ubuntu-latest-16-cores`, `windows-latest-16-cores`, `macos-26-xlarge`),
    billed per minute.
- `incremental`: reuse earlier work (default on; see below). Builds on
  `warpbuild` restore the Siso cache; off starts them from an empty
  cache, which the build then fills and saves. Other builds update the newest seed in
  place instead of syncing from scratch, and every finished build saves its
  tree as the next seed either way.

Each target builds in one job, which times out after six hours, the most a
GitHub-hosted job can run; on either set of runners a target finishes well
within that. A build that fails starts over in a new run (from the seed, when
incremental). The release runs only when every target succeeds.

1. **Sync**: the job clones depot_tools at its pin and bootstraps it, runs the
   pinned `automate-git.py --no-build --no-distrib` (verified by blob hash)
   without Chromium history, verifies all three checkouts, applies the
   patches, then runs CEF's `gclient_hook.py` so CEF's own patches and
   `gn gen` follow ours.
2. **Build**: ninja builds `cefclient` on macOS, `cefclient`, `bootstrap` and
   `bootstrapc` on Windows, and `cefsimple` and `chrome_sandbox` on Linux,
   where the sysroot build has no GTK for `cefclient`. It runs CPUs + 2 jobs,
   but at most one per 2 GiB of memory (set `CEF_NINJA_JOBS` to override), and
   logs memory and disk use every 10 minutes.
3. **Candidate**: `make_distrib.py --minimal` makes the distribution, the
   build's SBOM is written (see [SBOM](#sbom)), then `scripts/release.ps1`
   checks the standard archive name and top-level directory, and verifies the
   14 patched exports in `libcef`. The candidate archive, `SHA256SUMS`,
   `manifest.json` and `sbom.spdx.json` are uploaded as `candidate-<target>`
   (kept 14 days).
4. **Seed**: except on `warpbuild`, which uses the Siso cache instead, the job then saves the finished tree as a `seed-<target>`
   artifact (kept 30 days) for the next build, incremental or not, unless less than an
   hour of job time is left. Trees are saved as split tar+zstd parts that preserve nanosecond
   mtimes (`scripts/tree.ps1`; on Windows it streams with .NET
   `TarWriter`/`TarReader` because the system bsdtar crashes on Chromium
   trees), with each part's SHA-256 in `tree.sha256`; saving decodes the
   stored parts and packs again if they are corrupt, and restoring checks the
   hashes before extracting anything. Once the new seed is uploaded,
   `scripts/prune-seeds.ps1` deletes that target's older seeds (about 13 GB
   each), since only the newest is ever updated; a seed newer than the one just
   uploaded is left alone.
5. **Incremental builds**: when a seed exists, the job restores the newest one
   instead of syncing, at the same absolute path, and moves it to the pins in
   place with `scripts/update.ps1`, following the same steps as a fresh sync.
   `scripts/checkouts.py` first records and reverts every patched or added
   file, then gives each one whose content comes out unchanged after
   re-patching its old mtime back, so ninja rebuilds only what the update
   changed. Every pinned revision is fetched alone at depth 1 before
   `gclient sync`, because gclient would otherwise fetch whole histories into
   the shallow checkouts. For 156.0.26 to 156.0.31 this rebuilt about a fifth
   of the Linux build and about a third of the macOS x64 build (measured with
   the **Probe incremental update** workflow, which runs the same update on a
   saved seed and counts what ninja would rebuild). A seed saved on another
   host architecture or tree path, or one that fails to download, restore or
   update, falls back to a fresh sync.

   **Siso cache** (on `warpbuild`, instead of seeds): a fresh
   sync builds with Siso, Chromium's build tool, against a cache-only REAPI
   backend: bazel-remote (`scripts/siso-cache.sh`; on Windows, where it has no
   build, Buildbarn bb-storage with `scripts/siso-cache.ps1`), run inside the job and
   bound to localhost, whose storage is restored from and saved to the
   WarpBuild cache, scoped to the branch (a branch also reads master's, but
   cannot replace it). Setting `CEF_SISO_REAPI_ADDRESS` adds `use_siso=true
   use_remoteexec=true` to the GN args, installs `siso/backend.star` (and on
   macOS and Windows `siso/rewrapper_<os>.cfg`, which stands in for the
   rewrapper config Google only ships to its own builders and which Chromium's
   Siso config requires there), and runs Siso with remote execution off and local results uploaded
   (`-re_exec_enable=false -re_cache_enable_write`). Each step Chromium's Siso
   config marks remote is keyed by its full action digest, the command line
   plus the digest of every input, so a hit gives the same output a clean
   build would; Clang modules stay on. On a 16 vCPU runner, linux-x64 built in
   1 h 47 min from an empty cache and in 7 min from a full one (48,181 of
   48,184 cacheable steps hit), with a byte-identical `libcef.so`; two
   independent builds from empty caches also produced identical caches. The
   steps Chromium never caches (mojom generators, lint, Rust rlibs, nasm) take
   about 2 CPU hours. The cache holds up to 30 GB, least recently used
   entries evicted first, and saves as about 1.7 GB per CEF version; once
   a build saves its own, it deletes the newest one it found when it
   started, even if it could not download it. **Delete WarpBuild caches**
   (`delete-cache.yml`) deletes cache entries by key, from a runner like the
   one that saved them. The job summary counts cache hits
   (`scripts/siso-metrics.py`) and gives the SHA-256 of the built CEF library,
   which a warm build should reproduce. On macOS, links always run locally
   (Chromium does not support remote links there), as `libcef` does on Linux.
   On Windows, Chromium only caches compiles with a packaged hermetic Visual
   Studio toolchain, whose headers and libraries sit inside the checkout and
   become inputs of each step. `scripts/windows-toolchain.ps1` packages the
   runner's Visual Studio 2026 with depot_tools' `package_from_installed.py`,
   as Chromium's own toolchain packages are made (setting aside the image's
   older MSVC toolsets, since the packager takes exactly one; about 20 minutes
   and 3.3 GB), and caches the package per image version. With `CEF_WIN_TOOLCHAIN`
   set to its hash, `build/vs_toolchain.py` installs and builds with it in
   place of the toolchain Chromium pins (`GYP_MSVS_HASH_<hash>`,
   `DEPOT_TOOLS_WIN_TOOLCHAIN_BASE_URL`). WarpBuild's restore sometimes
   stalls on an archive's last parts and gives up after about 3 minutes, so
   the job tries up to four times (twice for the toolchain package) before
   building from an empty cache (or packaging the toolchain again).
6. The **release** workflow (`release.yml`) first checks that each patched
   library loads on a native runner. It checks every candidate's checksum and
   that its manifest carries this checkout's pins and patch blobs and matches
   the archive actually smoke-tested. `scripts/package.sh` checks each
   archive's name, essential files and library architecture and publishes
   its tar unchanged, compressed with xz, as
   `cef-<upstream version>-<target>.tar.xz`. It then publishes a release tagged `v<upstream version>`, such
   as `v156.0.31`; a later release of the same upstream version, after a patch
   change, is tagged `v156.0.31-2`, `-3` and so on. `v156.0.31` carries
   packages exported for cef-rs (`cef-<version>-<target>.tar.gz`, with a
   `package` entry in their manifests); later releases carry the CEF
   distributions themselves, as did the older `cef-<version>-patched.<n>`
   releases, under CEF's name as `.tar.bz2` up to `v156.0.32`, as
   `cef-<upstream version>-<target>.tar.gz` in `v156.0.33` and `v158.0.6`, and
   as `cef-<upstream version>-<target>.tar.xz` since. A release missing any of the six
   targets is marked as a prerelease.
   Dispatch **Publish release** directly
   with a JSON list of run IDs to assemble targets built by different runs
   (earlier runs win). Set `dry-run` to verify without publishing, and untick
   platforms or architectures to release fewer targets (as a prerelease).

Linux arm64 is cross-compiled with CEF's sysroot, Windows installs Windows SDK
10.0.28000 (required by Chromium 158) and macOS builds both architectures on
Apple Silicon with Xcode 26. The build is an official configuration without
ThinLTO, PGO, CFI or symbols (`scripts/build-env.ps1`), with the proprietary
codecs (H.264, AAC, HEVC) that CEF's official builds leave out
(`proprietary_codecs=true ffmpeg_branding=Chrome`). Before it compiles,
`scripts/build.ps1` checks that `args.gn` sets both and that FFmpeg's build
files compile its H.264 and AAC decoders. These codecs are covered by patents
in many countries: whoever distributes the binaries is responsible for the
licenses that apply to them.

Locally, on a native trusted machine with at least 16 GiB RAM and 200 GiB free
disk (see CEF's
[automated build setup](https://github.com/chromiumembedded/cef/blob/8ea0c73b5dbed1389c8dafb911a98c41246bb8cb/docs/automated_build_setup.md)):

```sh
pwsh scripts/sync.ps1 -Directory /new/owned/dir -Target linux-x64
pwsh scripts/build.ps1 -Directory /new/owned/dir -Target linux-x64
pwsh scripts/distrib.ps1 -Directory /new/owned/dir -Target linux-x64
```

The directory must not already exist; it is never cleaned or reused.

## Consuming a release

Each release contains, per target:

- `cef-<upstream version>-<target>.tar.xz`: CEF's standard minimal binary
  distribution, the tar CEF's `make_distrib.py` produced from the patched
  sources as `cef_binary_<cef version>_<platform>_minimal.tar.gz`, byte for
  byte, compressed with xz instead of gzip (`make_distrib.py` itself writes
  only gzip or bzip2 tars, and xz is about 30% smaller); its top-level
  directory keeps CEF's name, as does a stock CEF distribution, so
  identify a patched one by its release and checksum, never by that name,
  CEF's API hash or its version. cef-rs's `export-cef-dir` reads only a
  `.tar.bz2` under CEF's name, so recompress the archive under that name first.
- `manifest-<target>.json`: the upstream pins, repository commit, patch
  identities, the archive's SHA-256 and its SBOMs, with the status `verified`.
  `archive` and `sha256` are the published file, `distrib_archive` and
  `distrib_sha256` the archive CEF produced, and `tar_sha256` the tar both
  hold.
- `cef-<upstream version>-<target>.spdx.json`: the archive's SBOM in SPDX 2.3.
- `cef-<upstream version>-<target>.cdx.json`: the same SBOM in CycloneDX 1.6.

`SHA256SUMS` lists every archive, SBOM and manifest, and every released file has
a GitHub build provenance attestation:

```sh
gh attestation verify cef-158.0.6-linux-x64.tar.xz -R Devolutions/cef-distro
```

Use the archive as any CEF binary distribution. CI checks the packaging with
synthetic archives on every push and the release archives on every release.

## SBOM

Every build writes an [SPDX 2.3](https://spdx.github.io/spdx-spec/v2.3/) SBOM
with `scripts/sbom.ps1`. It uses Chromium's own `tools/licenses/licenses.py`,
the tool behind `about:credits` and Chromium's SPDX license files, to find the
third-party directories the shipped GN target depends on (`//cef:libcef`, or
`//cef:cef_framework` on macOS) and to read their `README.chromium` metadata.
`scripts/sbom.py` then writes one package per dependency with:

- its version, or its revision. A `DEPS` placeholder is resolved to the
  revision gclient checked out, and the checkout's repository (Chromium's fork
  for ffmpeg) replaces the README's URL; other placeholders are left out.
- its declared license. Comma-separated licenses in `README.chromium` all
  apply, so they are joined with `AND`; deprecated SPDX identifiers become
  their current expressions (`GPL-2.0-with-autoconf-exception` is
  `GPL-2.0-only WITH Autoconf-exception-2.0`), and names outside the SPDX list
  become a `LicenseRef` carrying the license file text.
- its CPE 2.3, from the README's `CPEPrefix` (CPE 2.2 prefixes are converted),
  only with a version: a CPE without one would match every vulnerability of
  the product.
- a package URL: `pkg:cargo` for Rust crates, `pkg:github` for GitHub
  repositories, and `pkg:generic` with the repository as `vcs_url` for other
  git repositories at a known revision.

The document describes the release archive, which contains CEF, Chromium (with
the `cpe:2.3:a:google:chrome` CPE that Chromium advisories use) and the
third-party packages; this repository's patches are recorded as applied to CEF
and Chromium. The repository's owner is the document's creator organization
and the supplier of the archive and the patches; the CEF and Chromium authors
supply theirs. The scan follows build-time dependencies too, so it lists some
tools that are only used to build the library.

When a release is prepared, `sbom.py finish` applies the same rules to each
candidate's SBOM, so candidates built before a rule changed get it, and
records the archive's file name and SHA-256. Identifiers on the SPDX license
list are written in its case (some `README.chromium` files write `mit`), from
`scripts/spdx-ids.txt`, the list as the CycloneDX schema has it.

`sbom.py cyclonedx` then writes the finished document as a
[CycloneDX 1.6](https://cyclonedx.org/docs/1.6/json/) SBOM with the same
content: the archive (with its SHA-256 and file name) is the BOM's component,
CEF, Chromium and the third-party packages are its components with their
versions, CPEs and package URLs, and this repository's patches are the
`pedigree` of CEF and Chromium. A declared license stays one SPDX expression,
except one with a `LicenseRef`, whose text an expression cannot carry: its
licenses are then listed separately, the `LicenseRef` by its name and license
text. The release validates every SPDX SBOM with the SPDX project's
[spdx-tools](https://github.com/spdx/tools-python) and every CycloneDX SBOM
against its schema with
[cyclonedx-python-lib](https://github.com/CycloneDX/cyclonedx-python-lib), and
does not publish an invalid one. **Probe SBOM** (`probe-sbom.yml`) writes
the SBOM of a saved tree without building. **Add CycloneDX SBOMs to a
release** (`add-cyclonedx.yml`) gives a release published before CycloneDX
SBOMs were made its CycloneDX SBOMs, converted from its own SPDX SBOMs,
validated, attested and added to its `SHA256SUMS` and release notes.

## Updates

Every six hours, **Follow upstream CEF** (`watch.yml`) reads CEF's builds index
(`cef-builds.spotifycdn.com/index.json`) for the newest release that is stable
for all six targets on the pinned branch. `scripts/upstream.ps1` resolves its
pins from upstream: the CEF commit (which must be on the pinned branch), the
Chromium tag and depot_tools commit from that commit's
`CHROMIUM_BUILD_COMPATIBILITY.txt`, the Chromium commit for the tag, and the
`automate-git.py` blob.

If the patches apply unchanged (`scripts/check-patches.ps1`), the workflow
commits the new pins to `master` and dispatches a published build, so a clean
upstream release turns into a release here without intervention. Scheduled runs
only do this when the repository variable `CEF_AUTO_UPDATE` is `true`;
otherwise, and when dispatched without `apply`, they only report. When the
patches no longer apply, it starts **Fix patches** for that release (below),
once per release. When a newer milestone is stable for every target, it keeps
one open issue for that decision; moving to a milestone changes the branch
and depot_tools and needs the patches carried onto the new milestone.

To pin a specific release on the branch by hand, run
`./scripts/upstream.ps1 -Version <cef version> -Write`.

### Rebasing patches without a person

**Fix patches** (`fix-patches.yml`) carries the patches onto a release they no
longer apply to, and publishes it only after automated checks and an automated
review:

1. It claims the release by pushing `auto/cef-<version>`; a branch that already
   exists means the release was attempted, so delete it to try again.
2. `scripts/rebase-patches.ps1` applies each patch in order to the new upstream
   files, and three-way merges it (`git merge-file`, with the old upstream file
   as base) when it no longer applies as is. Most upstream drift merges here.
3. Only when a merge conflicts, it pushes `auto/cef-<version>-request` with the
   new pins and a `rebase-request.json`, and starts a task for **GitHub
   Copilot's cloud agent** on it. Copilot's setup steps
   (`copilot-setup-steps.yml`) download the upstream files and merge up to the
   first conflict; the agent resolves conflicts as `AGENTS.md` describes and
   commits the rewritten patches. The workflow takes **only `patches/*.patch`**
   from Copilot's branch; nothing else from it is used or run.
4. It recomputes the patch blob identities, checks that the patches apply to
   the new upstream files (`check-patches.ps1`) and that every patch still
   touches exactly the files it touched before (`compare-patches.ps1`).
5. It opens a pull request and requests a **Copilot code review**, following
   `.github/copilot-instructions.md`. Only an approving review continues.
6. It builds `auto/cef-<version>` with publishing on. The release checks run as
   for any release, and publishing fast-forwards `master` to the branch, which
   also completes the pull request.

Any failure publishes nothing and keeps one open issue for that release.

One-time setup:

- Secret `COPILOT_AGENT_TOKEN`: a fine-grained personal access token of a user
  with Copilot, for this repository, with read and write access to **Agent
  tasks**, **Contents**, **Pull requests** and **Issues**. Agent tasks and
  Copilot reviews only accept user tokens, and they consume that user's
  Copilot premium requests.
- Copilot cloud agent enabled for this repository.
- Copilot code review **approvals** enabled for this repository (they are off
  by default); without them the review can only comment, and nothing is
  published.
- Optional variable `COPILOT_AGENT_MODEL` to choose the agent's model.
