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

    static func continueStatus(_ item: MediaItem, compatibilityMode: Bool) -> (subtitle: String, progress: Double) {
        // A series summary is not an episode clock. Resolve it before showing a time.
        guard item.isPlayable else { return ("确认分集后继续观看", 0) }
        let position = max(0, item.userData.playbackPositionTicks)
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

        let clock: String
        let progress: Double
        if let duration, duration > position {
            clock = "剩余 " + durationText(Double(duration - position) / 10_000_000)
            progress = Double(position) / Double(duration)
        } else {
            clock = "已观看 " + durationText(Double(position) / 10_000_000)
            // Keep the catalog's approximate progress bar without claiming a precise countdown.
            progress = EpisodeDisplay.progress(item)
        }
        let subtitle = item.type == "Episode" ? EpisodeDisplay.number(item) + " · " + clock : clock
        return (subtitle, progress)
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
    @State private var hiddenWidth: CGFloat?

    func body(content: Content) -> some View {
        // Pin an inactive grid to its last viewport. The outer frame still
        // follows the native divider, whose trailing edge stays stationary.
        content.frame(width: visible ? nil : hiddenWidth)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            .background {
                GeometryReader { pane in
                    Color.clear.onChange(of: !visible && pane.size.width > 0, initial: true) { _, freeze in
                        hiddenWidth = freeze ? pane.size.width : nil
                    }
                }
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
