<p align="center">
  <img src="Sources/SeatApp/Resources/SeatMark.png" width="96" height="96" alt="Seat">
</p>
<h1 align="center">Seat</h1>
<p align="center">
  <strong>Your library, your cinema.</strong><br>
  A native, open-source macOS player for your media server. Play original files from your NAS on your Mac.
</p>

<p align="center">
  <a href="https://github.com/leonthinking/Seat/releases/latest"><strong>Download for Mac</strong></a> ·
  <a href="https://seat-mac.vercel.app/en/">Website</a> ·
  <a href="https://github.com/leonthinking/Seat/releases">Release notes</a> ·
  <a href="docs/media-servers.en.md">Connect a server</a> ·
  <a href="https://github.com/leonthinking/Seat/issues">Issues</a> ·
  <a href="README.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/leonthinking/Seat/releases/latest"><img src="https://img.shields.io/github/v/release/leonthinking/Seat?label=Seat" alt="Latest stable release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-555" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Mac-Apple%20Silicon-555" alt="Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--or--later-555" alt="GPL-3.0-or-later"></a>
</p>

![Seat home screen with a featured film and two titles in Continue Watching](docs/screenshots/home.jpg)

## Watching movies and TV in Seat

- **Play original files.** Seat includes libmpv and FFmpeg. Your Mac can play HEVC video and AC-3 audio in MKV files even if your NAS cannot transcode.
- **Pick up where you left off.** Resume from the home screen or browse episodes across seasons. On Emby and Jellyfin, you can preload the next episode.
- **Read subtitles in two languages.** During Direct Play, macOS 15 or later can show a translation above the original text. On macOS 26 or later, Seat can also transcribe the soundtrack. Available languages depend on your system and installed language packs.
- **Make the player your own.** Hover to preview a frame, switch audio and subtitle tracks, change speed or press <kbd>P</kbd> for Picture in Picture. Rearrange the controls you use most.

<p align="center">
  <a href="docs/screenshots/detail.jpg"><img src="docs/screenshots/detail.jpg" width="47%" alt="Choosing between 1080p MKV and 720p MP4 versions of a movie"></a>
  <a href="docs/screenshots/player.jpg"><img src="docs/screenshots/player.jpg" width="51%" alt="The player timeline, speed, subtitle and audio controls"></a>
  <br><sub>Version picker and Direct Play. Click to enlarge. Screenshots show a fictional library.</sub>
</p>

## Supported servers

You need a reachable media server and an account. Seat does not supply movies or shows. Enable the media service on your NAS first. Seat connects to media libraries and cannot open SMB or WebDAV shares directly.

| Server | Direct Play | Server transcoding |
| --- | :---: | :---: |
| Emby | ✓ | ✓ |
| Jellyfin | ✓ | ✓ |
| Plex | ✓ | — |
| fnOS (飞牛私有云) | ✓ | — |
| ZSpace (极空间影视) | ✓ | — |
| UGREEN (绿联云) | ✓ | — |
| KinoFlow | ✓ | — |

Transcoding requires server support and account permission. Progress sync, favorites and watched status vary by server. For other compatible services, try the Emby 兼容 option. [Check accounts, ports and platform limits](docs/media-servers.en.md)

## Download and install

**Current releases require Apple silicon and macOS 14 or later.** Upgrading from SeatSix? Quit it with ⌘Q first. Check the signing status in the release notes. For **ad-hoc signed builds without Apple notarization**, verify the download before opening it.

1. Get `Seat-<version>-arm64.dmg` and its `.dmg.sha256` file from the [latest release](https://github.com/leonthinking/Seat/releases/latest).
2. After verification, open the DMG, drag Seat to Applications, eject the disk image and launch Seat from Applications.
3. Choose your server, sign in and select your libraries. Allow local network access if macOS asks when connecting over your LAN.

<details>
<summary><strong>Verify the download and open Seat for the first time</strong></summary>

Put the DMG and checksum file from the same release in an empty folder. Open Terminal in that folder and run the command below. Look for `OK`. If verification fails, stop and download both files again.

```sh
shasum -a 256 -c Seat*.dmg.sha256
```

If macOS cannot verify the developer, check the source and checksum first. If you trust this build, go to System Settings → Privacy & Security and choose Open Anyway for Seat. [Apple’s guide to opening apps](https://support.apple.com/en-us/102445)

</details>

<details>
<summary><strong>Upgrading from SeatSix</strong></summary>

Closing the window leaves SeatSix running. Quit with ⌘Q before installing and opening Seat. The apps share data, so never run them together. Check your connections, sign-in status, playback settings and progress. Then move only `SeatSix.app` to the Trash. Avoid cleanup tools that remove shared data.

</details>

<details>
<summary><strong>Older releases for Intel Macs</strong></summary>

[v0.1.2](https://github.com/leonthinking/Seat/releases/tag/v0.1.2) is the last Universal release for Intel and Apple silicon Macs. Look for the `-universal.dmg` suffix. Version 0.1.0 used the name SeatSix. See each release’s notes for available features.

</details>

## Keyboard shortcuts

| Keys | Actions |
| --- | --- |
| Space · ← / → | Play or pause · Seek backward or forward |
| ⇧⌘E · ⌥⌘← / ⌥⌘→ | Browse episodes · Previous or next episode |
| P · ⇧⌘A | Picture in Picture · AI subtitles |

Open 播放 → 播放快捷键… in the menu bar for the full list. The [playback guide](docs/playback.en.md) covers Compatibility mode, language packs, controls and saving frames. It includes the Chinese menu labels you’ll see in Seat.

## Privacy and feedback

Seat stores access tokens separately from connection settings on your Mac. It requests metadata and media from the services you connect and sends progress back to supported servers. AI subtitles are off by default. Transcription and translation run on your Mac. Manual update checks contact GitHub.

In Settings → About (设置 → 关于), check for updates or review up to 100 redacted local error records from the last seven days. Logs are never attached automatically. When [reporting an issue](https://github.com/leonthinking/Seat/issues/new), include your Seat and macOS versions, chip, server type and steps to reproduce. Remove addresses, account names, tokens and private media details.

## Development and testing

Use an Apple silicon Mac with Xcode 26 or later and Python 3.10 or later. Select Xcode’s command line tools, then run these commands from the repository root.

```sh
brew install mpv ffmpeg python
export PATH="$(brew --prefix python)/libexec/bin:$PATH"
./scripts/build-app.sh release --local
open build/Seat.app
./scripts/test.sh
```

Offline tests cover server APIs, playback, UI and packaging. Before release, tests on a physical Mac use the release decoder to check startup, frame rate, seeking and mute behavior across track changes. [Server integration tests](scripts/integration/README.md) · [Release process](docs/releases.md) (in Chinese)

<details>
<summary>Build a DMG or use the system player only</summary>

`./scripts/package-release.sh` downloads and verifies pinned decoder libraries and third-party sources, then creates an arm64 disk image in `build/releases`. Installing a published release requires no Homebrew packages.

`./scripts/build-app.sh release --public` builds an AVPlayer-only app at `build/public/Seat.app`. It plays supported H.264/AAC files directly. Other media require a server that can transcode to HLS.

</details>

## License and credits

Seat’s code and project assets are licensed under [GPL-3.0-or-later](LICENSE). Thanks to mpv, FFmpeg and the other [media libraries](docs/third-party-media.md). Each package includes dependency licenses and credits. Each release provides the corresponding application and decoder sources.
