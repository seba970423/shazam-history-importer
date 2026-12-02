#!/bin/bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'Building requires macOS and the Xcode Command Line Tools.' >&2
    exit 1
fi

architectures=("$(uname -m)")
if [[ "$#" == 1 && "$1" == --universal ]]; then
    architectures=(x86_64 arm64)
elif [[ "$#" != 0 ]]; then
    printf '%s\n' 'Usage: ./scripts/build.sh [--universal]' >&2
    exit 2
fi

project="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$project/dist"
stage="$(mktemp -d "$project/dist/.build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app_name='Shazam History Importer.app'
app="$stage/$app_name"
executable="$app/Contents/MacOS/ShazamHistoryImporter"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$project/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$project/LICENSE" "$app/Contents/Resources/LICENSE"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
minimum_macos="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$app/Contents/Info.plist")"

sdk="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
binaries=()
for arch in "${architectures[@]}"; do
    binary="$stage/importer-$arch"
    printf 'Building %s\n' "$arch"
    /usr/bin/xcrun swiftc -sdk "$sdk" -target "$arch-apple-macos$minimum_macos" \
        -module-name ShazamHistoryImporter -swift-version 5 -parse-as-library -O \
        "$project"/Sources/*.swift -lsqlite3 -o "$binary"
    binaries+=("$binary")
done
if [[ "${#binaries[@]}" == 1 ]]; then
    mv "${binaries[0]}" "$executable"
else
    /usr/bin/xcrun lipo -create "${binaries[@]}" -output "$executable"
fi

/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
destination="$project/dist/$app_name"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$destination"
    fi
    exit 1
fi
printf 'Built %s\n' "$destination"
