import SwiftUI
import SeatCore

enum EpisodeDisplay {
    static func season(_ item: MediaItem) -> String {
        if let number = item.indexNumber, number >= 0 { return number == 0 ? "特别篇" : "第 \(number) 季" }
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "未编号季" : name
    }
    // Some servers only return SeasonId. Never use the selected season, the
    // position in the shelf or a title as a substitute for server coordinates.
    static func seasonNumber(_ item: MediaItem, seasons: [MediaItem]) -> Int? {
        if let season = item.seasonID, let parent = item.parentID, season != parent { return nil }
        var number = item.parentIndexNumber
        if let id = item.seasonID ?? item.parentID {
            for season in seasons where season.id == id && season.type == "Season" {
                if let series = item.seriesID,
                   (season.seriesID ?? series) != series || (season.parentID ?? series) != series { continue }
                guard let index = season.indexNumber, index >= 0 else { continue }
                if let number, index != number { return nil }
                number = index
            }
        }
        return number.flatMap { $0 >= 0 ? $0 : nil }
    }

    static func number(_ item: MediaItem, seasons: [MediaItem] = []) -> String {
        var parts: [String] = []
        if let season = seasonNumber(item, seasons: seasons) { parts.append(season == 0 ? "特别篇" : "第 \(season) 季") }
        if let episode = item.indexNumber, episode >= 0 {
            if let end = item.indexNumberEnd, end > episode { parts.append("第 \(episode)–\(end) 集") }
            else { parts.append("第 \(episode) 集") }
        }
        return parts.isEmpty ? "未编号单集" : parts.joined(separator: " · ")
    }

    /// Some servers supply the episode number as its entire name. Only suppress
    /// a complete duplicate, never a real title beginning with an episode number.
    static func distinctTitle(_ episode: MediaItem, number: String) -> String? {
        let title = episode.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = title.filter { !$0.isWhitespace }
        guard !compact.isEmpty, compact != number.filter({ !$0.isWhitespace }) else { return nil }
        if let index = episode.indexNumber, index >= 0, compact == "第\(index)集" { return nil }
        return title
    }

    static func batchTitle(_ episodes: ArraySlice<MediaItem>, index: Int, seasons: [MediaItem]) -> String {
        let fallback = "第 \(index + 1) 组"
        var first: (season: Int, episode: Int)?
        var last: (season: Int, episode: Int)?
        for item in episodes {
            guard let season = seasonNumber(item, seasons: seasons),
                  let episode = item.indexNumber, episode >= 0 else { return fallback }
            let end = item.indexNumberEnd ?? episode
            guard end >= episode else { return fallback }
            if let last, season < last.season || (season == last.season && episode <= last.episode) { return fallback }
            if first == nil { first = (season, episode) }
            last = (season, end)
        }
        guard let first, let last else { return fallback }
        func title(_ season: Int) -> String { season == 0 ? "特别篇" : "第 \(season) 季" }
        if first.season != last.season {
            return "\(title(first.season)) · 第 \(first.episode) 集 至 \(title(last.season)) · 第 \(last.episode) 集"
        }
        let range = first.episode == last.episode ? "\(first.episode)" : "\(first.episode)–\(last.episode)"
        return "\(title(first.season)) · 第 \(range) 集"
    }

    static func playAction(_ episode: MediaItem) -> String {
        if episode.userData.played && episode.userData.resumePositionTicks == 0 { return "重看本集" }
        return episode.userData.playbackPositionTicks > 0 ? "续播本集" : "播放本集"
    }

    static func status(_ episode: MediaItem) -> String? {
        let position = Double(episode.userData.playbackPositionTicks) / 10_000_000
        let duration = episode.durationSeconds > 0 ? durationText(episode.durationSeconds) : nil
        if episode.userData.played && episode.userData.resumePositionTicks == 0 { return ["已看", duration].compactMap { $0 }.joined(separator: " · ") }
        if position > 0 {
            return ["已看 \(durationText(position))", duration].compactMap { $0 }.joined(separator: " / ")
        }
        if episode.userData.playedKnown && episode.userData.playbackPositionKnown {
            return ["未看", duration].compactMap { $0 }.joined(separator: " · ")
        }
        return duration.map { "时长 \($0)" }
    }
    static func progress(_ item: MediaItem) -> Double {
        guard item.durationSeconds > 0 else { return 0 }
        return min(1, max(0, Double(item.userData.playbackPositionTicks) / 10_000_000 / item.durationSeconds))
    }
}

