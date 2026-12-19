#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
source scripts/sdk.sh
mode="${1:-dev}"
case "$mode" in
  dev) identity=-; identifier=local.teacup.dev; build_dir=.build/dev; optimization=-Onone ;;
  release)
    identity="${SIGNING_IDENTITY:?Set SIGNING_IDENTITY to a Developer ID Application identity}"
    identifier=local.teacup.player; build_dir=.build/release; optimization="-O -whole-module-optimization" ;;
  *) printf 'Usage: %s [dev|release]\n' "$0" >&2; exit 2 ;;
esac
app="$build_dir/Teacup.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
architectures=()
if [[ "$mode" == release ]]; then architectures=(arm64 x86_64); else architectures=("$(uname -m)"); fi
binaries=()
for arch in "${architectures[@]}"; do
  binary="$build_dir/Teacup-$arch"
  xcrun swiftc -swift-version 6 -warnings-as-errors $optimization -parse-as-library -target "$arch-apple-macosx14.0" \
    -module-cache-path "$build_dir/modules-$arch" -module-name Teacup Sources/*.swift -o "$binary"
  binaries+=("$binary")
done
xcrun lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/Teacup"
cp Sources/Info.plist "$app/Contents/Info.plist"
cp Sources/Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $identifier" "$app/Contents/Info.plist"
if [[ "$mode" == dev ]]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleName Teacup Dev' "$app/Contents/Info.plist"
  /usr/bin/codesign --force --sign - "$app"
else
  /usr/bin/codesign --force --sign "$identity" --options runtime --timestamp "$app"
  /usr/bin/codesign --verify --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
fi
/usr/bin/codesign --verify --strict "$app"
printf '%s\n' "$PWD/$app"
