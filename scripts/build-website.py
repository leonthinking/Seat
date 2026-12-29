#!/usr/bin/env python3
"""Rebuild the Seat website offline, refresh it after a release, or verify production."""
import argparse
from dataclasses import asdict, dataclass
import hashlib
import json
import re
import subprocess
import sys
from html import escape
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WEBSITE = ROOT / "website"
SITE_ORIGIN = "https://seat-mac.vercel.app"
LEGACY_ORIGIN = "https://seatsix-mac.vercel.app"
REPO = "https://github.com/leonthinking/Seat"
LATEST = "https://api.github.com/repos/leonthinking/Seat/releases/latest"
SNAPSHOT = ROOT / "scripts/website-release.json"
PAGES = {"zh-CN": "/", "en": "/en/"}
SCREENS = {"library": (1607, 978), "detail": (1607, 978), "series": (1300, 870), "desert": (2304, 1296)}
SERVER_GROUPS = (("emby", "jellyfin"), ("plex", "fnos", "zspace", "ugreen", "kinoflow", "compatible"))
DEMOS = {
    "subtitles": ("original", "translated"), "timeline": ("timeline",),
    "controls": ("play", "custom"), "pip": ("pip",),
}
FRAME_SIZES = {name: (1120, 630) for frames in DEMOS.values() for name in frames}
FRAME_SIZES["pip"] = (1300, 870)
ASSETS = ("/assets/site.css", "/assets/site.js", "/assets/mark.png", "/assets/cinema.webp",
          *(f"/assets/{name}.webp" for name in {**SCREENS, **FRAME_SIZES}),
          *(f"/assets/login-{key}.webp" for group in SERVER_GROUPS for key in group),
          "/robots.txt", "/sitemap.xml")
UNIVERSAL_INSTALLERS = {
    "v0.1.0": "SeatSix-0.1.0-universal.dmg",
    "v0.1.1": "Seat-0.1.1-universal.dmg",
    "v0.1.2": "Seat-0.1.2-universal.dmg",
}


def installer_name(tag):
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError("Expected a stable Seat version tag")
    return UNIVERSAL_INSTALLERS.get(tag, f"Seat-{tag[1:]}-arm64.dmg")


@dataclass(frozen=True)
class Release:
    tag: str
    sha256: str

    def __post_init__(self):
        installer_name(self.tag)
        if not re.fullmatch(r"[0-9a-f]{64}", self.sha256):
            raise ValueError("Expected a SHA-256 digest")

    @property
    def filename(self):
        return installer_name(self.tag)

    @property
    def download(self):
        return f"{REPO}/releases/download/{self.tag}/{self.filename}"

    @property
    def notes(self):
        return f"{REPO}/releases/tag/{self.tag}"


def fetch(url):
    return subprocess.check_output(["curl", "-q", "-fsSL", "--proto", "=https", "--max-time", "180",
                                    "--retry", "2", url])


def latest_release(expected_tag):
    filename = installer_name(expected_tag)
    metadata = json.loads(fetch(LATEST))
    if metadata["draft"] is not False or metadata["prerelease"] is not False or metadata["tag_name"] != expected_tag:
        raise ValueError(f"Latest public release does not match {expected_tag}")
    # Construct public URLs ourselves. Never follow arbitrary links from the API response.
    assets = metadata["assets"]

    def asset(name):
        matches = [item for item in assets if item["name"] == name]
        if len(matches) != 1 or matches[0]["state"] != "uploaded":
            raise ValueError(f"Expected exactly one uploaded {name}")
        return matches[0]

    dmg = asset(filename)
    checksum = asset(filename + ".sha256")
    current = Release(expected_tag, dmg["digest"].removeprefix("sha256:"))
    if metadata["html_url"] != current.notes:
        raise ValueError("Unexpected release URL")
    for item, url in [(checksum, current.download + ".sha256"), (dmg, current.download)]:
        if item["browser_download_url"] != url:
            raise ValueError(f"Unexpected download URL for {item['name']}")
        body = fetch(url)
        if not body or len(body) != item["size"] or "sha256:" + hashlib.sha256(body).hexdigest() != item["digest"]:
            raise ValueError(f"GitHub size or digest mismatch for {item['name']}")
        if item is checksum and body != f"{current.sha256}  {filename}\n".encode():
            raise ValueError("Published checksum does not match the DMG")
    return current


def check_live(current):
    if latest_release(current.tag) != current:
        raise ValueError("Website release metadata differs from GitHub")
    for path in [*PAGES.values(), *ASSETS]:
        local = WEBSITE / path.lstrip("/")
        if path.endswith("/"):
            local /= "index.html"
        if fetch(SITE_ORIGIN + path) != local.read_bytes():
            raise ValueError(f"Deployed file differs from {local.relative_to(ROOT)}")
    if fetch(SITE_ORIGIN + mark_url()) != (WEBSITE / "assets/mark.png").read_bytes():
        raise ValueError("Deployed versioned icon differs from local artwork")
    for path in ("/", "/en/?ref=upgrade", "/assets/mark.png"):
        redirect = subprocess.check_output(
            ["curl", "-q", "-fsS", "--max-time", "30", "--retry", "2", "-o", "/dev/null",
             "-w", "%{http_code} %{redirect_url}", LEGACY_ORIGIN + path], text=True)
        if redirect != f"308 {SITE_ORIGIN}{path}":
            raise ValueError(f"Unexpected redirect for {LEGACY_ORIGIN}{path}: {redirect}")

