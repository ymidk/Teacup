# Contributing to Teacup

Thanks for your interest in contributing to Teacup!

## Requirements

- macOS 14 or newer
- Xcode toolchain with Swift 6 support
- Python 3 (for the local DLNA/OpenSubsonic test fixture)

## Development workflow

1. Fork the repository and create a branch from `main`.
2. Build and run a local development app:
   ```sh
   ./build.sh dev
   open .build/dev/Teacup.app
   ```
   Development builds use an ad-hoc signature and a separate bundle identifier (`local.teacup.dev`), preferences, and Keychain namespace.
3. Run the architectural checks and automated test suite before opening a pull request:
   ```sh
   ./scripts/lint.sh
   ./scripts/test.sh
   ```

## Guidelines

- Keep changes focused and well-scoped.
- Match the existing Swift 6 strict concurrency conventions (`-warnings-as-errors` and `./scripts/lint.sh` enforce zero warnings, no `@unchecked Sendable`, `Settings`-only `UserDefaults` access, and headless core isolation).
- Add or update checks in `Tests/Checks.swift` for playback, DLNA, queue, caching, or protocol changes.
- Never commit personal server URLs, credentials, Keychain data, or copyrighted media/artwork.
- For hardware/DLNA changes, include what receiver(s) and scenarios you smoke-tested (warm start, standby wake, skip/seek, next-track handoff, cancellation).

## Reporting issues

Use the GitHub issue templates for bug reports and feature requests. Redact credentials, authenticated URLs, private IP addresses, and personal music history before sharing logs or dropout reports.
