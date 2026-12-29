# 发布 Seat

v0.1.2 之后的版本仅支持 Apple Silicon（arm64），最低系统版本为 macOS 14。新安装包 `Seat-版本-arm64.dmg` 包含内置 libmpv 的应用和 Applications 快捷方式。每个版本同时发布解码依赖的对应源码，应用源码可从同一标签获取。已发布的 v0.1.0 至 v0.1.2 保留原有的 Universal 安装包、校验文件和版本标签，其中 v0.1.0 使用 `SeatSix-` 前缀。

## 本地制作安装包

在装有 Xcode 26 或更新版本及 Python 3.10 或更新版本的 Apple Silicon Mac 上执行以下命令。首次打包需要网络以获取锁定的依赖。脚本校验输入，构建完整应用并验签，然后创建只读映像、解码依赖源码包以及各自的 SHA-256 校验文件。

```sh
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' scripts/Info.plist)
./scripts/package-release.sh "v$version"
(
  cd "build/releases/v$version"
  shasum -a 256 -c "Seat-$version-arm64.dmg.sha256" "Seat-$version-decoder-sources.tar.gz.sha256"
)
```

从 SeatSix 升级时先按 ⌘Q 完全退出旧版。再从 DMG 把 Seat 拖到“应用程序”，推出映像，然后打开安装的副本。从 SeatSix 升级时，确认新应用已正常启动，再移除旧应用副本。运行 `python3 scripts/test-release-decoder.py /Applications/Seat.app` 可用合成的 10 位 HEVC/AC-3 样片验证本机架构的包内解码、音频推进和定位。发布前也应在原生窗口验证首次启动、添加服务器和播放。版本号取自 `scripts/Info.plist` 中的 `CFBundleShortVersionString`。发布新版本时同时递增 `CFBundleVersion`，再执行 `python3 scripts/sync-version.py` 同步客户端和探针版本。

## 发布到 GitHub

由仓库所有者在有硬件加速和图形桌面的 Apple Silicon Mac 上，对已推送至公开仓库的候选提交运行以下命令。它会在独立目录检出同一提交并执行完整的 `./scripts/test.sh`，再用已校验的发行 SDK 单独构建并运行播放回归，检查实际加载的 libmpv、起播与稳定帧率、定位和换轨静音。两轮通过后将日志的 SHA-256 写入该提交的 GitHub 状态。保留本机日志用于复核。

```sh
python3 scripts/mac-regression.py report leonthinking/Seat "$(git rev-parse HEAD)" > /tmp/seat-mac-regression.log
shasum -a 256 /tmp/seat-mac-regression.log
```

托管 Mac 在同一个 Apple Silicon runner 中先运行系统播放器构建、协商与设置窗口回归，再检出同一提交到独立目录，安装 mpv/ffmpeg，执行服务接口、应用逻辑、Python 与集成测试。两套目录隔离 SwiftPM、打包和运行时输出；两个阶段中的任一个失败都不能通过整个工作流。保留旧的 `system-player` 检查名称作为依赖 `hosted-regression` 的汇总门禁，它不是第二次 Mac 构建。

完整托管回归的触发点如下：

| 事件 | 托管回归 | 真机状态核对 |
| --- | --- | --- |
| 普通分支 push（无 PR） | 不自动执行；可在 Actions 手动运行 `macOS` 工作流 | 否 |
| PR 创建、重新打开或更新提交 | 一次 | 否 |
| 主分支 push | 一次 | 是 |
| `v*` 发行标签 push | 由 GitHub Release 调用同一 CI，避免另外触发一份相同 CI | 是 |
| 手动运行 `macOS` 工作流 | 一次 | 否（不能替代真机门禁） |

普通分支没有自动 CI 不代表已通过测试；合并前应以当前 PR 提交的完整 CI 成功为准，而不是等待被取消的重复分支 push 工作流。等主分支所有任务通过后，再为该提交创建版本标签。只有标签指向同一个提交时才可复用真机结果。

在公开源码仓库为通过测试的提交推送匹配的 `vX.Y.Z` 标签。GitHub Actions 在 Apple Silicon Mac 上从标签构建并挂载 DMG，复制应用后推出映像，启动安装的应用验证主窗口，并解码样片。验收通过后，工作流创建草稿，上传安装包、解码源码及两份校验文件，重新下载比对内容，再确认远端标签仍指向实际构建的提交后公开。上传中断时可重新运行工作流，继续同一提交创建的草稿。默认发布流程使用 ad-hoc 签名，下载页面会说明首次打开方式。

从含本机开发资料的旧仓库迁移时，在旧仓库运行 `python3 scripts/export-public-source.py /path/to/new/Seat`。目标目录必须尚未存在。该命令按清单从已提交的快照导出公开文件，并保留可执行权限。在新目录建立独立 Git 历史，以此为公开仓库的起点。常规贡献直接在公开仓库内提交。

## 本地开发时的快速检查

完整验收仍使用 `./scripts/test.sh`（无参数），发布与真机报告不使用缩减范围。仅在开发时，可明确选择基于 Git 差异的快速检查：

```sh
./scripts/test.sh --changed --plan
./scripts/test.sh --changed
./scripts/test.sh --changed --base main --plan
```

比较基线默认是 HEAD，包含暂存、工作区和未跟踪的改动；忽略规则不会隐藏其他潜在输入（仅排除明确根目录下的安全构建产物，以及普通非可执行的 .pyc/.pyo Python 缓存或 .DS_Store 文件；缓存目录内的其他文件仍视为潜在输入）。只有已列入公开清单的、已有的 README、Markdown 文档、文档截图和网站静态内容的普通修改，才执行完整 Python 与集成入口测试（不执行原生 Swift/UI，仍需对应的 macOS 依赖）。其他情况，包括原生代码、测试或脚本、网站部署配置、新增/删除/重命名、未知路径、无法确认或无改动，均回到完整入口；不存在的基线或执行失败返回错误。 `--plan` 只是计划，不代表测试通过。网站视觉交互仍需在本地静态站点上运行对应浏览器验收，不能用 Python 检查取代。

## Developer ID 签名和 Apple 公证

持有 Developer ID Application 证书的维护者可从同一标签在 Mac 上制作公证版。私钥保存在签名机器的钥匙串内。先通过 `xcrun notarytool store-credentials` 在钥匙串创建公证配置，再执行以下命令。

```sh
export SEATSIX_DEVELOPER_ID='证书的 40 位 SHA-1 指纹'
export SEATSIX_NOTARY_PROFILE='钥匙串中的公证配置名称'
./scripts/package-release.sh
```

脚本将 app 与 DMG 提交 Apple 公证，附加并验证公证票据后计算校验值。发布公证版时，在推送对应标签前关闭默认的 GitHub Release 工作流；将上述四份产物上传到该标签的 Release，并在发布说明中注明公证状态。更新和卸载均可通过 Finder 完成。替换应用会沿用现有连接与本机数据。