# Key order matches the v0.1.4 Add Server menu and the native login screenshots.
# Each entry supplies the display name, account, connection, and playback notes.
SERVERS = {
    "emby": {
        "zh-CN": ("Emby", "服务器地址和这台服务器上的本地账号。可信局域网中常用 HTTP 8096。",
                  "在欢迎页选「Emby」，填写地址并登录。勾选电影或剧集库，点「添加媒体库」。",
                  "默认在 Mac 上播放原片。外出时带宽有限，可在详情页选「兼容播放」，需服务器支持并授予账号转码权限。"),
        "en": ("Emby", "Use the server address and a local Emby account. HTTP port 8096 is common on trusted local networks.",
               "Choose Emby on the welcome screen, enter the address and sign in. Select film or TV libraries and click Add Media Library (添加媒体库).",
               "Seat plays originals by default. On a slow network, choose Compatibility (兼容播放) on the details page if your server and account allow transcoding."),
    },
    "jellyfin": {
        "zh-CN": ("Jellyfin", "准备 Jellyfin 地址和账号。可信局域网中常用 HTTP 8096。使用反向代理时，保留地址里的路径。",
                  "在欢迎页选「Jellyfin」，粘贴完整地址，核对端口后登录并勾选媒体库。",
                  "支持本地原画和服务器转码。若「兼容播放」不可用，请检查服务器的转码能力和用户权限。"),
        "en": ("Jellyfin", "Use your Jellyfin address and account. HTTP port 8096 is common on trusted local networks. Keep the full path if you use a reverse proxy.",
               "Choose Jellyfin on the welcome screen, paste the address, check the port and sign in. Select your libraries.",
               "Play originals locally or use server transcoding. For Compatibility (兼容播放), check that the server can transcode and your user has permission."),
    },
    "plex": {
        "zh-CN": ("Plex", "使用 Plex 账号，或已有的服务器地址和 X-Plex-Token。手动连接常用端口 32400。",
                  "选择「Plex」，点「登录 Plex」。在浏览器授权后回到 Seat，选择可直连的服务器和地址。也可以选「手动输入令牌」。",
                  "支持单文件版本和可用的文字字幕。暂不支持多文件拼接、Plex Relay 中继或服务端转码。"),
        "en": ("Plex", "Use your Plex account or a server address and X-Plex-Token. Most manual connections use port 32400.",
               "Choose Plex, then Sign in (登录 Plex). Authorize in your browser and return to Seat to select a direct connection. You can also enter a token manually (手动输入令牌).",
               "Seat plays single-file versions with available text subtitles. Multipart versions, Plex Relay and server transcoding are unavailable."),
    },
    "fnos": {
        "zh-CN": ("飞牛私有云", "使用飞牛影视账号，先确认影视服务的端口。",
                  "选择「飞牛私有云」，填写影视服务地址。预填 HTTP 和端口 8005，路径留空。注意区分影视服务和 NAS 管理端口。",
                  "从所选片库读取进度。如果服务只返回单集进度，可以从剧集详情续播。暂不支持手动收藏或更改已看状态。"),
        "en": ("fnOS", "Use your fnOS media account and the media service port, which may differ from the NAS administration port.",
               "Choose fnOS (飞牛私有云). Seat starts with HTTP, port 8005 and a blank path. Check both against your media service before signing in.",
               "If progress is only available for individual episodes, resume from the series page. Manual favorites and watched status changes are unavailable."),
    },
    "zspace": {
        "zh-CN": ("极空间影视", "在极影视中设置媒体库账号，核对服务地址、端口和路径。",
                  "选择「极空间影视」。预填 HTTP、端口 8021 和路径 /emby，以设备显示的连接信息为准。",
                  "Seat 会展开服务返回的合集。进度同步取决于服务端，暂不支持手动收藏或更改已看状态。"),
        "en": ("ZSpace", "Set up a media library account in the ZSpace video app. Check the service address, port and path.",
               "Choose ZSpace (极空间影视). Seat suggests HTTP, port 8021 and path /emby. Use the values shown on your NAS.",
               "Seat opens collections returned by the server. Progress sync depends on the service. Manual favorites and watched status changes are unavailable."),
    },
    "ugreen": {
        "zh-CN": ("绿联云", "在绿联云「影视中心 → 设置 → 媒体服务器」中开启服务，创建媒体库账号。",
                  "选择「绿联云」，用媒体库账号登录。默认使用 HTTPS、端口 9443 和路径 /emby，具体以设备为准。",
                  "Seat 直接读取服务返回的原片地址。如果能浏览却无法播放，请确认这台 Mac 也能访问该地址。"),
        "en": ("UGREEN NAS", "In the UGREEN video app, open Settings → Media Server, enable the service and create a media library account.",
               "Choose UGREEN NAS (绿联云) and use the library account. Seat suggests HTTPS, port 9443 and path /emby. Check the values on your NAS.",
               "Seat uses the original file address returned by the service. If browsing works but playback fails, check that your Mac can reach that address."),
    },
    "kinoflow": {
        "zh-CN": ("KinoFlow", "从 KinoFlow 设置中复制官方 HTTPS 地址、用户名和 Token，确认网盘授权有效。",
                  "选择「KinoFlow」，粘贴完整地址并保留路径。仅支持 kinoflow.cn 及其子域的官方 HTTPS 服务。",
                  "播放时可跳转一次至受支持的网盘下载域名。多次跳转、其他下载域名和外部播放列表会被拒绝。"),
        "en": ("KinoFlow", "Copy the official HTTPS address, username and token from KinoFlow settings. Check your cloud drive authorization.",
               "Choose KinoFlow and paste the full address, including the path. Seat accepts official HTTPS services on kinoflow.cn or its subdomains.",
               "Playback allows one redirect to a supported cloud drive host. Additional redirects, other download hosts and external playlists are blocked."),
    },
    "compatible": {
        "zh-CN": ("Emby 兼容", "确认设备已启用 Emby 兼容接口，准备媒体库账号、服务端口和路径。",
                  "在欢迎页点「添加媒体服务器」，从「服务器类型」下拉菜单选择「Emby 兼容」，再填写连接信息。",
                  "「兼容」指连接接口。此类连接只播放服务返回的原片，不能切换到需要服务器转码的「兼容播放」。"),
        "en": ("Emby-compatible", "Enable the Emby-compatible interface on your device. Check the library account, port and path.",
               "Click Add Media Server (添加媒体服务器) on the welcome screen. Choose Emby-compatible (Emby 兼容) in the Server Type (服务器类型) menu.",
               "Here, “compatible” describes the server interface. Seat plays the original file only. The Compatibility playback mode requires server transcoding and is unavailable."),
    },
}

