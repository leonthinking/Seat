<p align="center">
  <img src="Sources/SeatApp/Resources/SeatMark.png" width="96" height="96" alt="Seat">
</p>
<h1 align="center">Seat</h1>
<p align="center">
  <strong>你的片库，你的影院。</strong><br>
  开源的原生 macOS 播放器。连接你的媒体服务器，让 Mac 直接播放 NAS 上的原片。
</p>

<p align="center">
  <a href="https://github.com/leonthinking/Seat/releases/latest"><strong>下载 Mac 版</strong></a> ·
  <a href="https://seat-mac.vercel.app/">官网</a> ·
  <a href="https://github.com/leonthinking/Seat/releases">更新日志</a> ·
  <a href="docs/media-servers.md">连接指南</a> ·
  <a href="https://github.com/leonthinking/Seat/issues">反馈问题</a> ·
  <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/leonthinking/Seat/releases/latest"><img src="https://img.shields.io/github/v/release/leonthinking/Seat?label=Seat" alt="最新稳定版"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-555" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Mac-Apple%20Silicon-555" alt="Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--or--later-555" alt="GPL-3.0-or-later"></a>
</p>

![Seat 首页展示《午夜回声》和两部可继续观看的影片](docs/screenshots/home.jpg)

## 用 Seat 看电影和追剧

