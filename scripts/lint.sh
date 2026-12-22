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
if ! python3 - <<'PY'
import pathlib, re, sys

exempt_lines = {
    ("Sources/Theme.swift", "context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .foreground)"),
    ("Sources/Theme.swift", "RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)"),
    ("Sources/Theme.swift", "RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)"),
    ("Sources/Theme.swift", "content.animation(motion.animation(reduceMotion: reduceMotion), value: value)"),
    ("Sources/PlayerBar.swift", "withAnimation(interpolate ? .linear(duration: smoothing) : nil) { position = clamped(next) }"),
}
motion_case_re = re.compile(r'^\s*case \.(quick|standard|slow|spring):\s')
approved_motion_re = re.compile(
    r'\bMotion\s*\.\s*(?:quick|standard|slow|spring)\s*\.\s*animation\s*\(\s*reduceMotion:(?!\s*false\b)'
)
approved_modifier_re = re.compile(
    r'\.motion\s*\(\s*(?:[^,():?]+\?\s*(?:Motion\s*)?\.(?:quick|standard|slow|spring)\s*:\s*)?'
    r'(?:Motion\s*)?\.(?:quick|standard|slow|spring)\b'
)
regex_literal_re = re.compile(r'(#+)/[\s\S]*?/\1|(?<![^\s(,=:\[{])/(?![\s/*)])(?:\\.|[^/\\\n])+/')
radius_re = re.compile(
    r'\bcornerRadius\s*:(?!\s*(?:[^,():?]+\?\s*Radius\.(?:small|control|card|panel)\s*:\s*)?Radius\.(?:small|control|card|panel)\s*[,)])'
    r'|\.cornerRadius\s*\('
    r'|\bcornerSize\s*:'
    r'|\bcornerRadii\s*:'
    r'|\bRectangleCornerRadii\b'
    r'|\b(?:top|bottom)(?:Leading|Trailing)Radius\s*:'
)
anim_re = re.compile(
    r'\.(?:easeIn|easeOut|easeInOut|linear|snappy|smooth|bouncy|spring|interactiveSpring|interpolatingSpring|timingCurve)\b'
    r'|\bAnimation\s*\.'
    r'|\.animation\s*\((?!\s*(?:minimumInterval:|nil\s*[,)]))'
    r'|\bwithAnimation\b(?!\s*\(\s*(?:APPROVED\b|nil\s*[,)]))'
    r'|\bTransaction\s*\(\s*animation\s*:(?!\s*(?:APPROVED|nil)\b)'
    r'|\bwithTransaction\s*\(\s*\\\.animation\b(?!\s*,\s*(?:APPROVED|nil)\b)'
    r'|\.animation\s*=(?!=)(?!\s*(?:APPROVED|nil)\b)'
    r'|\.(?:phaseAnimator|keyframeAnimator)\s*\('
    r'|\bAPPROVED\b[^\n;{}]*\??\s*\.\s*(?:speed|delay|repeatCount|repeatForever)\s*\('
)

def strip_comments_and_strings(text: str) -> str:
    out = []
    modes = [("code", 0)]
    i, n = 0, len(text)
    while i < n:
        kind, param = modes[-1]
        if kind == "code":
            if text.startswith("//", i):
                while i < n and text[i] != "\n":
                    out.append(" ")
                    i += 1
            elif text.startswith("/*", i):
                depth = 1
                out.append("  ")
                i += 2
                while i < n and depth > 0:
                    if text.startswith("/*", i):
                        depth += 1
                        out.append("  ")
                        i += 2
                    elif text.startswith("*/", i):
                        depth -= 1
                        out.append("  ")
                        i += 2
                    else:
                        out.append("\n" if text[i] == "\n" else " ")
                        i += 1
            elif literal := regex_literal_re.match(text, i):
                out.append("".join("\n" if ch == "\n" else " " for ch in literal.group(0)))
                i = literal.end()
            else:
                h = 0
                while i + h < n and text[i + h] == "#":
                    h += 1
                if i + h < n and text[i + h] == '"':
                    if text.startswith('"""', i + h):
                        modes.append(("multi", h))
                        out.append(" " * (h + 3))
                        i += h + 3
                    else:
                        modes.append(("single", h))
                        out.append(" " * (h + 1))
                        i += h + 1
                else:
                    ch = text[i]
                    out.append(ch)
                    if len(modes) > 1:
                        if ch == "(":
                            modes[-1] = ("code", param + 1)
                        elif ch == ")":
                            if param == 1:
                                modes.pop()
                            else:
                                modes[-1] = ("code", param - 1)
                    i += 1
        else:
            esc = "\\" + ("#" * param)
            if text.startswith(esc + "(", i):
                out.append(" " * len(esc) + "(")
                i += len(esc) + 1
                modes.append(("code", 1))
            elif text.startswith(esc, i) and i + len(esc) < n:
                nxt = text[i + len(esc)]
                out.append(" " * len(esc) + ("\n" if nxt == "\n" else " "))
                i += len(esc) + 1
            elif kind == "multi" and text.startswith('"""' + ("#" * param), i):
                out.append(" " * (3 + param))
                i += 3 + param
                modes.pop()
            elif kind == "single" and text.startswith('"' + ("#" * param), i):
                out.append(" " * (1 + param))
                i += 1 + param
                modes.pop()
            else:
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
    return "".join(out)

def preserve_newlines(token: str):
    def repl(match: re.Match[str]) -> str:
        return "\n" * match.group(0).count("\n") + token
    return repl

errors = []
for path in sorted(pathlib.Path("Sources").rglob("*.swift")):
    rel = path.as_posix()
    raw_lines = path.read_text(encoding="utf-8").splitlines()
    masked_lines = []
    for line in raw_lines:
        if (rel, line.strip()) in exempt_lines or (rel == "Sources/Theme.swift" and motion_case_re.match(line)):
            masked_lines.append("")
        else:
            masked_lines.append(line)
    cleaned = strip_comments_and_strings("\n".join(masked_lines))
    cleaned = approved_motion_re.sub(preserve_newlines("APPROVED"), cleaned)
    cleaned = approved_modifier_re.sub(preserve_newlines(".motion(.APPROVED"), cleaned)

    flagged = set()
    for pattern in (radius_re, anim_re):
        for m in pattern.finditer(cleaned):
            line_no = cleaned.count("\n", 0, m.start()) + 1
            if line_no not in flagged:
                flagged.add(line_no)
                errors.append((rel, line_no, raw_lines[line_no - 1].strip()))

if errors:
    for rel, line_no, snippet in sorted(errors):
        print(f"{rel}:{line_no}: {snippet}", file=sys.stderr)
    sys.exit(1)
PY
then
  fail "Found a hard-coded corner radius or direct animation; use Radius and Motion in Sources/Theme.swift."
fi

if [[ "$failed" -ne 0 ]]; then
  exit 1
fi
printf 'Architectural guardrails passed.\n'