COPY = {
    "zh-CN": {
        "title": "Seat · 适用于 NAS 和媒体服务器的原生 Mac 播放器",
        "image_alt": "影院灯光下的一把深红色座椅。",
        "meta": "Seat 是一款免费开源的原生 macOS 播放器，支持 Emby、Jellyfin、Plex、飞牛私有云、极空间影视、绿联云和 KinoFlow。支持原画直放、画中画和本机 AI 字幕。",
        "skip": "跳至主要内容", "nav": "主导航", "language": "选择语言",
        "playback": "播放演示", "install": "安装指南",
        "kicker": "免费开源 · 原生 macOS 播放器", "h1": ("你的片库，", "你的影院。"),
        "lead": "用 Mac 直放 Emby、Jellyfin、Plex 里的原片，NAS 无需转码。",
        "download": "下载 Mac 版", "source": "查看源码",
        "compat": "macOS 14+ · Apple Silicon",
        "legacy_compat": "macOS 14 及以上 · Apple Silicon 与 Intel",
        "legacy_installer": "此版本支持 Apple Silicon 和 Intel Mac，需 macOS 14 或更高版本。v0.1.2 之后的新版本仅支持 Apple Silicon。",
        "screens": {
            "library": ("片库首页", "Seat 首页的《午夜回声》雨夜海报，下方是继续观看列表"),
            "detail": ("影片详情", "《蓝星彼岸》详情页已选中 1080p MKV 版本，可从上次的位置续播"),
            "series": ("剧集选集", "《林间来信》的分季列表与第 11 集续播入口"),
            "desert": ("播放界面", "夕阳下的沙漠与拱门，底部是 Seat 播放进度条和控制栏"),
        },
        "gallery": "Seat 实机截图 · 演示片库", "zoom": "放大截图", "full": "查看原图", "close": "关闭", "prev": "上一张", "next": "下一张",
        "short_download": "下载", "story": "从选片到开播",
        "scenes": (
            ("今晚，看点什么？", "打开「继续观看」，直接回到昨晚没看完的那一集。"),
            ("选好版本，接着上次看。", "对比清晰度、编码和文件大小。Seat 会记住每个版本的音轨和字幕。"),
            ("坐下来，享受电影。", "鼠标停下，控制栏自动隐去，画面留给电影。"),
        ),
        "demo_heading": "把播放器调成你喜欢的样子。",
        "privacy": "隐私与开源", "privacy_heading": "哪些数据留在 Mac 上？",
        "privacy_points": (
            ("字幕在本机处理", "AI 字幕默认关闭。开启后，语音识别和翻译都在这台 Mac 上完成。"),
            ("连接由你选择", "访问令牌和连接设置分开保存在本机。Seat 向你选择的服务器请求影片信息和原片，并向支持同步的服务器回写观看进度。"),
            ("错误记录由你分享", "本机只保留最近 7 天内最多 100 条脱敏错误记录。提交反馈时不会自动附上日志。"),
        ),
        "servers": "支持的服务器", "servers_nav": "服务器", "choose": "你的片库在哪里？",
        "choose_help": "选择正在用的服务，查看登录方法和播放限制。",
        "guide": "完整连接指南", "login": "查看登录界面", "login_alt": "添加媒体服务器窗口",
        "server_fields": ("需要准备", "如何连接", "播放与限制"),
        "server_groups": ("原片直放，也可由服务器转码", "仅支持原片直放"),
        "server_modes": ("本地原画 · 兼容播放", "仅本地原画"),
        "demos": "Seat v0.1.4 · 本地原画实拍", "demo_nav": "选择播放功能", "compare": "切换截图",
        "demo_copy": {
            "subtitles": ("AI 字幕", "读译文，也看原文。",
                          "选好文字字幕，按 ⇧⌘A 开启本机翻译。译文显示在画面上方，原字幕留在下方。",
                          "翻译需要 macOS 15 或更高版本，不支持直接翻译图片字幕。macOS 26 起还可从影片音轨生成字幕，无需麦克风。两项功能默认关闭，语音识别每次播放都需开启。可用语言取决于系统和语言包。"),
            "timeline": ("进度预览", "先预览，再跳转。",
                         "指针停在进度条上，就能看到那个时刻的缩略图。这里正播到第 2 秒，预览的是第 37 秒。",
                         "移开指针，影片照常播放。拖动时松手才跳转。在「设置 → 播放器界面」关闭画面预览后，仍会显示时间。"),
            "controls": ("控制栏", "常用按钮，自己排。",
                         "打开「更多播放选项 → 自定义控制栏」，拖动按钮调整顺序。这里把画中画放在倍速旁边，收起了音量和快进快退。",
                         "隐藏的操作仍能从「更多播放选项」找到。控制栏可以自动隐藏，也可以在「设置 → 播放器界面」调整等待时间。"),
            "pip": ("画中画", "换个窗口，接着看。",
                    "在播放窗口按 P，或从「更多播放选项」进入系统画中画。",
                    "点「返回播放窗口」，回到原来的播放位置。进入画中画前暂停了影片，返回时仍会保持暂停。"),
        },
        "frames": {
            "original": ("仅原字幕", "冰原画面下方显示英文原字幕"),
            "translated": ("双语字幕", "上方是 Seat 在本机翻译的“信号来自冰下。”，下方保留英文原字幕"),
            "play": ("默认布局", "默认控制栏，音量在左，播放与快进快退在中间"),
            "custom": ("自定义布局", "画中画按钮移到倍速旁，音量和快进快退已隐藏"),
            "timeline": ("进度预览", "播放器停在第 2 秒，进度条上方预览第 37 秒的沙漠画面"),
            "pip": ("画中画", "Seat 片库右上角悬浮着系统画中画窗口"),
        },
        "section": "从选片到片尾。", "intro": "观看体验",
        "features": [
            ("换台设备继续看", "如果服务器支持进度同步，在电视上看到一半的电影，回到 Mac 也能接着看。"),
            ("按剧集跳过片头和片尾", "为每部剧设置跳过的秒数。默认自动连播。标准 Emby 和 Jellyfin 原画播放时，还可在「设置 → 播放」开启「预加载下一集」，默认关闭。"),
            ("把喜欢的一帧存成 PNG", "本地原画播放时，从「更多播放选项」选择「存储当前画面…」。图片保留原字幕，不包含控制栏和 AI 字幕。"),
        ],
        "faq": "常见问题", "help": "在 GitHub 反馈问题",
        "questions": [
            ("Seat 自带影视内容吗？", "Seat 免费开源，需要连接你有权访问的媒体库。本站截图取自 Seat 的中文界面，使用离线演示片库。示例影片为虚构内容，不随应用提供。"),
            ("为什么连接不上服务器？", "请在 Mac 浏览器中打开同一地址，核对协议、端口和账号。仅在可信局域网使用 HTTP，外网请使用 HTTPS。通过局域网连接时，macOS 15 及以上还要在「系统设置 → 隐私与安全性 → 本地网络」中允许 Seat 访问。"),
            ("外出看原片卡顿怎么办？", "先确认可以从外网连接服务器。使用 Emby 或 Jellyfin 且有转码权限时，可以试试兼容播放。若仍然卡顿，请检查服务器负载和上行带宽。"),
            ("可以直接打开 SMB 或 WebDAV 文件夹吗？", "Seat 连接的是媒体服务器，不能直接挂载文件共享。请先在 NAS 上开启支持的影视服务，把影片加入媒体库。"),
            ("哪些功能需要本地原画播放？", "画中画、进度缩略图和 AI 字幕需要由 Mac 播放原片。若用的是服务器转码的 HLS 兼容播放，请先在详情页切回「本地原画」。"),
            ("如何检查更新？", "按 ⌘, 打开“设置 → 关于”，手动检查稳定版更新。发现新版本后，可前往 GitHub 下载。"),
            ("如何报告问题？", "播放或同步异常时，可在“错误日志”中查看本机记录。请附上 macOS 和 Seat 版本、Mac 芯片、服务器类型及复现步骤。提交前请移除私人片名、服务器地址、账号和访问令牌。"),
        ],
        "modes": "两种播放方式", "direct": "本地原画", "compatible": "兼容播放",
        "server": "媒体服务器", "mac": "你的 Mac", "original": "原片",
        "direct_heading": "原片直放，在 Mac 上解码",
        "direct_text": "即使 NAS 无法转码，内置的 libmpv 也能播放 MKV 中的 HEVC 视频和 AC-3 音频。",
        "compatible_heading": "让服务器转码",
        "compatible_text": "仅限支持转码的标准 Emby 或 Jellyfin 服务器。当前账号需有转码权限，Seat 会通过 HLS 播放转码后的影片。",
        "install_heading": "在 Mac 上开始使用",
        "steps": [
            ("下载安装包", "适用于搭载 Apple Silicon 芯片、运行 macOS 14 或更高版本的 Mac。"),
            ("拖进应用程序", "打开 DMG，把 Seat 拖入“应用程序”。推出磁盘映像，再从“应用程序”打开应用。"),
            ("连接你的片库", "在欢迎页选择服务器并登录。勾选电影或剧集库，点击「添加媒体库」。使用局域网时，macOS 15 及以上可能会提示允许访问本地网络。"),
        ],
        "first_open": "首次打开时，macOS 提示无法验证开发者？",
        "verify": "如何校验下载的安装包？", "checksum": "下载 SHA-256 校验文件",
        "verify_text": "将 DMG 和校验文件放入同一文件夹。在该文件夹打开终端，运行以下命令。结果应显示 OK，若校验失败，请勿打开安装包。",
        "digest": "DMG 的 SHA-256",
        "signing": "当前版本采用 ad-hoc 签名，未经 Apple 公证。请先确认安装包来自 Seat 的 GitHub 发布页，并按下方说明校验文件。确认来源可信且校验通过后，可在「系统设置 → 隐私与安全性」中对 Seat 选择「仍要打开」。",
        "apple": "Apple 首次打开说明", "apple_locale": "zh-cn",
        "footer": "项目链接", "release": "发行说明", "home": "Seat 首页",
    },
    "en": {
        "title": "Seat · A native Mac player for NAS and media servers",
        "image_alt": "A deep red seat under the cinema lights.",
        "meta": "Seat is a free, open-source Mac player for Emby, Jellyfin, Plex, fnOS, ZSpace, UGREEN NAS and KinoFlow. Play originals, watch in Picture in Picture and translate subtitles on your Mac.",
        "skip": "Skip to content", "nav": "Main navigation", "language": "Choose a language",
        "playback": "Player demo", "install": "Installation",
        "kicker": "Free &amp; open source · Native Mac player", "h1": ("Your library,", "your cinema."),
        "lead": "Play originals from Emby, Jellyfin and Plex without transcoding on your NAS.",
        "download": "Download for Mac", "source": "View source",
        "compat": "macOS 14+ · Apple Silicon",
        "legacy_compat": "macOS 14 or later · Apple Silicon and Intel",
        "legacy_installer": "This release runs on Apple Silicon and Intel Macs with macOS 14 or later. Releases after v0.1.2 support Apple Silicon only.",
        "screens": {
            "library": ("Library", "A neon-lit street on the Seat home screen above the Continue Watching shelf"),
            "detail": ("Film details", "Film details with the 1080p MKV selected and the resume button enabled"),
            "series": ("Episodes", "A season of a mystery series with a shortcut to resume episode 11"),
            "desert": ("Player", "Seat’s timeline and playback controls below a desert arch at sunset"),
        },
        "gallery": "Seat · Demo library · Chinese interface", "zoom": "Enlarge screenshot", "full": "Full size", "close": "Close", "prev": "Previous", "next": "Next",
        "short_download": "Download", "story": "From browsing to playback",
        "scenes": (
            ("What’s on tonight?", "Open Continue Watching to pick up the episode you left unfinished last night."),
            ("Pick a version and press resume.", "Compare resolution, codec and file size. Seat remembers your audio and subtitle choices for each version."),
            ("Settle in for the film.", "Let the pointer rest and the controls fade out of the picture."),
        ),
        "demo_heading": "Make the player your own.",
        "privacy": "Privacy &amp; open source", "privacy_heading": "What stays on your Mac?",
        "privacy_points": (
            ("On-device subtitles", "AI subtitles are off by default. When enabled, speech recognition and translation run on your Mac."),
            ("Your choice of server", "Seat stores access tokens separately from connection settings on your Mac. It requests film details and media from your chosen server and sends progress back when the server supports it."),
            ("Logs you choose to share", "Seat keeps up to 100 redacted errors from the last seven days on your Mac. It never attaches logs to feedback automatically."),
        ),
        "servers": "Server guide", "servers_nav": "Servers", "choose": "Where’s your library?",
        "choose_help": "Choose a service to see how to sign in and what you can play.",
        "guide": "Full connection guide (Chinese)", "login": "View sign-in screen", "login_alt": "Add Media Server window",
        "server_fields": ("What you need", "How to connect", "Playback and limits"),
        "server_groups": ("Direct Play and server transcoding", "Direct Play only"),
        "server_modes": ("Direct Play · Compatibility", "Direct Play only"),
        "demos": "Seat v0.1.4 · Direct Play", "demo_nav": "Choose a player feature", "compare": "Compare screenshots",
        "demo_copy": {
            "subtitles": ("AI subtitles", "Two languages, one screen.",
                          "Select a text subtitle track and press ⇧⌘A to translate it on your Mac. The translation appears above the original subtitles.",
                          "Translation requires macOS 15 or later and can’t read image subtitles. On macOS 26 or later, transcribe the film’s audio without a microphone. Both features are off by default. Turn on transcription for each session. Languages depend on macOS and installed packs."),
            "timeline": ("Previews", "Look ahead without skipping.",
                         "Hover over the timeline for a thumbnail. Here, you’re two seconds into the film, looking at the scene at 37 seconds.",
                         "Move away to keep watching. If you drag, Seat seeks only when you let go. You can keep just the time hint by turning off thumbnails in Settings → Player Interface."),
            "controls": ("Controls", "Put your favorites within reach.",
                         "Open More Playback Options → Customize Controls and drag the buttons into place. Here, Picture in Picture sits next to speed. Volume and skip buttons are hidden.",
                         "Hidden actions stay in More Playback Options. In Settings → Player Interface, adjust how long the controls stay visible or turn off auto-hide."),
            "pip": ("Picture in Picture", "Keep watching as you work.",
                    "Press P in the player or use More Playback Options to open the macOS Picture in Picture window.",
                    "Choose Return to Player (返回播放窗口) to pick up in the main window. If you paused the film, it stays paused."),
        },
        "frames": {
            "original": ("Original", "The original English subtitles at the bottom of the icy landscape"),
            "translated": ("Bilingual", "Seat’s on-device Chinese translation above the original English subtitle"),
            "play": ("Default layout", "Default playback controls with volume on the left and skip buttons in the center"),
            "custom": ("Custom layout", "Picture in Picture next to speed, with volume and skip buttons hidden"),
            "timeline": ("Preview", "At two seconds, the timeline shows a desert scene from the 37-second mark"),
            "pip": ("Picture in Picture", "The Seat library with the system Picture in Picture window in the corner"),
        },
        "section": "From the first frame to the credits.", "intro": "Watching with Seat",
        "features": [
            ("Switch screens", "Start a film on your TV and pick it up on your Mac when your server syncs watch progress."),
            ("Skip intros and credits by series", "Set how many seconds to skip per series. Autoplay is on by default. For Direct Play on standard Emby and Jellyfin servers, opt in to preloading the next episode in Settings → Playback."),
            ("Save a frame as a PNG", "During Direct Play, choose Save Current Frame (存储当前画面…) in More Playback Options. The image includes original subtitles and leaves out player controls and AI subtitles."),
        ],
        "faq": "FAQ", "help": "Report an issue on GitHub",
        "questions": [
            ("Does Seat include any films?", "Seat is a free, open-source player for libraries you have access to. Screenshots show Seat in Chinese with an offline demo library. The fictional titles aren’t included in the download."),
            ("Why can’t I connect to my server?", "Open the same address in a browser on your Mac. Check the port and account. Use HTTP only on trusted local networks and HTTPS for remote access. For local connections on macOS 15 or later, allow Seat in System Settings → Privacy & Security → Local Network."),
            ("What if playback stutters away from home?", "Check that your server is reachable remotely. On Emby or Jellyfin, try Compatibility mode if your account allows transcoding. Check the server load and upload speed if playback still stalls."),
            ("Can I open an SMB or WebDAV folder?", "Seat connects to media servers. To use a file share, first add its films to a supported media service on your NAS."),
            ("Which features require Direct Play?", "Picture in Picture, timeline thumbnails and AI subtitles need the original file on your Mac. If you’re watching a transcoded HLS stream, switch to Direct Play (本地原画) on the details page."),
            ("How do I check for updates?", "Press ⌘, and open About in Settings. Check for a stable update, then follow the link to GitHub to download it."),
            ("What should I include in a bug report?", "For playback or sync issues, check the local error log. Include your macOS and Seat versions, Mac chip, server type and steps to reproduce. Remove private titles, server addresses, account details and tokens before posting."),
        ],
        "modes": "Compare playback modes", "direct": "Direct Play", "compatible": "Compatibility",
        "server": "Media server", "mac": "Your Mac", "original": "Original file",
        "direct_heading": "Decode on your Mac",
        "direct_text": "The built-in libmpv engine plays MKV files with HEVC video and AC-3 audio, even on a NAS that cannot transcode.",
        "compatible_heading": "Transcode on the server",
        "compatible_text": "Only standard Emby and Jellyfin connections support this mode. Seat plays an HLS stream when the server supports transcoding and your account has permission.",
        "install_heading": "Get started on Mac",
        "steps": [
            ("Download the installer", "Use a Mac with Apple Silicon running macOS 14 or later."),
            ("Drag into Applications", "Open the DMG and drag Seat into Applications. Eject the disk image, then open the app from Applications."),
            ("Connect your library", "Choose a server and sign in. Select film or TV libraries, then click Add Media Library (添加媒体库). On macOS 15 or later, allow local network access if prompted."),
        ],
        "first_open": "What if macOS can’t verify the developer?",
        "verify": "How do I verify the installer?", "checksum": "Download the SHA-256 checksum",
        "verify_text": "Save the DMG and checksum file in the same folder. Open Terminal there and run the command below. Look for OK. If verification fails, don’t open the installer.",
        "digest": "DMG SHA-256",
        "signing": "This release is ad-hoc signed and has not been notarized by Apple. Check that the installer came from Seat’s GitHub releases and verify it using the steps below. If you trust the source and the checksum matches, choose Open Anyway for Seat in System Settings → Privacy & Security.",
        "apple": "Apple’s guide to opening apps", "apple_locale": "en-us",
        "footer": "Project links", "release": "Release notes", "home": "Seat home",
    },
}