- **原片直放**　下载版内置 libmpv 和 FFmpeg。即使 NAS 无法转码，Mac 也能直接播放 MKV 中的 HEVC 视频和 AC-3 音频。
- **智能内存缓存**　原画播放时，Seat 按码率和倍速预读，遇到断流后会临时增加预读量。弱网下起播前会额外缓冲，最长 12 秒，点“立即播放”可跳过本次等待。在“设置 → 播放”可调整缓存策略或关闭弱网起播预缓冲。点“播放信息”可查看码率、读取速度、已缓冲时长和丢帧。
- **接着上次看**　从首页回到上次停下的位置。追剧时可跨季选集，在 Emby 和 Jellyfin 上还能开启下一集预加载。
- **本机 AI 字幕**　用原画播放时，macOS 15 起可在原文上方显示译文，macOS 26 起可直接从影片音轨生成字幕。可用语言取决于系统和语言包。
- 语音识别默认优先使用已安装的 [TinyASR](https://github.com/dkaraush/tinyasr)，缺少对应语言包时使用系统语音。在“设置 → AI 字幕 → 查看全部语言…”选取原文语言，再点击下载。每个包约 30–40 MB，部分语言共用一个包，首次另需约 2 MB 的语音检测模型。只有主动下载才会从 GitHub 获取模型。选择“仅用系统语音”可切回 Apple，播放面板中的切换只影响本次播放。
- **按自己的习惯播放**　悬停预览画面，切换音轨、字幕和倍速，或按 <kbd>P</kbd> 进入系统画中画。常用按钮可以自己排列。

<p align="center">
  <a href="docs/screenshots/detail.jpg"><img src="docs/screenshots/detail.jpg" width="47%" alt="在《蓝星彼岸》详情页选择 1080p MKV 或 720p MP4"></a>
  <a href="docs/screenshots/player.jpg"><img src="docs/screenshots/player.jpg" width="51%" alt="Seat 播放窗口中的时间轴、倍速、字幕与音轨控件"></a>
  <br><sub>影片选版与原画播放 · 点击图片查看大图。截图使用虚构的演示片库。</sub>
</p>

## 支持的媒体服务器

首次使用需要可访问的媒体服务器和相应账号。Seat 不提供片源。请先在 NAS 上启用媒体库服务，不能直接添加 SMB 或 WebDAV 文件夹。

| 媒体服务器 | 原片直放 | 服务端转码 |
| --- | :---: | :---: |
| Emby | ✓ | ✓ |
| Jellyfin | ✓ | ✓ |
| Plex | ✓ | — |
| 飞牛私有云 | ✓ | — |
| 极空间影视 | ✓ | — |
| 绿联云 | ✓ | — |
| KinoFlow | ✓ | — |

转码需要服务器支持和账号授权。进度同步、收藏和已看标记也取决于服务端。其他兼容服务可尝试「Emby 兼容」入口。[查看账号、端口和各平台限制](docs/media-servers.md)

## 下载与安装

**仅支持 Apple Silicon Mac，需运行 macOS 14 或更高版本。**

1. 从[最新发行版](https://github.com/leonthinking/Seat/releases/latest)下载 `Seat-版本-arm64.dmg`。
2. 打开 DMG，将 Seat 拖入「应用程序」。推出磁盘映像，再从「应用程序」打开 Seat。
3. 选择服务器，登录并勾选片库。通过局域网连接时，如有提示，请允许 Seat 访问本地网络。

<details>
<summary><strong>首次打开时，macOS 提示无法验证开发者？</strong></summary>

使用 ad-hoc 签名、未经 Apple 公证的版本可能触发此提示。签名状态见[发行说明](https://github.com/leonthinking/Seat/releases/latest)。

请先确认安装包来自 Seat 的 GitHub 发行页，并按下方说明校验文件。确认来源可信且校验通过后，可在「系统设置 → 隐私与安全性」中对 Seat 选择「仍要打开」。[查看 Apple 的说明](https://support.apple.com/zh-cn/102445)

</details>

<details>
<summary><strong>如何校验下载的安装包？</strong></summary>

从同一发行版下载配套的 `.dmg.sha256` 文件，和 DMG 一起放入一个空文件夹。在该文件夹中打开终端，运行以下命令。

```sh
shasum -a 256 -c Seat*.dmg.sha256
```

结果应显示 `OK`。若校验失败，请勿打开安装包，重新下载这两个文件后再试。

</details>

## 常用快捷键

| 按键 | 操作 |
| --- | --- |
| 空格 · ← / → | 播放或暂停 · 后退或前进 |
| ⇧⌘E · ⌥⌘← / ⌥⌘→ | 选集 · 上一集或下一集 |
| P · ⇧⌘A | 画中画 · AI 字幕 |

菜单栏「播放 → 播放快捷键…」可查看完整列表。[播放指南](docs/playback.md)介绍了兼容模式、语言包、自定义控制栏和画面保存。

## 隐私与反馈

Seat 将访问令牌和连接设置分开保存在本机。浏览和播放时会向所选服务请求影片信息和媒体，并向支持的服务器回写观看进度。AI 字幕默认关闭，识别和翻译在 Mac 上完成。手动检查更新时会访问 GitHub。

「设置 → 关于」可检查更新或查看最近 7 天内的最多 100 条本机脱敏错误记录。日志不会自动附在反馈中。[报告问题](https://github.com/leonthinking/Seat/issues/new)时请提供 Seat 和 macOS 版本、芯片、服务器类型与复现步骤，隐去地址、账号、令牌和私人媒体信息。

## 开发与测试

在 Apple Silicon Mac 上安装 Xcode 26 或更新版本和 Python 3.10 或更新版本，选用 Xcode 的命令行工具。在仓库根目录执行以下命令。

```sh
brew install mpv ffmpeg python
export PATH="$(brew --prefix python)/libexec/bin:$PATH"
./scripts/build-app.sh release --local
open build/Seat.app
./scripts/test.sh
```

离线测试覆盖服务器接口、播放、界面和打包。发行前还会在真机上用发行版解码库验证起播、帧率、定位和换轨静音。[真实服务测试](scripts/integration/README.md) · [发布与维护](docs/releases.md)

<details>
<summary>构建 DMG 或仅使用系统播放器</summary>

`./scripts/package-release.sh` 会下载并校验固定版本的解码库和第三方源码，在 `build/releases` 中生成 arm64 安装包。安装发行版无需 Homebrew。

`./scripts/build-app.sh release --public` 生成仅用 AVPlayer 的 `build/public/Seat.app`，可直放受支持的 H.264/AAC 文件，其他媒体需要服务器提供 HLS 转码流。

</details>

## 许可证与致谢

Seat 代码和项目资源采用 [GPL-3.0-or-later](LICENSE)。感谢 mpv、FFmpeg 和其他[第三方媒体库](docs/third-party-media.md)。安装包附带依赖的许可与署名，每个发行版均提供应用与解码依赖的对应源码。
