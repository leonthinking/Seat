import AppKit
import SwiftUI
import SeatCore
import SeatPlayback

/// The native pull-down owns the whole glass surface, its focus ring and its menu.
private struct DetailPlaybackMenu: NSViewRepresentable {
    let title: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func play(_ sender: NSMenuItem) { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.controlSize = .large
        if #available(macOS 26, *) {
            button.bezelStyle = .glass
            button.borderShape = .circle
        } else {
            button.bezelStyle = .circular
        }
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.imagePosition = .imageOnly
        let menu = NSMenu()
        // AppKit uses the first item as the face of a pull-down and hides it in the menu.
        let name = "更多播放操作"
        let face = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
        face.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: name)
        let item = menu.addItem(withTitle: title, action: #selector(Coordinator.play(_:)), keyEquivalent: "")
        item.target = context.coordinator
        button.menu = menu
        button.toolTip = name
        button.setAccessibilityTitle(name)
        button.setAccessibilityLabel(name)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.action = action
        button.itemArray.last?.title = title
        button.isEnabled = isEnabled
    }
}

struct DetailVersionMenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "film.stack").fixedSize().accessibilityHidden(true)
            Text(title).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.caption.weight(.bold))
                .fixedSize().accessibilityHidden(true)
        }
        .padding(.horizontal, 13)
        .frame(height: 34)
        .frame(maxWidth: 320)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

/// Only a selected, still-valid cut may advertise technical facts in the header.
/// A generic movie stream can describe a completely different version.
struct DetailHeroFacts {
    let film: MediaItem
    var headline: [String] { MediaDetailInformation.headline(film) }
    let format: [String]

    init(item: MediaItem, selectedID: String) {
        guard let index = MediaDetailInformation.versionIndex(id: selectedID, sources: item.mediaSources) else {
            film = item
            format = []
            return
        }
        let source = item.mediaSources[index]
        var film = item
        if let ticks = source.runTimeTicks, ticks > 0 { film.runTimeTicks = ticks }
        self.film = film
        let video = MediaDetailInformation.streams(item: item, source: source).first { $0.type == "Video" }
        var values: [String] = []
        if let size = source.size, size > 0 {
            values.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if let container = source.container?.trimmingCharacters(in: .whitespacesAndNewlines), !container.isEmpty {
            values.append(container.uppercased())
        }
        if let width = video?.width, let height = video?.height, width > 0, height > 0 {
            values.append("\(width) × \(height)")
        }
        if let codec = MediaDetailInformation.codecName(video) { values.append(codec) }
        format = values
    }
}

struct MediaDetailView: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let artwork: DetailArtwork
    @ObservedObject var scrollMemory: BrowseScrollMemory
    let presentationScope: HomeArtworkScope?
    private var isCurrentPresentation: Bool {
        model.detail?.id == item.id && HomeArtworkScope(model: model) == presentationScope
    }
    @State private var revealEpisodes = 0
    @State private var versionSelection = PlaybackVersionSelection()
    // Render the current response immediately, including the frame before
    // onChange persists a lost explicit selection for future refreshes.
    private var currentVersion: PlaybackVersionSelection {
        var selection = versionSelection
        selection.update(sources: item.mediaSources)
        return selection
    }
    private var selectedSourceID: String { currentVersion.id }
    @State private var mode: PlaybackMode = .automatic
    private var detailScope: String { "\(model.connection?.id.uuidString ?? "")|\(item.id)" }
    private var detailScrollScope: String {
        if model.detailFromHero, !model.seriesPresentation.showsAll, let connection = model.connection {
            return BrowseScrollMemory.recommendationScope(connection, itemID: item.id, seasonID: model.selectedSeasonID)
        }
        return "\(detailScope)|\(model.selectedSeasonID)|\(model.seriesPresentation.showsAll ? "episodes" : "detail")"
    }
    private var overviewExpanded: Bool {
        get { scrollMemory.overviewExpanded(for: detailScope) }
        nonmutating set { scrollMemory.setOverviewExpanded(newValue, for: detailScope) }
    }
    private var resourcesExpanded: Bool {
        get { scrollMemory.resourcesExpanded(for: detailScope) }
        nonmutating set { scrollMemory.setResourcesExpanded(newValue, for: detailScope) }
    }
    @Environment(\.detailInteractionActions) private var detailActions
    @State private var playedChange: PlayedChangeConfirmation?
    @State private var actionFeedback = DetailActionFeedback()
    private struct PlayedChangeConfirmation {
        let item: MediaItem
        let played: Bool
        let connectionID: UUID?
    }
    private var sourceIndex: Int? {
        MediaDetailInformation.versionIndex(id: selectedSourceID, sources: item.mediaSources)
    }
    private var source: MediaSource? { sourceIndex.map { item.mediaSources[$0] } }
    private var needsVersionChoice: Bool {
        item.requiresVersionReadback || currentVersion.requiresChoice || (!item.mediaSources.isEmpty && sourceIndex == nil)
    }
    private var hasSelectableVersion: Bool {
        item.mediaSources.contains { MediaDetailInformation.versionIndex(id: $0.id, sources: item.mediaSources) != nil }
    }
    private var heroImage: NSImage? {
        artwork.appearance.hasArtwork ? artwork.landscape : nil
    }
    private var showsCinematicHeader: Bool { heroImage != nil || artwork.landscapePending }

