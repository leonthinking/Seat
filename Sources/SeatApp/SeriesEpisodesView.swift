import SwiftUI
import SeatCore

enum EpisodeDisplay {
    static func season(_ item: MediaItem) -> String {
        if let number = item.indexNumber, number >= 0 { return number == 0 ? "特别篇" : "第 \(number) 季" }
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "未编号季" : name
    }
    // Only suppress a matching suffix in the visible series title. Never infer
    // membership from a title, or remove a number that is part of a different season.
    private static func includesSeason(_ label: String, in title: String?) -> Bool {
        guard let title else { return false }
        return title.filter { !$0.isWhitespace }.hasSuffix(label.filter { !$0.isWhitespace })
    }

    static func allEpisodesTitle(series: String, seasons: [MediaItem], selectedSeasonID: String, hasSeasonPicker: Bool) -> String {
        var parts = [series]
        // Restored history may still request “all” after the series became a single season.
        let selected = hasSeasonPicker ? seasons.first(where: { $0.id == selectedSeasonID }) : seasons.first
        if let selected {
            let label = season(selected)
            // An unnumbered season can still carry a conventional display name.
            // Restrict this comparison to the heading, never the episode lookup.
            let standard = label == "特别篇" || label.range(of: #"^第\s*[0-9]+\s*季$"#, options: .regularExpression) != nil
            if !standard || !includesSeason(label, in: series) { parts.append(label) }
        } else if hasSeasonPicker {
            parts.append("全部季")
        }
        return (parts + ["全部分集"]).joined(separator: " · ")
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

    static func number(_ item: MediaItem, seasons: [MediaItem] = [], following seriesTitle: String? = nil) -> String {
        var parts: [String] = []
        if let season = seasonNumber(item, seasons: seasons) {
            let label = season == 0 ? "特别篇" : "第 \(season) 季"
            if !includesSeason(label, in: seriesTitle) { parts.append(label) }
        }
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

    static func locateAction(_ episode: MediaItem) -> String {
        episode.userData.resumePositionTicks > 0 ? "定位续播集" : "定位播放集"
    }

    static func status(_ episode: MediaItem) -> String? {
        let position = Double(episode.userData.playbackPositionTicks) / 10_000_000
        let duration = episode.durationSeconds > 0 ? durationText(episode.durationSeconds) : nil
        if episode.userData.played && episode.userData.resumePositionTicks == 0 { return ["已看", duration].compactMap { $0 }.joined(separator: " · ") }
        if position > 0 {
            return ["看到 \(durationText(position))", duration].compactMap { $0 }.joined(separator: " / ")
        }
        if episode.userData.playedKnown && episode.userData.playbackPositionKnown {
            return ["未看", duration].compactMap { $0 }.joined(separator: " · ")
        }
        return duration.map { "时长 \($0)" }
    }

    static func cardCaption(number: String, hasDistinctTitle: Bool, status: String?) -> String? {
        let fields = [hasDistinctTitle ? number : nil, status].compactMap { $0 }
        return fields.isEmpty ? nil : fields.joined(separator: " · ")
    }

    static func progress(_ item: MediaItem) -> Double {
        guard item.durationSeconds > 0 else { return 0 }
        return min(1, max(0, Double(item.userData.playbackPositionTicks) / 10_000_000 / item.durationSeconds))
    }
}

/// An AppKit menu can dispatch after the season or account has changed.
/// Resolve its action against the live row, keeping the menu's own anchor.
@MainActor
struct EpisodeMenuTarget {
    let sourceID: String
    private let episode: MediaItem
    private let seriesID: String
    private let scope: HomeArtworkScope?
    private let seasonID: String
    private let presentation: SeriesPresentation

    init(episode: MediaItem, seriesID: String, model: ApplicationModel) {
        sourceID = DetailSourceKey(kind: "episode-menu", itemID: episode.id).id
        self.episode = episode
        self.seriesID = seriesID
        scope = HomeArtworkScope.presentation(model: model)
        seasonID = model.selectedSeasonID
        presentation = model.seriesPresentation
    }

    private func currentEpisode(in model: ApplicationModel) -> MediaItem? {
        guard let scope, HomeArtworkScope.presentation(model: model) == scope,
              model.detail?.id == seriesID, model.detail?.type == "Series", model.canBrowseCurrentMedia,
              model.selectedSeasonID == seasonID, model.seriesPresentation == presentation,
              !model.isToolbarRefreshing, !model.launchingPlayback, model.resumeLoadingID == nil,
              !model.userStateBusy, !model.userStateNeedsRefresh,
              let current = model.episodes.first(where: { $0.id == episode.id }),
              current.matchesPlaybackTarget(episode) else { return nil }
        return current
    }

    func restart(in model: ApplicationModel) {
        guard let current = currentEpisode(in: model), current.userData.resumePositionTicks > 0 else { return }
        model.requestEpisodePlayback(current, fromBeginning: true)
    }

    func open(in model: ApplicationModel, actions: DetailInteractionActions) {
        guard let current = currentEpisode(in: model) else { return }
        if let open = actions.open { open(current, sourceID, false) }
        else { model.showDetail(current) }
    }
}

struct SeriesEpisodesView: View {
    @ObservedObject var model: ApplicationModel
    @Environment(\.detailArtworkAppearance) private var appearance
    @Environment(\.detailInteractionActions) private var detailActions
    let series: MediaItem
    var onLocate: () -> Void = {}
    @State private var locateRequest = 0
    @State private var railOverflows = false
    @State private var railPosition: String?
    @State private var batchPosition: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let previewWidth: CGFloat = 210
    private static let spacing: CGFloat = 16
    private var showsAll: Bool { model.seriesPresentation.showsAll }
    private var batch: Int { min(model.seriesPresentation.batch, max(0, model.episodes.count - 1) / 10) }
    private var previewItems: ArraySlice<MediaItem> { model.episodes.dropFirst(batch * 10).prefix(10) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading
            if model.seriesLoading && model.episodes.isEmpty {
                placeholders
            } else if let error = model.seriesError {
                Text(error).foregroundStyle(appearance.warningText)
                Button("重新加载分集") { model.showDetail(series) }
            } else if model.episodes.isEmpty {
                Text("这一季还没有可播放的单集。").foregroundStyle(appearance.secondaryText).padding(.vertical, 28)
            } else {
                episodeShelf {
                    if showsAll {
                        ForEach(model.episodes) { episodeCard($0) }
                    } else {
                        ForEach(previewItems) { episode in
                            episodeCard(episode).frame(width: Self.previewWidth).id(episode.id)
                        }
                    }
                }
                .onChange(of: locateRequest, initial: true) { _, _ in
                    if !showsAll { railPosition = model.previewEpisode?.id }
                }
                .id(showsAll ? nil : previewItems.first?.id)
                if !showsAll {
                    if model.episodes.count > 10 { batchPicker(batch: batch) }
                    // Keep a tapped episode under the pointer while its preview changes.
                    if let preview = model.previewEpisode {
                        EpisodePreview(model: model, episode: preview)
                            .id(preview.id)
                            .background(SeatSidebarGeometry(id: "series-episode-preview"))
                    }
                }
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            Text(showsAll ? "全部分集" : "分集").font(.system(size: 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader).shelfRefreshRegion()
            if model.hasSeasonPicker {
                Picker("选择季", selection: Binding(get: { model.selectedSeasonID }, set: { model.selectSeason($0) })) {
                    Text("全部季").tag("")
                    ForEach(model.seasons) { Text(EpisodeDisplay.season($0)).tag($0.id) }
                }
                .labelsHidden()
                .frame(minWidth: 90, idealWidth: 114, maxWidth: 150)
                .shelfRefreshRegion()
            } else if !model.episodes.isEmpty {
                let count = "\(model.episodes.count) 集"
                Text(model.seasons.first.map { "\(EpisodeDisplay.season($0)) · \(count)" } ?? count)
                    .font(.callout).foregroundStyle(appearance.secondaryText).lineLimit(1)
                    .shelfRefreshRegion()
            }
            Spacer(minLength: 0)
            if let candidate = model.seriesResumeCandidate, let connectionID = model.connection?.id,
               model.detail?.id == series.id, model.canBrowseCurrentMedia, model.seriesError == nil {
                locateButton(candidate, connectionID: connectionID)
            }
            if !showsAll && !model.episodes.isEmpty {
                if railOverflows, let first = previewItems.first, let last = previewItems.last, first.id != last.id {
                    HStack(spacing: 6) {
                        jumpButton("滚动到本组开头", symbol: "arrow.left.to.line") {
                            railPosition = first.id
                        }
                        jumpButton("滚动到本组末尾", symbol: "arrow.right.to.line") {
                            railPosition = last.id
                        }
                    }
                }
                Button { model.showAllEpisodes() } label: {
                    HStack(spacing: 3) {
                        Text("查看全部")
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    }
                    .frame(minHeight: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(appearance.secondaryText)
                .accessibilityIdentifier("series-view-all")
            }
        }
        .frame(minHeight: 28)
    }

    private func jumpButton(_ name: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24), action)
        } label: {
            Image(systemName: symbol).font(.callout.weight(.semibold))
                .frame(width: 34, height: 28)
                .background(appearance.secondaryText.opacity(0.12), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(SeatPressButtonStyle()).accessibilityLabel(name).help(name)
    }

    private var placeholders: some View {
        episodeShelf {
            ForEach(0..<(showsAll ? 12 : 6), id: \.self) { _ in
                VStack(alignment: .leading, spacing: 3) {
                    RoundedRectangle(cornerRadius: 10).fill(appearance.placeholderFill)
                        .aspectRatio(16.0 / 9, contentMode: .fit)
                    DetailPlaceholderLine(width: 112, font: .callout).frame(height: 24)
                    DetailPlaceholderLine(width: 90, font: .caption)
                }
                .frame(width: showsAll ? nil : Self.previewWidth)
                .shelfRefreshRegion(cornerRadius: 8, isBackdrop: true)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore).accessibilityLabel("正在加载分集")
    }

    private func locateButton(_ candidate: MediaItem, connectionID: UUID) -> some View {
        let action = EpisodeDisplay.locateAction(candidate)
        let number = EpisodeDisplay.number(candidate, seasons: model.seasons)
        return Button {
            guard model.locateSeriesEpisode(seriesID: series.id, episodeID: candidate.id, connectionID: connectionID) else { return }
            // Repeating the command should re-center even after scrolling away
            // from a card that is already selected.
            locateRequest &+= 1
            onLocate()
        } label: {
            Label(action, systemImage: "scope").fixedSize()
                .frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(appearance.accentText)
        .disabled(model.seriesLoading || model.detailLoading || model.isToolbarRefreshing || model.launchingPlayback ||
                  model.resumeLoadingID != nil || model.userStateBusy || model.userStateNeedsRefresh)
        .accessibilityIdentifier("series-locate-episode")
        .accessibilityLabel(action)
        .accessibilityValue(number)
        .help("定位并预览\(number)，不会开始播放")
    }

    private func batchPicker(batch: Int) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 6) {
                ForEach(0..<((model.episodes.count + 9) / 10), id: \.self) { index in
                    let episodes = model.episodes.dropFirst(index * 10).prefix(10)
                    let title = EpisodeDisplay.batchTitle(episodes, index: index, seasons: model.seasons)
                    let selected = index == batch
                    Button { model.selectEpisodeBatch(index) } label: {
                        HStack(spacing: 4) {
                            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                            Text(title)
                        }
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .padding(.horizontal, 12).frame(height: 26)
                        .foregroundStyle(selected ? appearance.accentText : appearance.secondaryText)
                        .background(appearance.secondaryText.opacity(selected ? 0.16 : 0.06), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollPosition(id: $batchPosition, anchor: .center)
        .onChange(of: batch, initial: true) { _, value in batchPosition = value }
    }

    @ViewBuilder
    private func episodeShelf<Cards: View>(@ViewBuilder cards: () -> Cards) -> some View {
        if showsAll {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.previewWidth), spacing: Self.spacing, alignment: .top)],
                      alignment: .leading, spacing: 22) {
                cards()
            }
        } else {
            let count = CGFloat(previewItems.count)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: Self.spacing) { cards() }
                    .scrollTargetLayout()
            }
            // Only move this rail. A scrollTo on an episode can also center
            // the outer detail page, overriding its explicit reveal position.
            .scrollPosition(id: $railPosition, anchor: .center)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onGeometryChange(for: Bool.self) { geometry in
                count * (Self.previewWidth + Self.spacing) - Self.spacing > geometry.size.width
            } action: { railOverflows = $0 }
        }
    }

    private func episodeCard(_ episode: MediaItem) -> some View {
        let menu = EpisodeMenuTarget(episode: episode, seriesID: series.id, model: model)
        let number = EpisodeDisplay.number(episode, seasons: model.seasons)
        let title = EpisodeDisplay.distinctTitle(episode, number: number)
        let target = [number, title].compactMap { $0 }.joined(separator: "，")
        let selected = model.seriesPresentation.selectedEpisodeID == episode.id
        let status = EpisodeDisplay.status(episode)
        let caption = EpisodeDisplay.cardCaption(number: number, hasDistinctTitle: title != nil, status: status)
        return VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .bottomTrailing) {
                Button {
                    let fromGrid = showsAll
                    model.preview(episode)
                    if fromGrid { onLocate() }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        episodeArtwork(episode, selected: selected)
                        Text(title ?? number).font(.callout.weight(.medium)).lineLimit(1)
                            .padding(.trailing, 56)
                            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(SeatPressButtonStyle())
                .accessibilityLabel("预览 \(target)")
                .accessibilityValue(status ?? "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("预览 \(target)")

                HStack(spacing: 4) {
                    Button { model.resumeWatching(episode) } label: {
                        Image(systemName: episode.userData.played && episode.userData.resumePositionTicks == 0
                              ? "arrow.counterclockwise.circle" : "play.circle")
                            .font(.system(size: 16))
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(EpisodeDisplay.playAction(episode))，\(target)")
                    .help(BrowsePresentation.playbackTitle(episode))
                    ContentOverflowMenu(name: "更多分集操作，\(number)", side: 24) {
                        if episode.userData.resumePositionTicks > 0 {
                            Button("从头播放") { menu.restart(in: model) }
                        }
                        Button("单集详情") { menu.open(in: model, actions: detailActions) }
                    }
                    .detailSource(id: menu.sourceID)
                }
                .disabled(model.launchingPlayback || model.resumeLoadingID != nil || model.userStateBusy || model.userStateNeedsRefresh)
            }
            if let caption {
                ViewThatFits(in: .horizontal) {
                    Text(caption).fixedSize()
                    if title != nil, let status {
                        Text("\(number)\n\(status)").fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(caption).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(appearance.secondaryText)
            }
        }
        .shelfRefreshRegion(cornerRadius: 8, isBackdrop: true)
    }

    private func episodeArtwork(_ episode: MediaItem, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return MediaPoster(model: model, item: episode, role: .landscape, landscapeContentMode: .fill)
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .overlay(alignment: .topTrailing) {
                if episode.userData.played {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .white)
                        .shadow(radius: 2).padding(8)
                }
            }
            .overlay(alignment: .bottom) {
                if episode.userData.resumePositionTicks > 0, episode.durationSeconds > 0 {
                    GeometryReader { proxy in
                        Rectangle().fill(SeatStyle.accent).frame(width: proxy.size.width * EpisodeDisplay.progress(episode))
                    }
                    .frame(height: 4)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .padding(8)
                }
            }
            .clipShape(shape)
            .overlay {
                if selected {
                    shape.strokeBorder(.black.opacity(0.65), lineWidth: 3)
                    shape.strokeBorder(.white, lineWidth: 2)
                }
            }
            .accessibilityHidden(true)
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
                .buttonStyle(DetailPlayButtonStyle())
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