ICON_PATHS = {
    "expand": '<path d="M4 10V4h6m4 0h6v6m0 4v6h-6m-4 0H4v-6"/>',
    "close": '<path d="m6 6 12 12M18 6 6 18"/>',
    "prev": '<path d="m15 5-7 7 7 7"/>',
    "next": '<path d="m9 5 7 7-7 7"/>',
    "download": '<path d="M12 3v11m-4-4 4 4 4-4M4.5 15v3.5A1.5 1.5 0 0 0 6 20h12a1.5 1.5 0 0 0 1.5-1.5V15"/>',
    "code": '<path d="m8 7-5 5 5 5m8-10 5 5-5 5m-3-14-2 18"/>',
    "server": '<rect x="3" y="3" width="18" height="7" rx="2"/><rect x="3" y="14" width="18" height="7" rx="2"/><path d="M6.5 6.5h.1m-.1 11h.1"/>',
    "screen": '<rect x="2.5" y="3.5" width="19" height="14" rx="2"/><path d="M12 17.5V21m-4 0h8"/>',
}


def icon(name):
    return (f'<svg class="icon icon-{name}" aria-hidden="true" focusable="false" width="24" height="24" '
            f'viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.65" '
            f'stroke-linecap="round" stroke-linejoin="round">{ICON_PATHS[name]}</svg>')


