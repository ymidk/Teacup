# Teacup

Teacup is a native macOS player for Navidrome and other OpenSubsonic servers. It plays on the Mac, through AirPlay, or on a DLNA receiver on the local network.

## Build and run

Teacup is currently distributed as source only (no prebuilt signed downloads yet). Use macOS 14 or newer and an Xcode toolchain (or Command Line Tools) that supports Swift 6.

```sh
./build.sh dev
open .build/dev/Teacup.app
```

The development build uses the SDK and an ad-hoc signature. It uses its own bundle identifier, preferences, and Keychain namespace. No Apple Developer account or signing certificate is needed for this build.

Enter a server address and credentials in the connection sheet. The protocol menu defaults to HTTPS. Choose HTTP for an unencrypted connection to a private IPv4 address, localhost, or IPv6 loopback. Pasting a full HTTP or HTTPS URL selects its protocol automatically. The choice is stored as part of the saved server address when you choose to remember the server. A device can observe authentication data on plain HTTP. Use HTTPS whenever possible.

The sidebar server button opens Connect when disconnected. Once connected, Add User saves another existing login on the current server. Switch between saved logins in Settings. Teacup does not create accounts on the server.

Teacup asks for Local Network access to discover and control local receivers and reach local music servers. Known devices are verified by address before they appear in the picker. New devices still use DLNA discovery.

The equalizer is visible in Settings and available from the slider icon in Now Playing. Presets and individual band gains apply to playback processed on the Mac, including AirPlay.

Teacup integrates with macOS Now Playing, so keyboard media keys, Control Center, and headphone buttons control both local playback and DLNA casting. It also reports what is playing and records listens to your music server (at half the track or four minutes); turn this off with Report Plays to the Music Server in Settings.

## Keyboard controls

| Shortcut | Action |
| --- | --- |
| Space | Play or pause |
| ⌘← / ⌘→ | Previous or next track |
| ⌥⌘← / ⌥⌘→ | Seek back or forward 10 seconds |
| ⌘↑ / ⌘↓ | Raise or lower playback volume |
| ⌘K | Open the command menu |
| ⌘1 – ⌘7 | Home, Artists, Albums, Songs, Playlists, Favorites, Browse |
| ⌥⌘U | Show or hide the queue |
| ↑ / ↓, Return | Move through the focused queue and play a track |
| ⌘F | Search |
| ⇧⌘D | Save a playback dropout report |

The command menu searches your library and also runs commands: go to a page, play a song, switch audio output, start Song Radio, or show lyrics. Use ↑ and ↓ to choose, Return to open or play, and Escape to close.

## Checks

```sh
./scripts/test.sh
```

The checks use a local fixture and synthetic audio bytes. They exercise connection policy, bounded relay reads, receiver recovery and cancellation without a Navidrome account or physical receiver. For a hardware smoke test, check warm start, one-click standby start, seek/resume, automatic next-track handoff, and cancellation after Play on a real receiver.

## Privacy and security

See [PRIVACY.md](PRIVACY.md) for what Teacup stores and sends. Please report security issues privately to the maintainer of the repository you obtained this copy from. Include the app version and relevant behavior. Redact credentials, authenticated URLs, network addresses, and music history before sharing logs.

## Release a signed Mac app

Source-only distributions can skip this section. Downloadable releases use Developer ID Application signing, the hardened runtime, and Apple notarization. The release build targets Apple silicon and Intel.

On a Mac with the release certificate and its private key in Keychain, store a notarization credential using Apple's documented [notarytool setup](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow). Export `SIGNING_IDENTITY` with the name or fingerprint of the Developer ID Application certificate and `NOTARY_PROFILE` with the stored Keychain profile name. Run `./scripts/release.sh`. The script builds, verifies, notarizes and staples the app, then prints the archive path and checksum. It does not publish the archive.

[Apple’s distribution requirements](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/)

## License

Source code is available under the [MIT License](LICENSE). Album artwork, lyrics, and other media displayed by the app are outside that license. The repository includes no music or album art.
