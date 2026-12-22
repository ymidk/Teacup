#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."

failed=0

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  failed=1
}

# 1. No @unchecked Sendable anywhere in Sources/
if matches="$(grep -rn '@unchecked[[:space:]]\+Sendable' Sources/ || true)" && [[ -n "$matches" ]]; then
  printf '%s\n' "$matches" >&2
  fail "Found @unchecked Sendable in Sources/; use actor isolation or lock-protected state instead."
fi

# 2. All UserDefaults access must go through Sources/Settings.swift
if matches="$(grep -rn '\bUserDefaults\b' Sources/ --exclude='Settings.swift' || true)" && [[ -n "$matches" ]]; then
  printf '%s\n' "$matches" >&2
  fail "Direct UserDefaults access outside Sources/Settings.swift."
fi

# 3. @AppStorage keys must use typed Settings.Key constants, never raw string literals
if matches="$(grep -rn '@AppStorage([[:space:]]*"' Sources/ || true)" && [[ -n "$matches" ]]; then
  printf '%s\n' "$matches" >&2
  fail "Found raw string literal in @AppStorage; declare the key in Settings.Key."
fi

# 4. Headless core domain & transport files must not import UI, media-player, or Combine frameworks
headless_files=(
  Sources/AppClock.swift
  Sources/DLNA.swift
  Sources/DLNAPlaybackSession.swift
  Sources/LibraryStores.swift
  Sources/Lyrics.swift
  Sources/PageState.swift
  Sources/Playback.swift
  Sources/PlaybackDiagnostics.swift
  Sources/PlaybackQueue.swift
  Sources/Recommendations.swift
  Sources/Releases.swift
  Sources/Scrobbling.swift
  Sources/Settings.swift
)
for file in "${headless_files[@]}"; do
  if matches="$(grep -En '^[[:space:]]*(@preconcurrency[[:space:]]+)?import[[:space:]]+(SwiftUI|AppKit|AVFoundation|AVKit|MediaPlayer|Combine)\b' "$file" || true)" && [[ -n "$matches" ]]; then
    printf '%s:%s\n' "$file" "$matches" >&2
    fail "$file must remain free of UI/audio/Combine framework imports."
  fi
done

# 5. Keep compiler warnings fatal in build and test scripts
for script in build.sh scripts/test.sh; do
  if ! grep -q -- '-warnings-as-errors' "$script"; then
    fail "$script must pass -warnings-as-errors to swiftc."
  fi
done

# 6. No test-only state backdoors in Sources/ (only the @main entry-point guard and Library.defaultAudioOutputEnabled may reference TEACUP_TEST)
if matches="$(grep -rn 'ForTesting\b' Sources/ || true)" && [[ -n "$matches" ]]; then
  printf '%s\n' "$matches" >&2
  fail "Found *ForTesting helper in Sources/; test through public interfaces or inject dependencies."
fi
if ! python3 - <<'PY'
import pathlib, re, sys

cond_re = re.compile(r'^\s*#(if|elseif)\b.*\bTEACUP_TEST\b')
allowed_library_block = [
    "#if TEACUP_TEST",
    "static let defaultAudioOutputEnabled = false",
    "#else",
    "static let defaultAudioOutputEnabled = true",
    "#endif",
]
errors = []

for path in sorted(pathlib.Path("Sources").rglob("*.swift")):
    lines = path.read_text(encoding="utf-8").splitlines()
    for idx, line in enumerate(lines):
        if not cond_re.match(line):
            continue
        rel = path.as_posix()
        stripped = line.strip()
        if rel == "Sources/Teacup.swift" and stripped == "#if !TEACUP_TEST":
            rest = [l.strip() for l in lines[idx + 1:] if l.strip()]
            if rest and rest[0].startswith("@main struct TeacupApp"):
                continue
        if rel == "Sources/Library.swift":
            block = [l.strip() for l in lines[idx : idx + 5]]
            if block == allowed_library_block:
                continue
        errors.append(f"{rel}:{idx + 1}: {line}")

if errors:
    for err in errors:
        print(err, file=sys.stderr)
    sys.exit(1)
PY
then
  fail "Unexpected TEACUP_TEST conditional in Sources/; prefer dependency injection."
fi

# 7. Use macOS 14 @Observable stores rather than coarse ObservableObject / @Published / objectWillChange
if matches="$(grep -rn '\bObservableObject\b\|@Published\b\|\bobjectWillChange\b' Sources/ || true)" && [[ -n "$matches" ]]; then
  printf '%s\n' "$matches" >&2
  fail "Use @Observable stores instead of ObservableObject, @Published, or objectWillChange."
fi

# 8. Corner radii and animation timings come from Radius and Motion in Sources/Theme.swift
if matches="$(grep -rnE 'cornerRadius:[^,)]*[0-9]|cornerRadius:[[:space:]]*CGFloat[[:space:]]*=' Sources/ | grep -vE '^Sources/Theme\.swift:[0-9]+:[[:space:]]*context\.fill\(Path\(roundedRect: rect, cornerRadius: width / 2\), with: \.foreground\)$' || true)" && [[ -n "$matches" ]]; then
  printf '%s\n' "$matches" >&2
  fail "Found a hard-coded corner radius; use Radius."
fi
if ! python3 - <<'PY'
import pathlib, re, sys

motion_case_re = re.compile(r'^\s*case \.(quick|standard|slow|spring):\s')
player_smoothing_re = re.compile(r'^\s*withAnimation\(interpolate \? \.linear\(duration: smoothing\) : nil\) \{ position = clamped\(next\) \}$')
anim_re = re.compile(
    r'\.(easeIn|easeOut|easeInOut|linear|snappy|smooth|bouncy|spring|interactiveSpring|interpolatingSpring|timingCurve)\b'
    r'|\bAnimation\.'
    r'|\.(animation)\(\.'
    r'|withAnimation\s*\{'
    r'|withAnimation\s*\(\.'
)
errors = []

for path in sorted(pathlib.Path("Sources").rglob("*.swift")):
    rel = path.as_posix()
    for idx, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        if rel == "Sources/Theme.swift" and motion_case_re.match(line):
            continue
        if rel == "Sources/PlayerBar.swift" and player_smoothing_re.match(line):
            continue
        cleaned = re.sub(r'\.motion\(\.spring\b', '.motion(.TOKEN', line)
        if anim_re.search(cleaned):
            errors.append(f"{rel}:{idx}: {line}")

if errors:
    for err in errors:
        print(err, file=sys.stderr)
    sys.exit(1)
PY
then
  fail "Found a direct or hard-coded animation; use Motion in Sources/Theme.swift."
fi

if [[ "$failed" -ne 0 ]]; then
  exit 1
fi
printf 'Architectural guardrails passed.\n'
