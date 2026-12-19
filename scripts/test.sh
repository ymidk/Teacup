#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source scripts/sdk.sh
mkdir -p .build/tests
xcrun swiftc -swift-version 6 -warnings-as-errors -D TEACUP_TEST -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -module-cache-path .build/tests/modules Sources/*.swift Tests/*.swift -o .build/tests/Checks
python3 Tests/receiver.py .build/tests/Checks "$@"