struct SeriesEpisodesView: View {
    @ObservedObject var model: ApplicationModel
    @Environment(\.detailArtworkAppearance) private var appearance
    let series: MediaItem
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("分季与分集").font(.system(size: 19, weight: .semibold))
                    .accessibilityAddTraits(.isHeader).shelfRefreshRegion()
                Spacer()
                if !model.seriesPresentation.showsAll && !model.episodes.isEmpty {
                    Button("查看全部") { model.showAllEpisodes() }.buttonStyle(.link)
                        .accessibilityIdentifier("series-view-all")
                }
                if !model.seasons.isEmpty {
                    Picker("选择季", selection: Binding(get: { model.selectedSeasonID }, set: { model.selectSeason($0) })) {
                        Text("全部季").tag("")
                        ForEach(model.seasons) { Text(EpisodeDisplay.season($0)).tag($0.id) }
                    }.frame(maxWidth: 240).shelfRefreshRegion()
                }
            }
            if model.seriesLoading && model.episodes.isEmpty {
                episodeShelf {
                    ForEach(0..<(model.seriesPresentation.showsAll ? 12 : 6), id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 8).fill(appearance.placeholderFill)
                                .aspectRatio(16.0 / 9, contentMode: .fit)
                                .shelfRefreshRegion(cornerRadius: 8)
                            DetailPlaceholderLine(width: 100, font: .callout)
                            DetailPlaceholderLine(width: 65, font: .caption)
                            DetailPlaceholderLine(width: 52, font: .callout).frame(minHeight: 20)
                        }.modifier(EpisodeCardSurface()).frame(width: previewCardWidth)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore).accessibilityLabel("正在加载分集")
            } else if let error = model.seriesError {
                Text(error).foregroundStyle(appearance.warningText)
                Button("重新加载分集") { model.showDetail(series) }
            } else if model.episodes.isEmpty {
                Text("这一季还没有可播放的单集。").foregroundStyle(appearance.secondaryText).padding(.vertical, 28)
            } else {
                let batch = min(model.seriesPresentation.batch, (model.episodes.count - 1) / 10)
                if !model.seriesPresentation.showsAll {
                    if model.episodes.count > 10 { batchPicker(batch: batch) }
                    if let preview = model.previewEpisode {
                        EpisodePreview(model: model, episode: preview)
                            .id(preview.id)
                            .background(SeatSidebarGeometry(id: "series-episode-preview"))
                    }
                }
                episodeShelf {
                    if model.seriesPresentation.showsAll {
                        ForEach(model.episodes) { episodeCard($0) }
                    } else {
                        ForEach(model.episodes.dropFirst(batch * 10).prefix(10)) { episode in
                            episodeCard(episode).frame(width: previewCardWidth)
                        }
                    }
                }
            }
        }.padding(22).background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 12))
    }

    private var previewCardWidth: CGFloat? { model.seriesPresentation.showsAll ? nil : 160 }

    private func batchPicker(batch: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack {
                    ForEach(0..<((model.episodes.count + 9) / 10), id: \.self) { index in
                        let episodes = model.episodes.dropFirst(index * 10).prefix(10)
                        let title = EpisodeDisplay.batchTitle(episodes, index: index, seasons: model.seasons)
                        Button { model.selectEpisodeBatch(index) } label: {
                            if index == batch { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                        .buttonStyle(.bordered).tint(index == batch ? appearance.accentText : .secondary)
                        .accessibilityAddTraits(index == batch ? .isSelected : [])
                        .id(index)
                    }
                }
            }
            .onChange(of: batch, initial: true) { _, value in proxy.scrollTo(value, anchor: .center) }
        }
    }

    @ViewBuilder
    private func episodeShelf<Cards: View>(@ViewBuilder cards: () -> Cards) -> some View {
        if model.seriesPresentation.showsAll {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 12)], alignment: .leading, spacing: 12) {
                cards()
            }
        } else {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) { cards() }
            }
        }
    }

    private func episodeCard(_ episode: MediaItem) -> some View {
        let number = EpisodeDisplay.number(episode, seasons: model.seasons)
        let title = EpisodeDisplay.distinctTitle(episode, number: number)
        let target = [number, title].compactMap { $0 }.joined(separator: "，")
        let selected = model.seriesPresentation.selectedEpisodeID == episode.id
        return VStack(alignment: .leading, spacing: 6) {
            Button { model.preview(episode) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    MediaPoster(model: model, item: episode, role: .landscape)
                        .aspectRatio(16.0 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: 8).strokeBorder(appearance.accentText, lineWidth: 2)
                            }
                        }
                    Text(title ?? number).font(.callout).lineLimit(1)
                    if let caption = title == nil ? EpisodeDisplay.status(episode) : number {
                        Text(caption).font(.caption).foregroundStyle(appearance.secondaryText)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("预览 \(target)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("预览 \(target)")
            HStack {
                Button { model.resumeWatching(episode) } label: {
                    Label(EpisodeDisplay.playAction(episode), systemImage: "play.fill")
                }
                .accessibilityLabel("\(EpisodeDisplay.playAction(episode))，\(target)")
                .help(BrowsePresentation.playbackTitle(episode))
                Spacer()
                ContentOverflowMenu(name: "更多分集操作，\(number)", side: 24) {
                    if episode.userData.playbackPositionTicks > 0 {
                        Button("从头播放") { model.requestEpisodePlayback(episode, fromBeginning: true) }
                    }
                    Button("单集详情") { model.showDetail(episode) }
                }
            }.font(.caption).disabled(model.launchingPlayback || model.resumeLoadingID != nil || model.userStateBusy || model.userStateNeedsRefresh)
            if episode.userData.resumePositionTicks > 0 {
                ProgressView(value: EpisodeDisplay.progress(episode)).tint(appearance.accentText)
            }
        }.modifier(EpisodeCardSurface())
    }
}

