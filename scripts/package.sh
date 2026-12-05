#!/usr/bin/env bash
# Turns verified candidates into release assets. Each candidate's archive is
# the unmodified CEF --minimal binary distribution make_distrib.py produced
# (cef_binary_<CEF version>_<platform>_minimal.tar.gz); this checks its name,
# layout and library architecture and publishes the same tar, byte for byte,
# compressed with xz as cef-<upstream version>-<target>.tar.xz
# (make_distrib.py writes tar archives only with gzip or bzip2). The
# candidate's SPDX SBOM is finished by scripts/sbom.py and published beside it
# as cef-<upstream version>-<target>.spdx.json, naming the archive and its
# SHA-256, with the same content in CycloneDX as
# cef-<upstream version>-<target>.cdx.json. Each manifest-<target>.json names
# the published archive and its SHA-256 in "archive" and "sha256", CEF's
# archive in "distrib_archive" and "distrib_sha256", and the tar both contain
# in "tar_sha256", and gains both SBOMs and the status "verified"; SHA256SUMS
# lists every archive, SBOM and manifest.
#
# Usage: package.sh <verified> <targets json> <output>
#   verified: publish.ps1 output (candidate archives, manifest-<target>.json
#             and sbom-<target>.spdx.json)
set -euo pipefail
if [ $# -ne 3 ]; then
  echo "usage: $0 <verified> <targets json> <output>" >&2
  exit 2
fi
verified=$(cd "$1" && pwd)
targets=$2
output=$3
scripts=$(cd "$(dirname "$0")" && pwd)
version=$(jq -er .cef_version "$scripts/../pins.json")
upstream=${version%%+*}
if [ -e "$output" ]; then echo "Output already exists: $output" >&2; exit 1; fi
mkdir -p "$output"
output=$(cd "$output" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

for target in $(echo "$targets" | jq -r '.[]'); do
  framework='Release/Chromium Embedded Framework.framework'
  case "$target" in
    linux-x64) platform=linux64; library=Release/libcef.so; expected='ELF 64-bit.*x86-64' ;;
    linux-arm64) platform=linuxarm64; library=Release/libcef.so; expected='ELF 64-bit.*aarch64' ;;
    windows-x64) platform=windows64; library=Release/libcef.dll; expected='PE32\+.*x86-64' ;;
    windows-arm64) platform=windowsarm64; library=Release/libcef.dll; expected='PE32\+.*(aarch64|arm64)' ;;
    macos-x64) platform=macosx64; library="$framework/Chromium Embedded Framework"; expected='Mach-O 64-bit.*x86_64' ;;
    macos-arm64) platform=macosarm64; library="$framework/Chromium Embedded Framework"; expected='Mach-O 64-bit.*arm64' ;;
    *) echo "Unsupported target: $target" >&2; exit 1 ;;
  esac
  manifest="$verified/manifest-$target.json"
  distrib_name=$(jq -er .archive "$manifest")
  archive="$verified/$distrib_name"
  root="cef_binary_${version}_${platform}_minimal"
  if [ "$distrib_name" != "$root.tar.gz" ]; then
    echo "$target: expected $root.tar.gz, got $distrib_name" >&2
    exit 1
  fi
  archive_name="cef-$upstream-$target.tar.xz"

  # The distribution's essential files (regular files; the macOS framework can
  # reach them through its Versions symlinks), and a library built for the target.
  tar -tvzf "$archive" > "$work/list"
  regular() {  # regular() <path prefix> <path suffix>: the regular files between them
    awk -v prefix="$root/$1" -v suffix="$2" 'substr($0, 1, 1) == "-" {
      start = index($0, " " prefix); if (!start) next
      name = substr($0, start + 1)
      if (substr(name, length(name) - length(suffix) + 1) == suffix) print name }' "$work/list"
  }
  case "$target" in
    linux-*) essentials=(Release/chrome-sandbox Resources/icudtl.dat) ;;
    windows-*) essentials=(Release/bootstrap.exe Release/bootstrapc.exe Resources/icudtl.dat) ;;
    macos-*) essentials=("$framework/:/Resources/Info.plist" "$framework/:/Resources/icudtl.dat") ;;
  esac
  for entry in include/cef_app.h CMakeLists.txt "${essentials[@]}"; do
    case "$entry" in *:*) prefix=${entry%%:*} suffix=${entry#*:} ;; *) prefix=$entry suffix='' ;; esac
    if [ -z "$(regular "$prefix" "$suffix")" ]; then
      echo "$target: $distrib_name has no regular file $root/${entry/:/...}" >&2
      exit 1
    fi
  done
  mapfile -t binaries < <(regular "$(dirname "$library")/" "/$(basename "$library")")
  if [ "${#binaries[@]}" -ne 1 ]; then
    echo "$target: expected one $(basename "$library") in $distrib_name, found ${#binaries[@]}" >&2
    exit 1
  fi
  tar -xzf "$archive" -C "$work" "${binaries[0]}"
  file -b "$work/${binaries[0]}" | tee /dev/stderr | grep -iE "$expected" >/dev/null
  rm -rf -- "${work:?}/$root"

  distrib_sha256=$(sha256sum "$archive" | cut -d' ' -f1)
  if [ "$distrib_sha256" != "$(jq -er .sha256 "$manifest")" ]; then
    echo "$target: $distrib_name does not match its manifest" >&2
    exit 1
  fi
  # Recompress CEF's tar unchanged; xz's multithreaded mode splits the stream
  # into blocks of a size set by the preset, so the output does not depend on
  # the number of processors.
  gzip -dc -- "$archive" > "$work/cef.tar"
  tar_sha256=$(sha256sum "$work/cef.tar" | cut -d' ' -f1)
  xz -T0 -6 -c -- "$work/cef.tar" > "$output/$archive_name"
  rm -f -- "$work/cef.tar"
  if [ "$(xz -dc -- "$output/$archive_name" | sha256sum | cut -d' ' -f1)" != "$tar_sha256" ]; then
    echo "$target: $archive_name does not hold the tar of $distrib_name" >&2
    exit 1
  fi
  sha256=$(sha256sum "$output/$archive_name" | cut -d' ' -f1)
  # The SBOM describes the archive, so it records its file name and checksum.
  sbom="cef-$upstream-$target.spdx.json"
  python3 "$scripts/sbom.py" finish --input "$verified/sbom-$target.spdx.json" \
    --output "$output/$sbom" --package-file "$archive_name" --sha256 "$sha256"
  sbom_sha256=$(sha256sum "$output/$sbom" | cut -d' ' -f1)
  cyclonedx="cef-$upstream-$target.cdx.json"
  python3 "$scripts/sbom.py" cyclonedx --input "$output/$sbom" --output "$output/$cyclonedx"
  cyclonedx_sha256=$(sha256sum "$output/$cyclonedx" | cut -d' ' -f1)
  # The SBOM before finishing is not published, so it is kept only as a checksum.
  jq --arg archive "$archive_name" --arg sha256 "$sha256" --arg tar_sha256 "$tar_sha256" \
    --arg sbom "$sbom" --arg sbom_sha256 "$sbom_sha256" \
    --arg cyclonedx "$cyclonedx" --arg cyclonedx_sha256 "$cyclonedx_sha256" \
    '. + {status: "verified", archive: $archive, sha256: $sha256, distrib_archive: .archive,
      distrib_sha256: .sha256, tar_sha256: $tar_sha256,
      candidate_sbom_sha256: .sbom_sha256, sbom: $sbom, sbom_sha256: $sbom_sha256,
      sbom_cyclonedx: $cyclonedx, sbom_cyclonedx_sha256: $cyclonedx_sha256}' \
    "$manifest" > "$output/manifest-$target.json"
  echo "$sha256  $archive_name" >> "$output/SHA256SUMS"
  echo "$sbom_sha256  $sbom" >> "$output/SHA256SUMS"
  echo "$cyclonedx_sha256  $cyclonedx" >> "$output/SHA256SUMS"
  echo "$(sha256sum "$output/manifest-$target.json" | cut -d' ' -f1)  manifest-$target.json" >> "$output/SHA256SUMS"
  echo "$target: $archive_name from $distrib_name ($(du -h "$output/$archive_name" | cut -f1))"
done
