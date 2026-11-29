#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
build_directory="$(dirname "$project")/build"
bundle="${ASSETCRATE_APP:-$build_directory/AssetCrate.app}"
dpr="${1:-1}"
settle="${ASSETCRATE_BENCH_SETTLE_SECONDS:-30}"

if [[ ! -x "$bundle/Contents/MacOS/AssetCrate" ]]; then
    printf 'Build AssetCrate.app first with macos/build-app.sh.\n' >&2
    exit 1
fi
runner="$(mktemp -d)"
trap 'rm -rf "$runner"' EXIT
/usr/bin/xcrun swiftc -O "$project/Benchmarks/Footprint.swift" -o "$runner/footprint"
"$runner/footprint" "$bundle" "$dpr" "$settle"