    var body: some View {
        // Changing the viewport moves these sections without changing their data.
        let sections = VStack(alignment: .leading, spacing: 28) { detailSections }
            .opacity(model.isToolbarRefreshing ? 0 : 1)
        GeometryReader { viewport in
            let inset: CGFloat = viewport.size.width >= 760 ? 32 : 20
            let topInset = model.presentedError == nil ? SeatSidebarMetrics.titlebarHeight : 0
            let showsPreview = model.previewEpisode != nil && !model.seriesPresentation.showsAll
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !model.seriesPresentation.showsAll {
                        if showsCinematicHeader {
                            DetailCinematicHero(image: heroImage, upgrade: artwork.upgrade,
                                                lightFieldDuringToneChange: artwork.changesCopyTone ? artwork.appearance.isLight : nil,
                                                viewport: viewport.size, inset: inset) {
                                cinematicInfo(width: viewport.size.width)
                                    .opacity(model.isToolbarRefreshing ? 0 : 1)
                            }
                            .foregroundStyle(artwork.appearance.isLight ? Color.black.opacity(0.93) : .white)
                            .tint(artwork.appearance.isLight ? .black : .white)
                        } else {
                            compactHeader(width: viewport.size.width)
                                .opacity(model.isToolbarRefreshing ? 0 : 1)
                                .padding(.horizontal, inset)
                                .padding(.top, topInset + 24)
                        }
                    }
                    sections
                        .modifier(FilmHeroSupportingCopy(detail: true))
                        // The spare scroll distance belongs below a short season, not
                        // inside the horizontal rails that precede its episode preview.
                        .fixedSize(horizontal: false, vertical: showsPreview)
                        .frame(minHeight: showsPreview
                               ? max(0, viewport.size.height - topInset - 36) : 0, alignment: .topLeading)
                        .background(alignment: .topLeading) {
                            BrowseScrollRestoration(memory: scrollMemory, scope: detailScrollScope,
                                isReady: { !model.seriesLoading && !model.detailLoading && !model.isToolbarRefreshing &&
                                        (model.seriesPresentation.showsAll || !artwork.landscapePending) }, isVisible: { model.detail?.id == item.id },
                                revealTopRequest: revealEpisodes, revealTopInset: topInset)
                                .frame(width: 0, height: 0).accessibilityHidden(true)
                        }
                        .padding(.horizontal, inset)
                        .padding(.top, model.seriesPresentation.showsAll ? topInset + 24 : 20)
                        .padding(.bottom, 36)
                }
                .modifier(DetailToolbarScrollMarker(itemID: isCurrentPresentation ? item.id : nil))
            }
            .coordinateSpace(name: DetailToolbarScrollMarker.space)
        }
        .onAppear { updateSourceSelection() }
        .onChange(of: model.detailUserStateBusy) { _, _ in updateActionFeedback() }
        .onChange(of: HomeArtworkScope(model: model)) { _, _ in actionFeedback.invalidate() }
        .onChange(of: isCurrentPresentation) { _, visible in if !visible { actionFeedback.invalidate() } }
        .task(id: actionFeedback.message?.id) {
            guard let id = actionFeedback.message?.id else { return }
            try? await Task.sleep(for: .seconds(DetailActionFeedback.displayDuration))
            guard !Task.isCancelled else { return }
            actionFeedback.dismiss(messageID: id)
        }
        .onChange(of: item.mediaSources) { _, _ in updateSourceSelection() }
        .confirmationDialog(playedChange?.played == true ? "标记为已看？" : "标记为未看？", isPresented: Binding(get: { playedChange != nil }, set: { if !$0 { playedChange = nil } }), titleVisibility: .visible) {
            if let change = playedChange {
                Button(change.played ? "标记已看" : "标记未看") {
                    if model.connection?.id == change.connectionID,
                       model.detail?.id == change.item.id,
                       !model.detailLoading, !model.userStateBusy, !model.userStateNeedsRefresh,
                       model.canEditPlayedState, model.canSetPlayed(change.item) {
                        actionFeedback.begin(itemID: item.id, scope: HomeArtworkScope(model: model), action: .played(change.played))
                        model.setPlayed(change.item, played: change.played)
                        updateActionFeedback()
                    }
                    playedChange = nil
                }
                .disabled(model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh || !model.canEditPlayedState)
            }
            Button("取消", role: .cancel) { playedChange = nil }
        } message: {
            if let change = playedChange {
                Text(playedChangeMessage(change))
            }
        }
        // Keep the departing visual available for its removal transition, but
        // never retain imagery across connection/account/library boundaries.
        .opacity(HomeArtworkScope(model: model) == presentationScope ? 1 : 0)
        .allowsHitTesting(isCurrentPresentation)
        .accessibilityHidden(!isCurrentPresentation)
        .disabled(!isCurrentPresentation)
        .id(item.id)
    }

    private var controls: DetailHeroColumns.Controls {
        if item.isPlayable && (needsVersionChoice || item.mediaSources.count > 1) { return .versions }
        return item.type == "Series" || item.type == "Episode" ? .episodic : .film
    }

    private func cinematicInfo(width: CGFloat) -> some View {
        DetailHeroColumns(controls: controls, expandedOverview: overviewExpanded) {
            heading(width: width, cinematic: true)
            VStack(alignment: .leading, spacing: 10) {
                playbackActions
                userStateActions
            }
            .modifier(FilmHeroSupportingCopy(detail: true))
            VStack(alignment: .leading, spacing: 8) {
                metadata(cinematic: true)
                if item.isPlayable { playbackNotes }
                overview(cinematic: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Keep the targets measured by the moving fields stationary.
            .modifier(FilmHeroSupportingCopy(detail: true, slide: 0))
        }
        .background(BrowseNavigationFrame(id: "detail-hero-info"))
    }

    private func compactHeader(width: CGFloat) -> some View {
        let layout = width >= 540
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 26))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        let posterWidth = min(205, max(108, width * 0.22))
        return layout {
            MediaPosterContent(image: artwork.poster, pending: artwork.posterPending, item: item)
                .frame(width: posterWidth, height: posterWidth * 1.425)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shelfRefreshRegion(cornerRadius: 10)
                .accessibilityLabel("\(item.name) 海报")
            VStack(alignment: .leading, spacing: 10) {
                heading(width: width, cinematic: false)
                metadata(cinematic: false)
                playbackActions
                if item.isPlayable { playbackNotes }
                userStateActions
                overview(cinematic: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func overview(cinematic: Bool) -> some View {
        MediaOverviewView(connection: model.connection, item: item,
                          hideUnwatched: model.applicationPreferences.hideUnwatchedEpisodeOverview,
                          expanded: Binding(get: { overviewExpanded }, set: { overviewExpanded = $0 }),
                          isLoading: model.isLoadingPresentedDetailMetadata, cinematic: cinematic)
            .frame(maxWidth: 800, alignment: .leading)
            .shelfRefreshRegion()
    }

    private func heading(width: CGFloat, cinematic: Bool) -> some View {
        let number = item.type == "Episode" ? EpisodeDisplay.number(item, following: item.seriesName) : nil
        let titleIsNumber = item.type == "Episode" && EpisodeDisplay.distinctTitle(item, number: EpisodeDisplay.number(item)) == nil
        let heading = titleIsNumber ? number ?? item.name : item.name
        let context = [item.seriesName, titleIsNumber ? nil : number].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 5) {
            if item.type == "Episode", !context.isEmpty {
                Text(context)
                    .font(.headline).foregroundStyle(artwork.appearance.secondaryText)
            }
            Group {
                if cinematic {
                    FilmHeroTitle(name: heading, width: width, logo: titleIsNumber ? nil : artwork.titleArt,
                                  isLight: artwork.appearance.isLight, isDetail: true)
                        .movingTitle(for: item.id)
                } else {
                    Text(heading)
                        .font(.system(size: 33, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.disabled)
                        .focusable(false)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityAddTraits(.isHeader)
            .background(SeatSidebarGeometry(id: "detail-hero-title"))
            .shelfRefreshRegion()
        }
    }

    @ViewBuilder private func metadata(cinematic: Bool) -> some View {
        let facts = DetailHeroFacts(item: item, selectedID: selectedSourceID)
        if cinematic {
            FilmHeroMetadata(item: facts.film, isLight: artwork.appearance.isLight, detail: true)
                .background(SeatSidebarGeometry(id: "detail-hero-metadata"))
            let classifications = MediaDetailInformation.classifications(item)
            if !classifications.isEmpty {
                Text(classifications.joined(separator: "   ·   "))
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if !facts.headline.isEmpty {
            Text(facts.headline.joined(separator: "   ·   "))
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        } else if model.isLoadingPresentedDetailMetadata {
            DetailPlaceholderLine(width: 128, font: .system(size: 13))
        }
        if !facts.format.isEmpty {
            Text(facts.format.joined(separator: "   ·   "))
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(artwork.appearance.secondaryText)
                .lineLimit(2)
                .accessibilityIdentifier("detail-selected-format")
        }
    }

    @ViewBuilder private var playbackActions: some View {
        if item.isPlayable {
            let restart = model.detailStartsFromBeginning && item.type == "Episode"
            VStack(alignment: .leading, spacing: 8) {
                if (needsVersionChoice || item.mediaSources.count > 1) && hasSelectableVersion {
                    if (2...4).contains(item.mediaSources.count) {
                        PlaybackVersionStrip(sources: item.mediaSources, selectedIndex: sourceIndex, select: selectVersion)
                            .disabled(model.launchingPlayback || model.detailLoading)
                    } else {
                        versionMenu
                    }
                }
                HStack(spacing: 12) {
                    Button { play(fromBeginning: restart) } label: {
                        Label {
                            Text(restart ? "从头播放" : BrowsePresentation.playbackTitle(item))
                        } icon: {
                            // Reserve the same space while metadata or playback is pending.
                            if model.launchingPlayback || (model.detailLoading && !model.isToolbarRefreshing) {
                                ProgressView().controlSize(.small).accessibilityHidden(true)
                            } else {
                                Image(systemName: "play.fill").frame(width: 16)
                            }
                        }
                        .lineLimit(2).minimumScaleFactor(0.9)
                        .frame(maxWidth: .infinity)
                    }.buttonStyle(DetailPlayButtonStyle()).controlSize(.large)
                        .accessibilityIdentifier("detail-primary-play")
                        .background(SeatSidebarGeometry(id: "detail-primary-play"))
                        .shelfRefreshRegion()
                        .disabled(needsVersionChoice)
                    if item.userData.resumePositionTicks > 0 {
                        DetailPlaybackMenu(title: restart ? "继续播放" : "从头播放") { play(fromBeginning: !restart) }
                            .frame(width: 32, height: 32)
                            .background(SeatSidebarGeometry(id: "detail-more-playback"))
                            .disabled(needsVersionChoice)
                    }
                }
                .frame(maxWidth: controls.rawValue, alignment: .leading)
                .disabled(model.launchingPlayback || model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh)
            }
        } else if item.type == "Series" {
            if let candidate = model.seriesResumeCandidate {
                let title = seriesPlayTitle(candidate)
                let number = EpisodeDisplay.number(candidate, seasons: model.seasons)
                let name = EpisodeDisplay.distinctTitle(candidate, number: number)
                HStack(spacing: 10) {
                    Button { model.resumeWatching(candidate) } label: {
                        Label(title, systemImage: "play.fill")
                            .lineLimit(2).minimumScaleFactor(0.9)
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(DetailPlayButtonStyle()).controlSize(.large)
                        .accessibilityIdentifier("detail-primary-play")
                        .accessibilityLabel(["整剧播放", title, name].compactMap { $0 }.joined(separator: "，"))
                        .background(SeatSidebarGeometry(id: "detail-primary-play"))
                        .shelfRefreshRegion()
                        .disabled(model.launchingPlayback || model.resumeLoadingID != nil || model.seriesLoading || model.userStateBusy || model.userStateNeedsRefresh)
                    Button { revealEpisodes &+= 1 } label: {
                        Label("选集", systemImage: "list.bullet")
                    }
                    .buttonStyle(DetailSecondaryButtonStyle())
                    .fixedSize()
                    .accessibilityIdentifier("detail-choose-episode")
                    .help("前往分季与分集，保留当前预览")
                    .shelfRefreshRegion()
                }
                .frame(maxWidth: controls.rawValue, alignment: .leading)
                if let name {
                    Text("整剧播放 · \(name)").font(.callout).foregroundStyle(artwork.appearance.secondaryText)
                        .lineLimit(2)
                }
                if model.resumeLoadingID != nil { ProgressView("正在确认播放资源…").controlSize(.small) }
            } else if model.seriesLoading {
                RoundedRectangle(cornerRadius: 8).fill(artwork.appearance.placeholderFill)
                    .frame(width: 94, height: 32)
                    .accessibilityElement(children: .ignore).accessibilityLabel("正在确认可播放的分集")
            } else {
                Text("请在下方选择分集播放。").font(.callout).foregroundStyle(artwork.appearance.secondaryText)
            }
        }
    }

    private func seriesPlayTitle(_ candidate: MediaItem) -> String {
        var display = candidate
        display.parentIndexNumber = EpisodeDisplay.seasonNumber(candidate, seasons: model.seasons)
        return BrowsePresentation.playbackTitle(display)
    }

    private func selectVersion(_ id: String) {
        guard isCurrentPresentation, !model.detailLoading, !model.launchingPlayback,
              model.detail?.mediaSources == item.mediaSources,
              MediaDetailInformation.versionIndex(id: id, sources: item.mediaSources) != nil else { return }
        versionSelection.select(id)
    }

    private var versionMenu: some View {
        let selected = sourceIndex
        let choices = MediaDetailInformation.VersionChoice.all(item.mediaSources)
        let title = selected.map { choices[$0].caption } ?? "请选择播放版本"
        return Menu {
            ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                Button { if let id = choice.selectionID { selectVersion(id) } } label: {
                    if selected == index { Label(choice.caption, systemImage: "checkmark") }
                    else { Text(choice.caption) }
                }
                .disabled(choice.selectionID == nil)
            }
        } label: {
            DetailVersionMenuLabel(title: title)
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .modifier(ToolbarCapsuleBackground())
        .disabled(model.launchingPlayback || model.detailLoading)
        .accessibilityLabel("播放版本")
        .accessibilityValue(title)
        .accessibilityHint("选择要播放的版本")
        .accessibilityIdentifier("detail-version-menu")
        .help(title)
        .background(SeatSidebarGeometry(id: "detail-version-menu"))
        .shelfRefreshRegion()
    }

    private var playbackModeMenu: some View {
        let automatic = LocalPlaybackEngine.isAvailable ? "本地原画（无需转码）" : "自动（优先直放，按需转码）"
        let compatible = "兼容播放（服务器转码）"
        let selected = mode == .automatic ? automatic : compatible
        return Menu {
            Picker("播放方式", selection: $mode) {
                Text(automatic).tag(PlaybackMode.automatic)
                Text(compatible).tag(PlaybackMode.compatible)
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(mode == .automatic ? (LocalPlaybackEngine.isAvailable ? "本地原画" : "自动") : "兼容播放")
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
            }
            .lineLimit(1)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(DetailSecondaryButtonStyle())
        .frame(width: 98)
        .help("播放方式，\(selected)")
        .accessibilityLabel("播放方式")
        .accessibilityValue(selected)
        .accessibilityIdentifier("detail-playback-options")
    }

    @ViewBuilder private var playbackNotes: some View {
        if needsVersionChoice && !hasSelectableVersion {
            HStack {
                if item.requiresVersionReadback {
                    Text("需要从服务器重新读取可播放的版本。")
                } else {
                    Text(item.mediaSources.isEmpty ? "之前选择的版本已不可用。" : "服务器提供的版本标识无效、重复或需要额外的打开步骤。")
                }
                Button("重新读取") { model.showDetail(item) }.buttonStyle(.link).disabled(model.detailLoading)
            }.font(.caption).foregroundStyle(artwork.appearance.warningText)
        } else if needsVersionChoice {
            Text(item.mediaSources.count == 1
                 ? "之前选择的版本已不可用，请确认剩余版本再播放。"
                 : "各版本共用本机续播位置，请先确认播放版本。")
                .font(.caption).foregroundStyle(artwork.appearance.accentText)
        } else if item.mediaSources.isEmpty && (!model.detailLoading || model.isToolbarRefreshing) {
            // Keep the existing note's space while the refresh skeleton covers the header.
            Text("播放时将向服务器确认可用资源。").font(.caption).foregroundStyle(artwork.appearance.secondaryText)
        }
        if model.connection?.directPlayOnly == true {
            Label(LocalPlaybackEngine.isAvailable
                  ? "仅原画直放 · Mac 本地解码"
                  : "仅支持原画直放。请选择 H.264 视频和 AAC 音频的 MP4、M4V 或 MOV 版本。",
                  systemImage: "info.circle")
                .font(.caption).foregroundStyle(artwork.appearance.secondaryText)
        }
    }

    @ViewBuilder private var detailSections: some View {
        if item.type == "Series" {
            SeriesEpisodesView(model: model, series: item) { revealEpisodes &+= 1 }
        } else if item.type == "Episode", item.seriesID != nil {
            DetailEntryButton(model: model, item: item, kind: "episode-series", showsSeries: true,
                              accessibilityName: "查看全部分集", appearance: .action) { Text("查看全部分集") }
        }
        if !model.seriesPresentation.showsAll {
            // Credits and dates always belong to the item named in the header.
            // Preview-only information lives within the episode shelf.
            MediaDetailInformationView(model: model, people: item.people,
                streams: needsVersionChoice ? [] : MediaDetailInformation.streams(item: item, source: source),
                awaitsCredits: model.isLoadingPresentedDetailMetadata,
                awaitsStreams: model.isLoadingPresentedDetailMetadata && item.isPlayable && !needsVersionChoice,
                details: MediaDetailInformation.details(item: item, source: source),
                detailsTitle: item.type == "Series" ? "整剧资料" : "详细资料与媒体参数",
                expanded: Binding(get: { resourcesExpanded }, set: { resourcesExpanded = $0 }))
        }
    }

    private var userStateActions: some View {
        let canFavorite = model.canFavorite(item)
        let canSetPlayed = model.canSetPlayed(item)
        let isSeries = item.type == "Series"
        let favoriteTitle = isSeries
            ? (item.userData.isFavorite ? "取消整剧收藏" : "收藏整剧")
            : (item.userData.isFavorite ? "取消收藏" : "收藏")
        let playedTitle = isSeries
            ? (item.userData.played ? "标记整剧未看" : "标记整剧已看")
            : (item.userData.played ? "标记未看" : "标记已看")
        let buttons = Group {
            if canFavorite {
                Button {
                    actionFeedback.begin(itemID: item.id, scope: HomeArtworkScope(model: model), action: .favorite(!item.userData.isFavorite))
                    model.toggleFavorite(item)
                    updateActionFeedback()
                } label: {
                    Image(systemName: item.userData.isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 15, weight: .medium))
                }
                .buttonStyle(DetailSecondaryButtonStyle())
                .accessibilityLabel(favoriteTitle)
                .accessibilityIdentifier("detail-favorite-action")
                .help(isSeries ? "\(favoriteTitle)，同步到服务器" : (item.userData.isFavorite ? "取消服务器上的收藏" : "收藏到服务器，登录其他客户端时也可查看"))
                .disabled(model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh)
            }
            if canSetPlayed {
                Button {
                    playedChange = PlayedChangeConfirmation(item: item, played: !item.userData.played, connectionID: model.connection?.id)
                } label: {
                    Image(systemName: item.userData.played ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 15, weight: .medium))
                }
                .buttonStyle(DetailSecondaryButtonStyle())
                .accessibilityLabel(playedTitle)
                .accessibilityIdentifier("detail-played-action")
                .help(playedTitle + (isSeries ? "，更新整部剧集及其分集的观看状态" : "，更新服务器上的观看状态"))
                .disabled(model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh || !model.canEditPlayedState)
            }
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                buttons
                #if !SEAT_OFFLINE_DEMO
                if item.isPlayable && model.connection?.directPlayOnly != true {
                    playbackModeMenu
                        .disabled(model.launchingPlayback || model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh)
                }
                #endif
            }
            .frame(maxWidth: controls.rawValue, alignment: .leading)
            // The cinematic header aligns its content to the bottom. Give the
            // spinner and confirmation the same line even while idle, without
            // capping the height of longer errors or wrapped feedback.
            if canFavorite || canSetPlayed || model.detailUserStateBusy || model.userStateError != nil || actionFeedback.message != nil {
                VStack(alignment: .leading, spacing: 0) {
                    if model.detailUserStateBusy {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在同步…").font(.system(size: 11)).foregroundStyle(artwork.appearance.secondaryText)
                        }
                    } else if let message = model.userStateError {
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(.system(size: 11)).foregroundStyle(artwork.appearance.warningText)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("detail-user-state-error")
                    } else if let message = actionFeedback.message {
                        Label(message.text, systemImage: "checkmark.circle")
                            .font(.system(size: 11)).foregroundStyle(artwork.appearance.accentText)
                            .accessibilityIdentifier("detail-action-success")
                    }
                }
                .frame(minHeight: 16, alignment: .leading)
            }
            if model.userStateNeedsRefresh {
                HStack(spacing: 10) {
                    Text("需重新确认服务器状态后，才能继续播放或修改。")
                        .font(.system(size: 11)).foregroundStyle(artwork.appearance.secondaryText)
                    Button("重新读取状态") { model.refresh() }
                        .buttonStyle(.link)
                        .disabled(model.loading || model.userStateBusy)
                        .accessibilityIdentifier("detail-user-state-refresh")
                }
            }
            if canSetPlayed && !model.canEditPlayedState {
                Text("请先关闭此服务器的播放窗口，再修改观看状态。")
                    .font(.system(size: 10)).foregroundStyle(artwork.appearance.secondaryText)
            } else if !model.detailLoading && !canFavorite && !canSetPlayed {
                if item.userData.played || item.userData.isFavorite {
                    HStack {
                        if item.userData.isFavorite { Label("已收藏", systemImage: "heart.fill") }
                        if item.userData.played { Label("已看", systemImage: "checkmark.circle") }
                    }.font(.caption)
                }
                Text("此服务器暂不支持修改该条目的收藏和观看状态。")
                    .font(.system(size: 10)).foregroundStyle(artwork.appearance.secondaryText)
            }
        }
    }

    private func updateActionFeedback() {
        // Losing ownership while the request is still active isn't a confirmation.
        guard isCurrentPresentation, !model.userStateBusy || model.detailUserStateBusy else {
            actionFeedback.invalidate()
            return
        }
        actionFeedback.complete(item: model.detail ?? item, scope: HomeArtworkScope(model: model),
            isBusy: model.userStateBusy, error: model.userStateError, needsRefresh: model.userStateNeedsRefresh)
    }

    private func playedChangeMessage(_ change: PlayedChangeConfirmation) -> String {
        let isSeries = change.item.type == "Series"
        let scope = isSeries ? "整部《\(change.item.name)》及其分集" : "《\(change.item.name)》"
        if change.played {
            return "将\(scope)标记为已看，并同步到服务器。服务器可能调整续播位置。"
        }
        let effect = isSeries ? "整剧及各集的续播位置将被清除。" : "该条目的续播位置将被清除。"
        return "将\(scope)标记为未看，并同步到服务器。\(effect)"
    }

    private func play(fromBeginning: Bool) {
        guard isCurrentPresentation, !needsVersionChoice, model.detail?.mediaSources == item.mediaSources else { return }
        model.requestPlayback(item, mode: model.connection?.directPlayOnly == true ? .automatic : mode, mediaSourceID: selectedSourceID.isEmpty ? nil : selectedSourceID, fromBeginning: fromBeginning)
    }

    private func updateSourceSelection() {
        versionSelection.update(sources: item.mediaSources)
    }
}