private struct EpisodePreview: View {
    @ObservedObject var model: ApplicationModel
    let episode: MediaItem
    @Environment(\.detailArtworkAppearance) private var appearance
    @State private var expanded = false
    @State private var detailsExpanded = false

    var body: some View {
        let number = EpisodeDisplay.number(episode, seasons: model.seasons)
        let title = EpisodeDisplay.distinctTitle(episode, number: number)
        let target = [number, title].compactMap { $0 }.joined(separator: "，")
        let action = EpisodeDisplay.playAction(episode)
        let source = episode.mediaSources.count == 1 ? episode.mediaSources.first : nil
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("单集预览 · \(number)").font(.subheadline.weight(.semibold))
                .foregroundStyle(appearance.accentText).accessibilityAddTraits(.isHeader)
            if let title {
                Text(title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
            }
            if let status = EpisodeDisplay.status(episode) {
                Text(status).font(.caption.monospacedDigit()).foregroundStyle(appearance.secondaryText)
            }
            if episode.userData.resumePositionTicks > 0 && episode.durationSeconds > 0 {
                ProgressView(value: EpisodeDisplay.progress(episode)).tint(appearance.accentText)
                    .frame(maxWidth: 260).accessibilityHidden(true)
            }
            HStack(spacing: 12) {
                Button { model.resumeWatching(episode) } label: {
                    Label(action, systemImage: "play.fill")
                }
                .seatGlassButton(prominent: true).buttonBorderShape(.capsule)
                .disabled(model.launchingPlayback || model.resumeLoadingID != nil || model.seriesLoading ||
                          model.userStateBusy || model.userStateNeedsRefresh)
                .accessibilityLabel("\(action)，\(target)")
                .accessibilityIdentifier("series-preview-play")
                .background(SeatSidebarGeometry(id: "series-preview-play"))
                DetailEntryButton(model: model, item: episode, kind: "episode-preview",
                                  accessibilityName: "单集详情，\(target)", appearance: .action) {
                    Text(episode.mediaSources.count > 1 ? "单集详情与版本" : "单集详情")
                }
            }
            MediaOverviewView(connection: model.connection, item: episode,
                              hideUnwatched: model.applicationPreferences.hideUnwatchedEpisodeOverview,
                              expanded: $expanded)
            MediaDetailInformationView(model: model, people: [],
                streams: MediaDetailInformation.streams(item: episode, source: source),
                details: MediaDetailInformation.details(item: episode, source: source),
                detailsTitle: "本集详细资料", expanded: $detailsExpanded)
            Divider()
        }
    }
}

private struct EpisodeCardSurface: ViewModifier {
    @Environment(\.detailArtworkAppearance) private var appearance

    func body(content: Content) -> some View {
        content.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(appearance.isLight ? Color.black.opacity(0.045) : Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            .shelfRefreshRegion(cornerRadius: 8, isBackdrop: true)
    }
}
