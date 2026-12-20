# Seat

Seat 是一款开源的原生 macOS 播放器，支持 Emby、Jellyfin、Plex、飞牛私有云、极空间影视、绿联云和 KinoFlow。连接后可浏览影片和剧集、搜索片库、播放及同步观看进度。下载版内置 libmpv，在 Mac 上直接解码 MKV、HEVC 等格式。首次使用需要一个可访问的媒体服务器及其账户。

## 下载与安装

**v0.1.2 之后的新版本仅支持搭载 Apple 芯片（Apple Silicon）的 Mac，系统要求为 macOS 14 或更高版本。** 已发布的 [v0.1.2](https://github.com/leonthinking/Seat/releases/tag/v0.1.2) 仍提供 Universal 安装包，可在 Apple 芯片和 Intel Mac 上使用。

**从 SeatSix 升级**时，请先按 ⌘Q 完全退出 SeatSix。只关闭窗口会让旧版留在后台。安装并打开 Seat，核对原有服务器连接、登录状态、播放设置和观看进度。两版共用数据，请勿同时运行，确认无误后仅将旧的 `SeatSix.app` 移到废纸篓，勿用清理工具删除关联数据。

1. 打开[最新发行版](https://github.com/leonthinking/Seat/releases/latest)或[官网](https://seat-mac.vercel.app/)，下载对应版本的 DMG。新版本使用 `Seat-版本-arm64.dmg`，v0.1.2 及更早版本沿用 `-universal.dmg` 后缀，v0.1.0 仍使用原名 **SeatSix**。
2. 打开 DMG，把应用拖到 **Applications（应用程序）**，推出磁盘映像后，从“应用程序”打开。
3. 首次安装时，在首页选择服务器类型，或点击“添加服务器”，登录后勾选要浏览的媒体库。Plex 支持网页登录和手动令牌。端口、账号和各项功能的适用范围见[媒体服务器连接指南](docs/media-servers.md)。通过局域网连接时，请允许 macOS 的本地网络访问请求。

发布说明列有签名状态。对于标明 **ad-hoc 签名、未经 Apple 公证** 的版本，先将同一 Release 的 DMG 与 `.dmg.sha256` 下载到同一目录，运行以下命令核对文件。若首次打开时 macOS 提示无法验证开发者，确认下载来源后，可在“系统设置 → 隐私与安全性”中对该应用选择“仍要打开”。在仅包含本次下载文件的目录执行校验。[Apple 的应用打开说明](https://support.apple.com/zh-cn/102445)

```sh
shasum -a 256 -c Seat*.dmg.sha256
```

## 播放

默认的“自动”模式优先读取服务器原片，由 Mac 解码。即使 NAS 没有转码能力，也可以播放 MKV 中的 HEVC 视频和 AC-3 音频。播放时可以切换可用的音轨和字幕、调整倍速，以及从上次观看的位置继续。外出时如果希望由服务器转码，可在支持转码的 Emby 或 Jellyfin 上选择“兼容”模式，通过 HLS 播放。转码需要当前账户拥有相应权限。

## 从源码构建

在搭载 Apple 芯片的 Mac 上安装 Xcode 26 或更高版本、Python 3.10 或更高版本，并选用 Xcode 的命令行工具。在项目根目录执行以下命令，会下载并校验固定版本的解码库和第三方源码，生成 arm64 安装包。

```sh
./scripts/package-release.sh
open build/releases
```

日常开发可用 Homebrew 安装依赖并构建适用于本机的版本。安装 Releases 中的应用无需 Homebrew。

```sh
brew install mpv ffmpeg python
export PATH="$(brew --prefix python)/libexec/bin:$PATH"
./scripts/build-app.sh release --local
open build/Seat.app
./scripts/test.sh
```

如需仅使用系统 AVPlayer，可执行 `./scripts/build-app.sh release --public`，生成 `build/public/Seat.app`。此配置可直放支持的 H.264/AAC 文件，其他媒体需要服务器提供 HLS 转码流。

报告问题时，请附上 macOS 版本、Mac 芯片、服务器类型，以及可复现步骤。请隐去地址、账号、访问令牌和私人媒体信息。[发布与维护说明](docs/releases.md)

## 许可证

Seat 项目代码及项目资源采用 GNU General Public License 第 3 版或任何更新版本（GPL-3.0-or-later）。安装包内附有各解码依赖的许可与署名。每个 Release 同时提供该版本的应用源码和解码依赖源码。[项目许可证](LICENSE) · [第三方媒体库说明](docs/third-party-media.md)