def mark_url():
    digest = hashlib.sha256((WEBSITE / "assets/mark.png").read_bytes()).hexdigest()
    return f"/assets/mark.png?v={digest[:12]}"


# Historical downloads predate the expanded server list and player controls.
PRE_014 = {
    "zh-CN": {
        "title": "Seat · 适用于 Emby 和 Jellyfin 的 Mac 播放器",
        "lead": "用 Seat 连接 Emby 或 Jellyfin，在 Mac 上直接播放 NAS 里的原片。无需服务器转码，换台设备也能接着看。",
        "meta": "Seat 是一款开源的原生 macOS 播放器。连接你的 Emby 或 Jellyfin 片库，在 Mac 上直接解码原片、切换字幕并同步观看进度。",
        "features": [
            ("选好版本，原画播放", "在详情页对比清晰度和格式，选好版本后由 Mac 解码。"),
            ("换台设备，接着看", "观看进度同步回媒体服务器。在电视上看到一半，打开 Mac 就能从上次停下的地方继续。"),
            ("连续追剧，跳过片头", "在播放窗口直接选集，设置片头和片尾的跳过时间。Seat 还会在这台 Mac 上记住各版本的音轨和字幕选择。"),
        ],
        "feedback": ("如何报告问题？", "请附上系统和应用版本以及复现步骤，并移除私人信息。"),
        "connect": ("连接你的片库", "点击“添加服务器”，选择 Emby 或 Jellyfin，输入地址并登录，再勾选媒体库。使用局域网时，请允许本地网络访问。"),
    },
    "en": {
        "title": "Seat · A Mac player for Emby and Jellyfin",
        "lead": "Play original files from Emby or Jellyfin right on your Mac. Your NAS can skip transcoding, and your watch progress follows you across devices.",
        "meta": "Seat is an open-source native macOS player for Emby and Jellyfin. Play original files on your Mac, choose audio tracks and subtitles, and sync your progress.",
        "features": [
            ("Choose the original", "Compare resolutions and file formats on the details page. Pick a version and Seat decodes it on your Mac."),
            ("Switch screens and keep watching", "Seat syncs progress with your server. Stop halfway through a film on your TV and pick it up on your Mac."),
            ("Skip the intro", "Choose episodes in the player and set how much of the intro and credits to skip. This Mac remembers audio and subtitle choices for each version."),
        ],
        "feedback": ("How do I report an issue?", "Include your macOS and Seat versions and steps to reproduce. Remove private information."),
        "connect": ("Connect your library", "Use the + button in the sidebar to add your Emby or Jellyfin server. Enter its address, sign in, and select your libraries. Allow local network access if prompted."),
    },
}


