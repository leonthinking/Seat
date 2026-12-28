import SwiftUI
import SeatCore

/// Presentation derived from authoritative user state, without changing playback decisions.
enum BrowsePresentation {
    static func playbackTitle(_ item: MediaItem) -> String {
        let position = durationText(Double(max(0, item.userData.playbackPositionTicks)) / 10_000_000)
        let episode = item.type == "Episode" ? EpisodeDisplay.number(item) : nil
        if item.userData.played && item.userData.resumePositionTicks == 0 {
            return episode.map { "重新观看 · \($0)" } ?? "重新观看"
        }
        if item.userData.playbackPositionTicks > 0 {
            return episode.map { "继续 · \($0) · \(position)" } ?? "继续播放 · \(position)"
        }
        return episode.map { "播放 · \($0)" } ?? "播放影片"
    }

    /// The visible caption, clock, bar and accessibility description must share one timeline.
    struct ContinueStatus {
        let subtitle: String
        let progress: Double
        let progressClock: String?
    }

    static func continueStatus(_ item: MediaItem, compatibilityMode: Bool = false) -> ContinueStatus {
        // A series summary is not an episode clock. Resolve it before showing a time.
        guard item.isPlayable else {
            return ContinueStatus(subtitle: item.type == "Series" ? "自动定位续播集" : "查看详情",
                                  progress: 0, progressClock: nil)
        }
        let position = item.userData.resumePositionTicks
        let duration: Int64?
        if compatibilityMode {
            // A UGREEN catalog can change its runtime after a fractional progress
            // report. The older Emby-compatible connection uses the same catalog.
            let source = item.mediaSources.count == 1 ? item.mediaSources.first : nil
            duration = source.flatMap {
                $0.supportsDirectPlay != false && MediaServerClient.isPlaybackCandidate($0) ? $0.runTimeTicks : nil
            }
        } else {
            duration = item.runTimeTicks
        }

        let elapsed = durationText(Double(position) / 10_000_000)
        let caption: String
        let progress: Double
        let progressClock: String?
        if position == 0 {
            caption = item.userData.played ? "重新观看" : "播放"
            progress = 0
            progressClock = nil
        } else if let duration, duration > position {
            caption = "剩余 " + durationText(Double(duration - position) / 10_000_000)
            progress = Double(position) / Double(duration)
            progressClock = elapsed + " / " + durationText(Double(duration) / 10_000_000)
        } else {
            caption = (compatibilityMode ? "已观看 " : "看到 ") + elapsed
            // Keep the catalog's approximate bar without inventing a precise countdown.
            progress = compatibilityMode ? EpisodeDisplay.progress(item) : 0
            progressClock = nil
        }
        let showsNumber = item.type == "Episode" && posterTitle(item) != EpisodeDisplay.number(item)
        let prefix = showsNumber ? EpisodeDisplay.number(item, following: item.seriesName) + " · " : ""
        return ContinueStatus(subtitle: prefix + caption, progress: progress, progressClock: progressClock)
    }

