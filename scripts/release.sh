#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a previously stored notarytool profile}"
./build.sh release
app=.build/release/SoundShelf.app
bundle_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
dist="$(mktemp -d "$PWD/.build/release/distribution.XXXXXX")"
archive="$dist/SoundShelf-$bundle_version.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$dist/Notarization.zip"
xcrun notarytool submit "$dist/Notarization.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
/usr/bin/ditto -c -k --keepParent "$app" "$archive"
shasum -a 256 "$archive"