def server_picker(language, current, t):
    groups, cards = [], []
    for label, mode, keys in zip(t["server_groups"], t["server_modes"], SERVER_GROUPS, strict=True):
        choices = []
        for key in keys:
            name, *notes = SERVERS[key][language]
            choices.append(f'<a href="#connect-{key}" data-server="{key}" aria-controls="connect-{key}">{name}</a>')
            fields = "".join(f'<div><dt>{heading}</dt><dd>{escape(text)}</dd></div>'
                             for heading, text in zip(t["server_fields"], notes, strict=True))
            cards.append(f'''<article class="connection" id="connect-{key}" aria-labelledby="server-{key}">
            <h3 id="server-{key}">{name}<span>{mode}</span></h3>
            <dl>{fields}</dl>
            <a class="login-shot" data-alt="{name} · {t["login_alt"]}" data-label="{name}" href="/assets/login-{key}.webp">{icon('expand')}{t["login"]}</a>
          </article>''')
        groups.append(f'<div><dt>{label}</dt><dd>{"".join(choices)}</dd></div>')
    return f'''<section class="servers" id="servers" aria-labelledby="servers-heading">
      <div class="wrap section-grid">
        <div>
          <p class="eyebrow">{t["servers_nav"]}</p>
          <h2 id="servers-heading">{t["choose"]}</h2>
          <p class="hint">{t["choose_help"]}</p>
          <dl class="server-groups">{"".join(groups)}</dl>
          <p class="guide"><a href="{REPO}/blob/{current.tag}/docs/media-servers.md">{t["guide"]} ↗</a></p>
        </div>
        <div class="server-info connections" aria-live="polite">
          {"".join(cards)}
        </div>
      </div>
    </section>'''


def story_section(t):
    scenes = []
    for number, (key, (title, body)) in enumerate(zip(("series", "detail", "desert"), t["scenes"], strict=True), 1):
        label, alt = t["screens"][key]
        width, height = SCREENS[key]
        url = f"/assets/{key}.webp"
        scenes.append(f'''<div class="scene">
          <div class="scene-copy" id="scene-{key}">
            <p class="eyebrow">0{number} &nbsp; {label}</p>
            <h2>{escape(title)}</h2>
            <p>{escape(body)}</p>
          </div>
          <a class="still" href="{url}" data-label="{label}" aria-label="{t['zoom']} · {label}">
            <span class="scene-frame"><img src="{url}" width="{width}" height="{height}" loading="lazy" decoding="async" alt="{escape(alt)}"></span>
          </a>
        </div>''')
    return f'''<section class="story" id="story" aria-label="{t['story']}">
      <div class="wrap scenes">{"".join(scenes)}</div>
    </section>'''


def privacy_section(t, source):
    items = "".join(f'<div><dt>{escape(label)}</dt><dd>{escape(body)}</dd></div>'
                    for label, body in t["privacy_points"])
    return f'''<section class="privacy" id="privacy" aria-labelledby="privacy-heading">
      <div class="wrap section-grid">
        <div>
          <p class="eyebrow">{t["privacy"]}</p>
          <h2 id="privacy-heading">{t["privacy_heading"]}</h2>
          {source}
        </div>
        <dl class="features">{items}</dl>
      </div>
    </section>'''


