#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
build_directory="$(dirname "$project")/build"
configuration=release
launch=false
archive=false
for argument in "$@"; do
    case "$argument" in
        --run) launch=true ;;
        --archive) archive=true ;;
        *) printf 'Unknown option: %s\n' "$argument" >&2; exit 2 ;;
    esac
done

swift_build=(swift build --package-path "$project" --scratch-path "$build_directory" --configuration "$configuration")
"${swift_build[@]}"
binary_directory="$("${swift_build[@]}" --show-bin-path)"
bundle="$build_directory/AssetCrate.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$bundle/Contents/Helpers" "$bundle/Contents/Frameworks"
install -m 755 "$binary_directory/AssetCrate" "$bundle/Contents/MacOS/AssetCrate"
install -m 755 "$binary_directory/assetcrate-library" "$bundle/Contents/Helpers/assetcrate-library"
install -m 644 "$project/Info.plist" "$bundle/Contents/Info.plist"
staging="$(mktemp -d "$build_directory/assetcrate-package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
framework="GLTFKit2.framework"
framework_binary="$framework/Versions/A/GLTFKit2"
framework_target="$bundle/Contents/Frameworks/$framework"
/usr/bin/ditto "$binary_directory/$framework" "$framework_target"
/usr/bin/lipo "$bundle/Contents/Frameworks/$framework_binary" -thin "$(uname -m)" -output "$staging/GLTFKit2"
install -m 755 "$staging/GLTFKit2" "$bundle/Contents/Frameworks/$framework_binary"
/usr/bin/install_name_tool -change "@rpath/$framework_binary" "@executable_path/../Frameworks/$framework_binary" "$bundle/Contents/MacOS/AssetCrate"
/usr/bin/install_name_tool -change "@rpath/$framework_binary" "@executable_path/../Frameworks/$framework_binary" "$bundle/Contents/Helpers/assetcrate-library"
licenses="$bundle/Contents/Resources/Licenses"
mkdir -p "$licenses"
install -m 644 "$build_directory/checkouts/GRDB.swift/LICENSE" "$licenses/GRDB.txt"
install -m 644 "$build_directory/checkouts/GLTFKit2/LICENSE" "$licenses/GLTFKit2.txt"
install -m 644 "$build_directory/checkouts/GLTFKit2/GLTFKit2/deps/cgltf/LICENSE" "$licenses/cgltf.txt"
iconset="$staging/AssetCrate.iconset"
mkdir "$iconset"
icon="$project/Resources/AppIcon.png"
for size in 16 32 128 256 512; do
    retina=$((size * 2))
    /usr/bin/sips -z "$size" "$size" "$icon" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    /usr/bin/sips -z "$retina" "$retina" "$icon" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns -o "$bundle/Contents/Resources/AssetCrate.icns" "$iconset"
if [[ -d "$binary_directory/GRDB_GRDB.bundle" ]]; then
    /usr/bin/ditto "$binary_directory/GRDB_GRDB.bundle" "$bundle/Contents/Resources/GRDB_GRDB.bundle"
fi
/usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null
/usr/bin/codesign --force --sign "${ASSETCRATE_SIGN_IDENTITY:--}" "$framework_target"
/usr/bin/codesign --force --sign "${ASSETCRATE_SIGN_IDENTITY:--}" "$bundle/Contents/Helpers/assetcrate-library"
/usr/bin/codesign --force --sign "${ASSETCRATE_SIGN_IDENTITY:--}" "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
# The bundle itself changes when its nested resources are replaced.
touch -m "$bundle"
printf '%s\n' "$bundle"
if $archive; then
    output="$build_directory/AssetCrate-macOS-$(uname -m).zip"
    staged="$staging/AssetCrate.zip"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$bundle" "$staged"
    mv -f "$staged" "$output"
    printf '%s\n' "$output"
fi
if $launch; then
    open "$bundle"
fi
