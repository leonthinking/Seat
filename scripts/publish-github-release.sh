#!/bin/bash
# Run from the checked-out, tested commit. Keep incomplete asset uploads in a draft.
set -euo pipefail
tag=${1:?expected tag}
commit=${2:?expected build commit}
assets=${3:?expected asset directory}
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$commit" =~ ^[0-9a-f]{40}$ ]] || exit 2
name="Seat-${tag#v}-arm64.dmg"
source_name="Seat-${tag#v}-decoder-sources.tar.gz"
validator="$(dirname "$0")/publish-release.py"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

check_tag() {
  git fetch -q --no-tags origin "refs/tags/$tag"
  if [[ "$(git rev-parse 'FETCH_HEAD^{commit}')" != "$commit" ]]; then
    echo "Remote tag $tag no longer identifies the tested build." >&2
    exit 1
  fi
}
python3 "$validator" --check "$assets" "$tag"
check_tag

marker="<!-- Seat release $commit -->"
# Listing also finds drafts. Authentication or transport failures stop publication.
state=$(gh api --paginate 'repos/{owner}/{repo}/releases?per_page=100' \
  --jq ".[] | select(.tag_name == \"$tag\") | if .draft and ((.body // \"\") | contains(\"$marker\")) then \"resume\" else \"existing\" end")
case "$state" in
  '')
    if [[ "$tag" == v0.1.1 ]]; then
      printf '%s\n\n' 'SeatSix 现已更名为 Seat，图标保留红色影院座椅，去掉了数字 6。' > "$work/notes.md"
    elif [[ "$tag" == v0.1.2 ]]; then
      printf '%s\n\n' '优化部分 Mac 的播放起步和音画同步，新增正式解码库的真机回归。' > "$work/notes.md"
    elif [[ "$tag" == v0.1.3 ]]; then
      cat > "$work/notes.md" <<'HIGHLIGHTS'
## 本次更新

- 首页精选和详情页优先显示同一个影片 Logo，缺失时显示片名。进入详情页时，高清海报会渐显替换原图。
- 侧边栏随海报柔和变色，展开和收起更流畅。
- 播放器可直接选集、设置片头片尾跳过时间，并在这台 Mac 上按影片或分集版本记住音轨和字幕选择。

## 系统要求与安装

HIGHLIGHTS
    elif [[ "$tag" == v0.1.4 ]]; then
      cat > "$work/notes.md" <<'HIGHLIGHTS'
## 本次更新

- 在 Emby 和 Jellyfin 之外，新增 Plex、飞牛私有云、极空间影视、绿联云和 KinoFlow。Plex 支持浏览器授权或手动令牌。新增的五种连接仅支持原片直放，进度同步等能力取决于服务端。[连接指南](https://github.com/leonthinking/Seat/blob/v0.1.4/docs/media-servers.md)
- 原画播放时可按 P 进入画中画，悬停进度条预览画面，自定义控制栏，或将当前画面存为 PNG。标准 Emby 和 Jellyfin 连接还可在设置中开启下一集预加载。
- 新增本机 AI 字幕。原画播放时按 ⇧⌘A，macOS 15 及以上可翻译文字字幕，macOS 26 及以上可从音轨生成字幕。默认关闭，可用语言取决于系统和语言包。
- 优化首页推荐、侧栏和详情页切换。在“设置 → 关于”中可手动检查更新，遇到播放或同步问题时可查看本机错误日志。

## 系统要求与安装

HIGHLIGHTS
    fi
    cat >> "$work/notes.md" <<NOTES
仅适用于运行 macOS 14 或更高版本的 Apple Silicon Mac。下载 DMG，把 Seat 拖入“应用程序”，然后选择服务器类型，连接自己的媒体库。

从 SeatSix 升级时，请先按 ⌘Q 完全退出旧版。安装 Seat 并确认原有连接、播放设置和进度后，仅移除 SeatSix.app，保留共享数据。

DMG 内置 libmpv 和 FFmpeg，可在本机解码 MKV、HEVC 等媒体，无需另外安装播放器或解码器。本工作流生成的安装包采用 ad-hoc 签名，首次打开方式与 SHA-256 校验步骤见仓库 README。

如需查看或重建内置解码组件，请下载同版本的 decoder-sources.tar.gz。

$marker
NOTES
    gh release create "$tag" --verify-tag --draft --target "$commit" --title "Seat ${tag#v}" --notes-file "$work/notes.md"
    ;;
  resume) ;;
  *) echo "Release $tag already exists. Only a matching automated draft can be resumed." >&2; exit 1 ;;
esac

gh release upload "$tag" "$assets/$name" "$assets/$name.sha256" \
  "$assets/$source_name" "$assets/$source_name.sha256" --clobber
# Verify the assets GitHub will serve before making the draft public.
mkdir "$work/download"
gh release download "$tag" --dir "$work/download"
python3 "$validator" --check "$work/download" "$tag"
for checksum in "$name.sha256" "$source_name.sha256"; do
  cmp "$assets/$checksum" "$work/download/$checksum"
done
check_tag
gh release edit "$tag" --draft=false