def player_demos(t):
    choices, examples = [], []
    for key, frames in DEMOS.items():
        label, heading, summary, note = t["demo_copy"][key]
        active = frames[-1]
        alt = escape(t["frames"][active][1])
        width, height = FRAME_SIZES[active]
        choices.append(f'<a href="#demo-{key}" data-demo="{key}" aria-controls="demo-{key}">'
                       f'<span class="closeup"><img src="/assets/{active}.webp" width="{width}" height="{height}" '
                       f'alt="" loading="lazy" decoding="async"></span><span>{label}</span></a>')
        variants = ""
        if len(frames) > 1:
            links = []
            for name in frames:
                caption, description = t["frames"][name]
                links.append(f'<a href="/assets/{name}.webp" data-frame="{name}" '
                             f'data-alt="{escape(description)}" aria-current="{str(name == active).lower()}">{caption}</a>')
            variants = f'\n              <figcaption aria-label="{t["compare"]}">{"".join(links)}</figcaption>'
        examples.append(f'''<article class="demo" id="demo-{key}" aria-labelledby="demo-title-{key}">
            <figure>
              <a class="demo-shot" href="/assets/{active}.webp" aria-label="{t["zoom"]} · {label}" data-label="{label}">
                <img src="/assets/{active}.webp" width="{width}" height="{height}" alt="{alt}" loading="lazy" decoding="async">
                <span class="expand">{icon('expand')}</span>
              </a>{variants}
            </figure>
            <div class="demo-copy">
              <h3 id="demo-title-{key}">{escape(heading)}</h3>
              <p>{escape(summary)}</p><p>{escape(note)}</p>
            </div>
          </article>''')
    return f'''<section class="playback" id="playback" aria-labelledby="playback-heading">
      <div class="wrap">
        <div class="demo-heading">
          <p class="eyebrow">{t["demos"]}</p>
          <h2 id="playback-heading">{t["demo_heading"]}</h2>
          <nav class="demo-nav" aria-label="{t["demo_nav"]}">{"".join(choices)}</nav>
        </div>
        <div class="examples" aria-live="polite">
          {"".join(examples)}
        </div>
      </div>
    </section>'''


