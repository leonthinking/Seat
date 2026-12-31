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

## 公开 PR 合并前

公开改动在功能分支提交，通过 PR 进入 `main`。同一任务更新原 PR，禁止直接推送主分支。普通分支推送不重复触发托管构建。手动运行 `macOS` 可提前检查构建，但不能取得 PR 的合并资格。

托管 Mac 在同一台 Apple Silicon 机器上使用两个独立目录。先构建系统播放器并验证协商和设置窗口，再安装 mpv/ffmpeg，执行服务接口、播放、Python 和集成入口测试。草稿 PR 可先跑托管检查。转为正式 PR 时，按 [GitHub 为 PR 生成的合并提交](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#pull_request) 检查真机回归。[合并队列](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#merge_group)使用队列生成的新候选。

1. 从 `physical-mac` 日志核对候选引用和完整 SHA。仓库所有者审查代码后，在独立、干净的公开仓库检出该引用。例如 PR 123 可用 `git fetch origin refs/pull/123/merge` 和 `git checkout --detach FETCH_HEAD`。确认 `git rev-parse HEAD` 与日志一致，再执行下方真机命令。功能分支末次提交不能替代合并候选。
2. PR 和队列使用目标分支版本的核验脚本，只读核对当前候选上的所有者报告。工作流不会自动在个人 Mac 上执行 PR 代码。报告晚于等待时限时，确认 SHA 未变后重跑失败的核验及依赖任务。
3. 目标分支的[规则集](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets)要求经 PR 合并、基线为最新，并将下列检查限定为 GitHub Actions 提供。仅当四项都成功且候选未变化时合并。合并后核对主分支实际提交和检查结果。

| 必需检查 | 验证内容 |
| --- | --- |
| `hosted-regression` | 两个托管阶段都通过 |
| `system-player` | 沿用已有检查名，转发托管结果，无需第二台 Mac |
| `physical-mac` | 当前合并候选的完整真机报告通过核验 |
| `pr-full-regression` | 仅正式 PR 和队列可产生该结果，逐一核对前三项。失败、取消、跳过或缺失均不通过 |

## 合并后复用完整回归

普通合并会生成新的提交 SHA。先看主线的 [Main regression](../.github/workflows/main.yml) 摘要，避免立即启动第二轮真机测试。首次推送到 `main` 时，`merge-evidence` 只读核对以下证据。

- GitHub 记录的[已合并 PR](https://docs.github.com/en/rest/commits/commits#list-pull-requests-associated-with-a-commit) 对应本次主线提交。候选和主线的 Git 根目录树相同，两个父提交按顺序都是合并前的主线和该 PR 的分支末次提交。
- 该分支提交最新的 PR 工作流在合并前通过了全部四项检查。从同一轮工作流的[真机核验步骤](https://docs.github.com/en/rest/actions/workflow-jobs#list-jobs-for-a-workflow-run)读取当时的 PR 引用和合并候选 SHA。只重跑失败作业时，同一次工作流保留的成功结果仍有效。
- 候选上最新的仓库所有者报告通过，包含完整日志摘要，且核验后没有被新报告替代。主线新提交没有独立的真机报告。

摘要显示 `Reused PR` 时，记录来源 PR、工作流、候选和主线 SHA、文件树及原始日志摘要。此时无需重新构建托管版本或再跑真机与发行 SDK，主线上不会复制一份所有者状态。合并后只认工作流的实际核验结果，不能将未执行的作业记为新一轮通过。

摘要显示 `Full regression required` 时，工作流会调用原有完整检查。压缩合并、变基、证据不足和主动重跑全部作业都会走这条路径。按下方命令为主线实际 SHA 提供真机报告。PR、合并队列、手动运行和发行标签均不使用这项合并后复用。

## 真机回归与发布到 GitHub

由仓库所有者在有硬件加速和图形桌面的 Apple Silicon Mac 上，对已审查的公开候选提交运行以下命令。它会在独立目录检出同一提交并执行完整的 `./scripts/test.sh`，再用已校验的发行 SDK 单独构建并运行播放回归，检查实际加载的 libmpv、起播与稳定帧率、定位和换轨静音。两轮通过后将日志的 SHA-256 写入该提交的 GitHub 状态。保留本机日志用于复核。

```sh
python3 scripts/mac-regression.py report leonthinking/Seat "$(git rev-parse HEAD)" > /tmp/seat-mac-regression.log
shasum -a 256 /tmp/seat-mac-regression.log
```

保留命令重定向生成的原始标准输出，勿合入标准错误或改换行。日志中的 `SEAT_FULL_V1` 记录候选 SHA 及本次系统启动、工具链和运行配置的摘要，`SEAT_RELEASE_SDK_BEGIN_V1` 分隔发行 SDK 复验。缺少环境摘要时仍执行全部测试，结果只用于该提交的原有核验。GitHub 状态只包含整份日志的 SHA-256，原始日志留在本机。

等主线检查通过后再准备发行。发行标签和发布前的最终检查仍要求标签所指提交本身的所有者真机报告。若主线仅复用了 PR 证据，发版前先对该提交运行以上命令。已有同一 SHA 的有效真机报告可以直接使用。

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
