# Playing media in Seat

[Back to Seat](../README.en.md) · [Connect a server](media-servers.en.md) · [简体中文](playback.md)

## Choose a playback mode

Automatic mode (自动) tries to play the original file on your Mac first. The download includes libmpv and can play HEVC video with AC-3 audio in an MKV file. If a title has multiple versions, choose one on the details page, then resume or start from the beginning.

On a slower connection, try Compatibility mode (兼容) with Emby or Jellyfin. The server transcodes the video and delivers an HLS stream. Your account needs permission to transcode. You can still browse episodes and skip between them. Frame previews, Picture in Picture and AI subtitles require Direct Play with the bundled decoder.

## Keyboard shortcuts

Right-click or Control-click the video to open the playback menu. For the full list, open 播放 → 播放快捷键… in the menu bar.

| Key | Action |
| --- | --- |
| Space | Play or pause |
| ← / → | Seek backward or forward |
| ↓ / ↑ · M | Adjust volume · Toggle mute |
| `[` / `]` · `0` | Slow down or speed up · Reset to 1× |
| F / Esc | Toggle full screen / Leave full screen |
| P | Enter or leave Picture in Picture |
| ⇧⌘E | Browse episodes with ↑ ↓, press Return to play or Esc to close |
| ⌥⌘← / ⌥⌘→ | Previous or next episode |
| ⇧⌘A | Open AI subtitle options for this session |

## Subtitles and audio

Use the playback menu to switch audio and subtitle tracks. Open 字幕 → AI 字幕… to translate or transcribe the current video. Both features run on your Mac and are off by default.

- **Translate text subtitles** on macOS 15 or later. Select a text track to see translations above the original lines. You can correct a mislabeled source language. On macOS 26.4 or later, choose 高质量优先 for higher quality where the system and language pair support it.
- **Transcribe speech** on macOS 26 or later. If subtitles are missing or image-based, Seat can transcribe the soundtrack and translate the result. It reads additional data from the original file and never needs the microphone. Turn it on for each session. The first lines may take a moment after starting or seeking.

Press ⌘, and open 设置 → AI 字幕 to download language packs, choose a target language or enable automatic translation for future sessions. [Apple Translation](https://developer.apple.com/documentation/translation/translationsession) · [High fidelity](https://developer.apple.com/documentation/translation/translationsession/strategy/highfidelity)

## Player controls and episodes

- **Preview and seek.** Hover over the timeline for the time and linger for a thumbnail. Drag to scrub and release to seek. Click the time on the right to switch between total duration and time remaining.
- **Customize the controls.** Open 设置 → 播放器界面 to turn off thumbnails, set the auto-hide delay or rearrange buttons. Drag buttons or press ⌥↑ and ⌥↓. Hidden actions remain available under More (更多).
- **Auto-hide.** Moving the pointer out of the window hides the controls even when paused. Move it back to reveal them. While dragging the volume or timeline slider, the controls stay visible until you release it.
- **Picture in Picture.** You can also enter from 更多播放选项. Select 返回播放窗口 to return to the original window with the pause state preserved.
- **Save a frame.** Choose 更多播放选项 → 存储当前画面… to save a PNG with the original subtitles. Player controls and AI subtitles are excluded.
- **Preload the next episode.** Enable this under 设置 → 播放. It is off by default. Near the end of an episode during continuous Direct Play on standard Emby and Jellyfin connections, Seat tries to read the start of the next one. Check the episode picker for its status.

## Updates and troubleshooting

Open 设置 → 关于 to check for stable updates manually or visit GitHub Releases. If playback stops or progress fails to sync, open 错误日志 → 查看日志… and look for the playback stage, player and error code at the time of the problem. You can copy, export or clear the log. Remove addresses, account names, tokens and private media details before sharing.