def page(language, current, mark):
    t = COPY[language]
    legacy = current.tag in UNIVERSAL_INSTALLERS
    historical = legacy or current.tag == "v0.1.3"
    source = f'<a href="{REPO}/tree/{current.tag}">{t["source"]}</a>'
    if historical:
        prior = PRE_014[language]
        t = {**t, **prior, "steps": [*t["steps"][:2], prior["connect"]],
             "questions": [*t["questions"][:3], prior["feedback"]]}
        servers = demos = server_nav = footer_download = story = privacy = dock = ""
        secondary = f'<a class="button button-secondary" href="{REPO}/tree/{current.tag}">{icon("code")}{t["source"]}</a>'
        source = ""
    else:
        servers = server_picker(language, current, t)
        demos = player_demos(t)
        story = story_section(t)
        privacy = privacy_section(t, source)
        dock = (f'<a class="dock" href="{current.download}" aria-label="{t["download"]}" hidden>'
                f'{icon("download")}{t["short_download"]}</a>')
        server_nav = f'<a href="#servers">{t["servers_nav"]}</a>'
        secondary = f'<a class="button button-secondary" href="#servers">{icon("server")}{t["servers"]}</a>'
        footer_download = f'<a class="button button-primary" href="{current.download}">{icon("download")}{t["download"]}</a>'
    modes_id = "playback" if historical else "modes"
    compatibility = t["legacy_compat" if legacy else "compat"]
    home = PAGES[language]
    features = "\n".join(f'<div><dt>{escape(name)}</dt><dd>{escape(body)}</dd></div>'
                         for name, body in t["features"])
    screens = []
    for index, (name, (width, height)) in enumerate(SCREENS.items()):
        label, alt = t["screens"][name]
        url = f"/assets/{name}.webp"
        screens.append(f'<a class="screen-link" href="{url}" data-width="{width}" data-height="{height}" '
                       f'data-alt="{escape(alt)}" aria-current="{str(index == 0).lower()}">{label}</a>')
    gallery_links = "\n            ".join(screens)
    faq = "\n".join(f"<details><summary>{escape(title)}</summary><p>{escape(body)}</p></details>"
                     for title, body in t["questions"])
    steps = []
    for index, (name, body) in enumerate(t["steps"]):
        title = escape(name)
        if index == 0:
            title = f'<a href="{current.download}">{title}</a>'
            if legacy:
                body = t["legacy_installer"]
        steps.append(f'<li><h3>{title}</h3><p>{escape(body)}</p></li>')
    steps_html = "\n".join(steps)
    languages = "\n".join(
        f'<a lang="{code}" hreflang="{code}" href="{url}"'
        + (' aria-current="page"' if code == language else '')
        + f' aria-label="{label}">{text}</a>'
        for code, url, label, text in [("zh-CN", "/", "简体中文", "中文"), ("en", "/en/", "English", "EN")]
    )
    brand = f'<a class="brand" href="{home}" aria-label="{t["home"]}"><img src="{mark}" width="40" height="40" alt=""><span>Seat</span></a>'

    def panel(mode, stream):
        return f'''<section class="mode-panel panel-{mode}" id="panel-{mode}" aria-labelledby="heading-{mode}">
              <div class="signal-flow">
                <div class="signal-node">{icon('server')}<strong>{t["server"]}</strong></div>
                <div class="signal-link"><span>{stream}</span></div>
                <div class="signal-node">{icon('screen')}<strong>{t["mac"]}</strong></div>
              </div>
              <h3 id="heading-{mode}">{t[mode + "_heading"]}</h3><p>{t[mode + "_text"]}</p>
            </section>'''

    return f'''<!doctype html>
<html lang="{language}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="theme-color" content="#100e0e">
  <title>{escape(t["title"])}</title>
  <meta name="description" content="{escape(t["meta"])}">
  <meta property="og:title" content="{escape(t["title"])}">
  <meta property="og:description" content="{escape(t["meta"])}">
  <meta property="og:url" content="{SITE_ORIGIN}{home}">
  <meta property="og:image" content="{SITE_ORIGIN}/assets/cinema.webp">
  <meta property="og:image:alt" content="{escape(t["image_alt"])}">
  <meta property="og:type" content="website">
  <meta property="og:locale" content="{'zh_CN' if language == 'zh-CN' else 'en_US'}">
  <link rel="canonical" href="{SITE_ORIGIN}{home}">
  <link rel="alternate" hreflang="zh-CN" href="{SITE_ORIGIN}/">
  <link rel="alternate" hreflang="en" href="{SITE_ORIGIN}/en/">
  <link rel="alternate" hreflang="x-default" href="{SITE_ORIGIN}/">
  <link rel="icon" href="{mark}" type="image/png">
  <link rel="stylesheet" href="/assets/site.css">
  <script defer src="/assets/site.js"></script>
</head>
<body>
  <a class="skip-link" href="#main">{t["skip"]}</a>
  <header class="site-header">
    <div class="wrap header-inner">
      {brand}
      <nav class="main-nav" aria-label="{t["nav"]}">
        {server_nav}
        <a href="#playback">{t["playback"]}</a>
        <a href="#install">{t["install"]}</a>
        <a href="#faq">{t["faq"]}</a>
        <a href="{REPO}">GitHub</a>
      </nav>
      {dock}
      <nav class="language-switch" aria-label="{t["language"]}">
        {languages}
      </nav>
    </div>
  </header>
  <main id="main">
    <section class="hero" id="home" aria-labelledby="page-title">
      <picture class="hero-media"><img src="/assets/cinema.webp" alt=""></picture>
      <div class="wrap hero-layout">
        <div class="hero-content">
          <p class="eyebrow">{t["kicker"]}</p>
          <h1 id="page-title">{t["h1"][0]}<br><em>{t["h1"][1]}</em></h1>
          <p class="hero-lead">{t["lead"]}</p>
          <div class="hero-actions">
            <a class="button button-primary" href="{current.download}">{icon("download")}{t["download"]}</a>
            {secondary}
          </div>
          <p class="compatibility"><a href="{current.notes}">{current.tag}</a> · {compatibility}</p>
        </div>
        <figure class="gallery" aria-label="{t["gallery"]}">
          <a class="screen" href="/assets/library.webp" aria-label="{t["zoom"]}">
            <img src="/assets/library.webp" width="{SCREENS['library'][0]}" height="{SCREENS['library'][1]}" alt="{escape(t['screens']['library'][1])}" fetchpriority="high">
            <span class="expand">{icon("expand")}</span>
          </a>
          <figcaption>\n            {gallery_links}\n          </figcaption>
        </figure>
      </div>
    </section>
    {story}
    {servers}
    {demos}
    <section class="modes" id="{modes_id}" aria-labelledby="modes-heading">
      <div class="wrap section-grid">
        <div class="section-copy">
          <p class="eyebrow">{t["intro"]}</p>
          <h2 id="modes-heading">{t["section"]}</h2>
          <dl class="features">{features}</dl>
        </div>
        <div class="server-info">
          <h3>{t["modes"]}</h3>
          <fieldset class="mode-switch">
            <legend class="sr-only">{t["modes"]}</legend>
            <input class="sr-only" type="radio" id="direct" name="mode" checked aria-controls="panel-direct">
            <input class="sr-only" type="radio" id="compatible" name="mode" aria-controls="panel-compatible">
            <div class="mode-tabs"><label for="direct">{t["direct"]}</label><label for="compatible">{t["compatible"]}</label></div>
            <div class="mode-panels">
              {panel("direct", t["original"])}
              {panel("compatible", "HLS")}
            </div>
          </fieldset>
        </div>
      </div>
    </section>
    {privacy}
    <section class="install" id="install" aria-labelledby="install-heading">
      <div class="wrap">
        <h2 id="install-heading">{t["install_heading"]}</h2>
        <ol class="install-steps">{steps_html}</ol>
        <div class="install-help">
          <details>
            <summary>{t["first_open"]}</summary>
            <div>
              <p>{escape(t["signing"])}</p>
              <a href="https://support.apple.com/{t["apple_locale"]}/102445">{t["apple"]}</a>
            </div>
          </details>
          <details>
            <summary>{t["verify"]}</summary>
            <div>
              <a href="{current.download}.sha256">{t["checksum"]}</a>
              <p>{t["verify_text"]}</p>
              <pre><code>shasum -a 256 -c {current.filename}.sha256</code></pre>
              <p>{t["digest"]}<br><code class="digest">{current.sha256}</code></p>
            </div>
          </details>
        </div>
      </div>
    </section>
    <section id="faq" class="faq wrap" aria-labelledby="faq-heading">
      <div><h2 id="faq-heading">{t["faq"]}</h2><a href="{REPO}/issues">{t["help"]} ↗</a></div>
      <div>{faq}</div>
    </section>
  </main>
  <dialog class="viewer" aria-label="{t["gallery"]}">
    <header><span data-demo-title="{t["demos"]}">{t["gallery"]}</span><button class="close" aria-label="{t["close"]}">{icon("close")}</button></header>
    <a href="/assets/library.webp" target="_blank" rel="noopener" aria-label="{t["full"]}"><img src="/assets/library.webp" alt=""><span>{t["full"]} ↗</span></a>
    <div>
      <button class="prev" aria-label="{t["prev"]}">{icon("prev")}</button>
      <span aria-live="polite"></span>
      <button class="next" aria-label="{t["next"]}">{icon("next")}</button>
    </div>
  </dialog>
  <footer class="site-footer">
    <div class="wrap footer-inner">
      {brand}
      <nav class="footer-links" aria-label="{t["footer"]}">
        <a href="{REPO}/blob/{current.tag}/LICENSE">GPL-3.0-or-later</a>
        <a href="{REPO}">GitHub</a>
        {source}
        <a href="{current.notes}">{t["release"]}</a>
      </nav>
      {footer_download}
    </div>
  </footer>
</body>
</html>
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="report stale pages offline without writing files")
    mode.add_argument("--update-release", metavar="TAG", help="verify the latest GitHub release and refresh the snapshot and pages")
    mode.add_argument("--check-live", action="store_true", help="compare GitHub, local files and production without writing files")
    args = parser.parse_args()
    # Resolve the shared artwork before changing the verified release snapshot.
    mark = mark_url()
    if args.update_release is not None:
        current = latest_release(args.update_release)
        SNAPSHOT.write_text(json.dumps(asdict(current), indent=2) + "\n", encoding="utf-8")
    else:
        current = Release(**json.loads(SNAPSHOT.read_text(encoding="utf-8")))
    stale = []
    outputs = {WEBSITE / url.lstrip("/") / "index.html": page(code, current, mark)
               for code, url in PAGES.items()}
    routes = "".join(f"  <url><loc>{SITE_ORIGIN}{route}</loc></url>\n" for route in PAGES.values())
    outputs.update({
        WEBSITE / "robots.txt": f"User-agent: *\nAllow: /\nSitemap: {SITE_ORIGIN}/sitemap.xml\n",
        WEBSITE / "sitemap.xml": ('<?xml version="1.0" encoding="UTF-8"?>\n'
                                   '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
                                   + routes + '</urlset>\n'),
    })
    for path, content in outputs.items():
        if args.check or args.check_live:
            if not path.is_file() or path.read_bytes() != content.encode("utf-8"):
                stale.append(path.relative_to(ROOT))
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
    if stale:
        print("Regenerate: " + ", ".join(map(str, stale)), file=sys.stderr)
        return 1
    if args.check_live:
        check_live(current)
    if args.check_live or args.update_release:
        print(f"Verified {current.tag}  {current.filename}  {current.sha256}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.CalledProcessError, ValueError, AttributeError, KeyError, TypeError) as error:
        sys.exit(f"Website verification failed: {error}")
