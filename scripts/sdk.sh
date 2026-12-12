# Sourced by build.sh and scripts/test.sh. Leaves SDKROOT alone when it is already set.
#
# From macOS 27, the SDK expands SwiftUI's @State and its relatives through a compiler plugin that
# ships with Xcode but not with the Command Line Tools. On a Tools-only Mac the default SDK cannot
# build the app, so use the newest earlier SDK the Tools installed beside it.
if [[ -z "${SDKROOT:-}" ]]; then
  developer="$(xcode-select -p)"
  default_sdk="$(xcrun --show-sdk-version)"
  if [[ ! -d "$developer/Platforms/MacOSX.platform" && "${default_sdk%%.*}" -ge 27 ]]; then
    fallback=""
    for sdk in "$developer"/SDKs/MacOSX[0-9]*.sdk; do
      [[ -d "$sdk" && ! -L "$sdk" ]] || continue
      version="${sdk##*/MacOSX}"; version="${version%.sdk}"
      [[ "${version%%.*}" -lt 27 ]] || continue
      if [[ -z "$fallback" ]] || [[ "$(printf '%s\n%s\n' "$fallback_version" "$version" | sort -V | tail -1)" == "$version" ]]; then
        fallback="$sdk"; fallback_version="$version"
      fi
    done
    if [[ -z "$fallback" ]]; then
      printf '%s\n' "The macOS $default_sdk SDK needs Xcode to build SwiftUI code, and no earlier SDK is installed." \
        "Install Xcode and select it with xcode-select, or set SDKROOT to an SDK to use." >&2
      exit 1
    fi
    export SDKROOT="$fallback"
    printf 'Using the macOS %s SDK: the default SDK needs Xcode.\n' "$fallback_version" >&2
  fi
fi