    static func posterTitle(_ item: MediaItem) -> String {
        guard item.type == "Episode" else { return item.name }
        if let series = item.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines), !series.isEmpty {
            return series
        }
        let number = EpisodeDisplay.number(item)
        return EpisodeDisplay.distinctTitle(item, number: number) ?? number
    }

    static func posterSubtitle(_ item: MediaItem) -> String {
        if item.type == "Episode" {
            let fullNumber = EpisodeDisplay.number(item)
            let heading = posterTitle(item)
            if heading == fullNumber { return "" }
            let number = EpisodeDisplay.number(item, following: item.seriesName)
            guard let title = EpisodeDisplay.distinctTitle(item, number: fullNumber), title != heading else { return number }
            return number + " · " + title
        }
        if let year = item.productionYear, year > 0 { return String(year) }
        switch item.type {
        case "Series": return "剧集"
        case "Movie": return "电影"
        default: return "视频"
        }
    }

    static func detailName(_ item: MediaItem) -> String {
        guard item.type == "Episode" else { return item.name }
        return [posterTitle(item), posterSubtitle(item)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func accessibilityStatus(_ item: MediaItem) -> String {
        var parts: [String] = []
        if let rating = item.communityRating {
            parts.append("评分 " + rating.formatted(.number.precision(.fractionLength(1))))
        }
        if item.userData.isFavorite { parts.append("已收藏") }
        if item.userData.played { parts.append("已看") }
        return parts.joined(separator: "，")
    }

    static func filterSummary(query: String, year: Int?, genre: String?, watched: LibraryWatchFilter,
                              favoritesOnly: Bool, sort: LibrarySortOrder) -> String {
        var labels: [String] = []
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { labels.append("搜索：" + query.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let year { labels.append(String(year)) }
        if let genre { labels.append(genre) }
        if watched == .watched { labels.append("已看") }
        if watched == .unwatched { labels.append("未看") }
        if favoritesOnly { labels.append("只看收藏") }
        switch sort {
        case .nameAscending: labels.append("名称升序")
        case .nameDescending: labels.append("名称降序")
        case .yearDescending: labels.append("年份从新到旧")
        case .yearAscending: labels.append("年份从旧到新")
        }
        return labels.joined(separator: " · ")
    }
}

struct PlaybackVersionSelection {
    private(set) var id = ""
    private var explicit = false
    private var invalidated = false
    private(set) var requiresChoice = false

    mutating func select(_ id: String) {
        self.id = id; explicit = !id.isEmpty; invalidated = false; requiresChoice = id.isEmpty
    }
    mutating func update(sources: [MediaSource]) {
        update(sourceIDs: sources.map(\.id)) { id in
            MediaDetailInformation.versionIndex(id: id, sources: sources) != nil
        }
    }
    mutating func update(sourceIDs: [String], available: (String) -> Bool = MediaServerClient.validPlaybackIdentifier) {
        if explicit, !sourceIDs.contains(id) || !available(id) { invalidated = true; explicit = false; id = "" }
        if explicit { requiresChoice = false; return }
        requiresChoice = invalidated || sourceIDs.count > 1 || sourceIDs.first.map(available) == false
        id = !requiresChoice && sourceIDs.count == 1 ? sourceIDs[0] : ""
    }
}

extension View {
    /// Hiding a browse route must not destroy its NSScrollView or expose hidden controls.
    func browseVisibility(_ visible: Bool, keepOpaque: Bool = false) -> some View {
        modifier(BrowseVisibility(visible: visible, keepOpaque: keepOpaque))
    }
}

private struct BrowseVisibility: ViewModifier {
    let visible: Bool
    let keepOpaque: Bool
    // No layout pass is needed when recording the size of a visible page.
    // Only the transition to hidden reads the most recent usable width.
    private final class Viewport {
        var width: CGFloat?
    }
    @State private var viewport = Viewport()

    func body(content: Content) -> some View {
        // Pin an inactive grid to its last viewport. The outer frame still
        // follows the native divider, whose trailing edge stays stationary.
        content.frame(width: visible ? nil : viewport.width)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            .onGeometryChange(for: CGFloat?.self) { pane in
                visible ? pane.size.width : nil
            } action: { width in
                if let width, width > 0 { viewport.width = width }
            }
            // With the detail fading in above this same picture, fading the
            // base too would expose the darker window between the two layers.
            .transaction { transaction in
                if keepOpaque { transaction.animation = nil }
            } body: { view in
                view.opacity(visible || keepOpaque ? 1 : 0)
            }
            .shelfRefreshRegionsVisible(visible)
            .allowsHitTesting(visible)
            // AppKit can expose an embedded scroll view's children even when
            // its SwiftUI route is hidden. Collapse that subtree at its root.
            .accessibilityElement(children: visible ? .contain : .ignore)
            .accessibilityHidden(!visible)
            .disabled(!visible)
    }
}
