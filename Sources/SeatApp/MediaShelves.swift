import SwiftUI
import SeatCore

/// One reading surface for the entire scroll viewport. The precomputed hero
/// field has bounded luminance, so it can carry captions without a plate per
/// label. Older, unbounded detail washes need a single dark veil instead.
struct BrowseReadingSurface: View {
    let appearance: DetailArtworkAppearance

    var body: some View {
        GeometryReader { size in
            if let field = appearance.colorField {
                let paper = appearance.isLight ? Color(white: 0.95) : SeatStyle.background
                Image(nsImage: field).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size.size.width, height: size.size.height, alignment: .top)
                    .clipped()
                    .overlay(LinearGradient(stops: [
                        .init(color: paper.opacity(0.16), location: 0),
                        .init(color: paper.opacity(0.66), location: 0.5),
                        .init(color: paper, location: 1)
                    ], startPoint: .top, endPoint: .bottom))
            } else {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.57), location: 0),
                    .init(color: .black.opacity(0.5), location: 0.16),
                    .init(color: .black.opacity(0.59), location: 0.45),
                    .init(color: .clear, location: 0.82)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct RecentSearchBar: View {
    let terms: [String]
    let submit: (String) -> Void
    let remove: (String?) -> Void

    private enum Control: Hashable { case edit, clear, term(String) }
    @State private var editing = false
    @FocusState private var focused: Control?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Text("历史记录").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if editing {
                    control(.clear, "search-history-clear", "清除所有搜索记录", action: {
                        editing = false
                        remove(nil)
                    }) {
                        Text("全部删除").foregroundStyle(.red).frame(height: 28)
                    }
                }
                // Keep the rightmost target non-destructive even on a double click.
                control(.edit, editing ? "search-history-done" : "search-history-edit",
                        editing ? "完成编辑" : "编辑搜索历史", action: { editing.toggle() }) {
                    if editing {
                        Text("完成").frame(minWidth: 28, minHeight: 28)
                    } else {
                        Image(systemName: "trash").foregroundStyle(.secondary)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                }
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(Array(terms.enumerated()), id: \.element) { index, term in
                            chip(term, at: index).id(Control.term(term))
                        }
                    }
                    .padding(.horizontal, 3).padding(.vertical, 4)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: focused) { _, target in
                    if let target, case .term = target { proxy.scrollTo(target) }
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                    guard isEnabled, case let .term(term) = focused, let index = terms.firstIndex(of: term),
                          key.modifiers.intersection([.shift, .control, .option, .command]).isEmpty else { return .ignored }
                    let next = index + (key.key == .leftArrow ? -1 : 1)
                    guard terms.indices.contains(next) else { return .ignored }
                    focused = .term(terms[next])
                    return .handled
                }
            }
        }
    }

    private func chip(_ term: String, at index: Int) -> some View {
        let text = Text(verbatim: term).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180)
        return HStack(spacing: 0) {
            if editing {
                text.padding(.leading, 11).accessibilityHidden(true)
                control(.term(term), "search-history-remove-\(index)", "移除搜索记录 \(term)", action: {
                    if terms.count == 1 { editing = false }
                    remove(term)
                }) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 28, height: 30).contentShape(Rectangle())
                }
            } else {
                control(.term(term), "search-history-repeat-\(index)", "搜索 \(term)", action: { submit(term) }) {
                    text.padding(.horizontal, 11).frame(height: 30).contentShape(Rectangle())
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(term)
    }

    private func control<Label: View>(_ target: Control, _ id: String, _ title: String,
                                     action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action, label: label)
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityIdentifier(id)
            .focusable()
            .focused($focused, equals: target)
            .onKeyPress(keys: [.return, .space], phases: .down) { key in
                guard isEnabled, focused == target,
                      key.modifiers.intersection([.shift, .control, .option, .command]).isEmpty else { return .ignored }
                action()
                return .handled
            }
    }
}

enum MediaDisplayMode: String {
    case posters, list

    func columns(_ size: PosterSize, continuing: Bool = false) -> [GridItem] {
        if self == .list { return [GridItem(.flexible(minimum: 0), alignment: .leading)] }
        return [GridItem(.adaptive(minimum: continuing ? 230 : size.gridMinimum,
                                   maximum: continuing ? 340 : size.gridMaximum),
                         spacing: 18, alignment: .top)]
    }

    var rowSpacing: CGFloat { self == .list ? 8 : 22 }

    func columnCount(width: CGFloat, minimum: CGFloat) -> Int {
        self == .list ? 1 : max(1, Int((max(0, width) + 18) / (minimum + 18)))
    }
}

/// The unloaded card has the same aspect ratio and caption metrics as the
/// poster. Only visible placeholders belong in the refresh snapshot.
private struct PosterReservation: View {
    let visible: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if visible {
                RoundedRectangle(cornerRadius: 9).fill(ShelfRefreshSkeleton.fill)
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .shelfRefreshRegion(cornerRadius: 9)
            } else {
                Color.clear.aspectRatio(2 / 3, contentMode: .fit)
            }
            VStack(spacing: 3) {
                Text(verbatim: " ").font(.system(size: 12, weight: .semibold))
                Text(verbatim: " ").font(.system(size: 11))
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Use the same column breakpoints and row height before and after scrolling.
struct HomeLibraryTiles<Content: View>: View {
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
            content(56)
        }
    }
}

/// Keep the original document height while a shelf is far below the fold.
/// Once visited, keep its actual scroll view, images and keyboard targets.
struct HomeShelf<Content: View>: View {
    enum Section {
        case posters(width: CGFloat)
        case libraries(count: Int)
    }

    let section: Section
    @ViewBuilder let content: () -> Content
    @State private var reached = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    var body: some View {
        if reached || voiceOver || switchControl || NSApp.isFullKeyboardAccessEnabled {
            content().onAppear { reached = true }
        } else {
            reservation
                .hidden()
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: Bool.self) { pane in
                    guard let viewport = pane.bounds(of: .scrollView(axis: .vertical)) else { return true }
                    // Prepare the next row as the user approaches its heading.
                    return viewport.maxY >= -80
                } action: { nearby in
                    if nearby { reached = true }
                }
        }
    }

    @ViewBuilder private var reservation: some View {
        switch section {
        case .posters(let width):
            PosterReservation(visible: false).frame(width: width).padding(.bottom, 6)
        case .libraries(let count):
            HomeLibraryTiles { height in
                ForEach(0..<count, id: \.self) { _ in Color.clear.frame(height: height) }
            }
        }
    }
}

/// One page advances to the first clipped item. The final page may be
/// right-aligned by the native scroll view and need not start on a whole cell.
struct ShelfPage {
    let previous: Int?
    let next: Int?

    init(offset: CGFloat, width: CGFloat, count: Int, cardWidth: CGFloat, spacing: CGFloat) {
        let stride = cardWidth + spacing
        guard count > 1, width > 0, width.isFinite, cardWidth > 0, stride > 0, stride.isFinite, offset.isFinite else {
            previous = nil
            next = nil
            return
        }
        let maximum = max(0, CGFloat(count) * stride - spacing - width)
        let x = min(maximum, max(0, offset))
        let page = max(1, Int((width + spacing) / stride))
        let start = Int((x / stride).rounded(.up))
        previous = x > 1 ? max(0, start - page) : nil
        next = x + 1 < maximum ? min(count - 1, max(Int(x / stride) + 1, Int((x + width + spacing) / stride))) : nil
    }
}

private struct ShelfBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// Keep the trackpad's native momentum and read the actual content position
/// for the arrow buttons. No per-frame scroll state is sent up to SeatRootView.
struct MediaShelf<Card: View>: View {
    let items: [MediaItem]
    let cardWidth: CGFloat
    let continuing: Bool
    @ViewBuilder let card: (MediaItem) -> Card
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    private var spacing: CGFloat { continuing ? 16 : 18 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(items) { item in
                        card(item).frame(width: cardWidth).id(item.id)
                    }
                }
                // The clip view rounds to backing pixels. Let bottom padding
                // absorb that rounding instead of shrinking a 16:9 thumbnail.
                .fixedSize(horizontal: false, vertical: continuing)
                .padding(.bottom, continuing ? 4 : 6)
                // All cards in this rail share the same horizontal and vertical
                // scroll clips. Resolve their refresh anchors together.
                .shelfRefreshGrid()
                .anchorPreference(key: ShelfBoundsKey.self, value: .bounds) { $0 }
            }
            .scrollIndicators(.hidden)
            .overlayPreferenceValue(ShelfBoundsKey.self) { bounds in
                if let bounds, hovered {
                    GeometryReader { viewport in
                        let page = ShelfPage(offset: -viewport[bounds].minX, width: viewport.size.width,
                                             count: items.count, cardWidth: cardWidth, spacing: spacing)
                        HStack {
                            if let index = page.previous { arrow(index, backward: true, proxy: proxy) }
                            Spacer(minLength: 0)
                            if let index = page.next { arrow(index, backward: false, proxy: proxy) }
                        }
                        .padding(.horizontal, 5)
                        .frame(height: continuing ? cardWidth / ContinueCard.imageAspectRatio : cardWidth * 3 / 2)
                    }
                    .transition(.opacity)
                }
            }
            .onHover { inside in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { hovered = inside }
            }
        }
    }

    private func arrow(_ index: Int, backward: Bool, proxy: ScrollViewProxy) -> some View {
        Button {
            guard items.indices.contains(index) else { return }
            withAnimation(reduceMotion ? nil : .timingCurve(SeatMotion.posterCurve, duration: 0.32)) {
                proxy.scrollTo(items[index].id, anchor: .leading)
            }
        } label: {
            Image(systemName: backward ? "chevron.left" : "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(.black.opacity(0.64), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(backward ? "上一页" : "下一页")
        .accessibilityLabel(backward ? "上一页" : "下一页")
    }
}

struct ShelfLink: View {
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium))
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(color)
            .frame(minHeight: HomeHeroCarousel.shelfHeadingHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(title)
    }
}

private struct ArtworkStatus: View {
    let item: MediaItem
    var showRating = true

    var body: some View {
        ZStack {
            if item.userData.isFavorite || item.userData.played {
                HStack(spacing: 5) {
                    Spacer(minLength: 0)
                    if item.userData.isFavorite {
                        Image(systemName: "heart.fill").foregroundStyle(Color(red: 1, green: 0.29, blue: 0.32))
                    }
                    if item.userData.played {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(.black, .white)
                    }
                }
                .font(.system(size: 14, weight: .semibold))
                .shadow(color: .black.opacity(0.75), radius: 2, y: 1)
                .padding(8).frame(maxHeight: .infinity, alignment: .top)
            }
            if showRating, let score = item.communityRating {
                Text(score, format: .number.precision(.fractionLength(1)))
                    .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(.black.opacity(0.67), in: UnevenRoundedRectangle(topLeadingRadius: 8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct ArtworkEdge: ViewModifier {
    let radius: CGFloat
    let highlighted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.clipShape(shape)
            .overlay {
                shape.strokeBorder(highlighted ? Color.primary.opacity(0.8) : .primary.opacity(0.09),
                                   lineWidth: highlighted ? 2 : 0.75)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: highlighted)
            .shelfRefreshRegion(cornerRadius: radius)
    }
}

/// Mount the native search editor before the grid fills the window. Only
/// the opening recommendations of a new visit need this work. Submissions,
/// shared lists and an existing scroll position always have their real rows.
struct RecommendationGrid: View {
    let model: ApplicationModel
    let items: [MediaItem]
    let size: PosterSize
    let caption: Color
    let visit: UUID
    let restoring: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.isEnabled) private var enabled
    private final class Opening {
        var visit: UUID?
    }
    @State private var opening = Opening()
    @State private var limit = 0

    // Give the lazy grid exactly one child per item, even while a
    // reservation is replaced. A new batch only changes its own tiles.
    private struct Tile: View {
        let model: ApplicationModel
        let item: MediaItem
        let caption: Color
        let filled: Bool

        var body: some View {
            if filled {
                DetailEntryButton(model: model, item: item, kind: "search") {
                    MovieCard(model: model, item: item, caption: caption)
                }
            } else {
                PosterReservation(visible: true)
            }
        }
    }

    private struct Pass: Equatable {
        let visit: UUID
        let count: Int
        let limit: Int
        let enabled: Bool
        let immediate: Bool
    }

    var body: some View {
        let mode = MediaDisplayMode.posters
        let immediate = voiceOver || switchControl || NSApp.isFullKeyboardAccessEnabled || model.isToolbarRefreshing
            || (opening.visit == nil ? restoring : opening.visit != visit)
        let pass = Pass(visit: visit, count: items.count, limit: limit, enabled: enabled, immediate: immediate)
        LazyVGrid(columns: mode.columns(size), alignment: .leading, spacing: mode.rowSpacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Tile(model: model, item: item, caption: caption, filled: immediate || index < limit)
            }
        }
        .shelfRefreshGrid()
        .background(BrowseViewProbe(identifier: "search-results-grid"))
        .task(id: pass) {
            guard !Task.isCancelled, pass.limit != .max else { return }
            if pass.immediate || pass.limit >= pass.count {
                limit = .max
                return
            }
            guard pass.enabled else { return }
            if opening.visit == nil { opening.visit = visit }
            // The grid can mount before the toolbar has installed its field
            // editor. Give the pending focus work a turn before starting the
            // first batch's timer. Don't add a delay to later batches.
            if pass.limit == 0 {
                await Task.yield()
                guard !Task.isCancelled else { return }
            }
            // Schedule from the previous layout, never queue several batches
            // while the editor or the first frame is still busy.
            try? await Task.sleep(for: .milliseconds(12))
            guard !Task.isCancelled else { return }
            let next = pass.limit + 4
            limit = next >= pass.count ? .max : next
        }
    }
}

struct MovieCard: View {
    // Artwork invalidation belongs to MediaPoster. The current item already
    // carries the title, rating, progress and favorite state for this card.
    let model: ApplicationModel
    let item: MediaItem
    var mode: MediaDisplayMode = .posters
    var caption: Color
    var seasons: SeriesPosterGrid.Seasons?
    var loadArtworkOn: BrowseDestination?
    @State private var hovered = false

    var body: some View {
        let list = mode == .list
        let layout = list ? AnyLayout(HStackLayout(spacing: 15))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
        layout {
            MediaPoster(model: model, item: item, previewKind: .poster, loadOn: loadArtworkOn)
                .aspectRatio(2 / 3, contentMode: .fit)
                .frame(width: list ? 74 : nil)
                .overlay(alignment: .bottomTrailing) {
                    if let seasons {
                        Label("\(seasons.choices.count) 季", systemImage: "square.stack.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 5)
                            .background(.black.opacity(0.68), in: Capsule())
                            .padding(8).accessibilityHidden(true)
                    } else {
                        ArtworkStatus(item: item)
                    }
                }
                .modifier(ArtworkEdge(radius: 9, highlighted: hovered))
            VStack(alignment: .leading, spacing: list ? 7 : 3) {
                Text(seasons?.title ?? BrowsePresentation.posterTitle(item))
                    .font(.system(size: list ? 15 : 12, weight: .semibold))
                    .lineLimit(list ? 2 : 1).shelfRefreshRegion()
                HStack(spacing: 8) {
                    if seasons != nil {
                        Text("选择季")
                        Image(systemName: "chevron.down").font(.caption2)
                    } else {
                        Text(BrowsePresentation.posterSubtitle(item))
                    }
                    if seasons == nil, item.durationSeconds >= 60 && (list || item.type != "Episode") {
                        Text("\(Int(item.durationSeconds / 60)) 分钟")
                    }
                    if list, !item.genres.isEmpty {
                        Text(item.genres.prefix(3).joined(separator: " · "))
                    }
                }
                .lineLimit(1)
                .font(.system(size: list ? 12 : 11)).foregroundStyle(caption)
                if list, item.type != "Episode", let overview = item.overview, !overview.isEmpty {
                    Text(overview).font(.callout).lineSpacing(3).lineLimit(2).foregroundStyle(caption)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, list ? 0 : 4)
            if list {
                Image(systemName: "chevron.right").font(.callout.weight(.medium))
                    .foregroundStyle(caption).padding(.trailing, 10)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .help(seasons.map { "\($0.title) · 选择季" } ?? BrowsePresentation.detailName(item))
    }
}

struct ContinueCard: View {
    static let imageAspectRatio: CGFloat = 16 / 9

    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let kind: String
    var appearance: DetailArtworkAppearance = .neutral

    var body: some View {
        ContinueCardContent(model: model, item: item, kind: kind, caption: appearance.secondaryText,
                            compatibilityMode: model.connection?.compatibilityMode == true,
                            isLoading: model.resumeLoadingID == item.id,
                            resumeDisabled: model.launchingPlayback || model.resumeLoadingID != nil ||
                                model.userStateBusy || model.userStateNeedsRefresh)
            .equatable()
    }
}

// Keep the live playback subscription above this boundary. Compare the entire
// item so progress, artwork sources and same-ID metadata edits still propagate.
private struct ContinueCardContent: View, Equatable {
    let model: ApplicationModel
    let item: MediaItem
    let kind: String
    let caption: Color
    let compatibilityMode: Bool
    let isLoading: Bool
    let resumeDisabled: Bool
    @State private var hovered = false
    @FocusState private var resumeFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var emphasized: Bool { hovered || resumeFocused }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.kind == rhs.kind && lhs.caption == rhs.caption &&
            lhs.compatibilityMode == rhs.compatibilityMode && lhs.isLoading == rhs.isLoading &&
            lhs.resumeDisabled == rhs.resumeDisabled && lhs.item == rhs.item
    }

    var body: some View {
        let title = BrowsePresentation.posterTitle(item)
        let resumeHelp = item.type == "Series"
            ? "继续观看 \(title)，自动定位续播集，无法确定时打开详情选集"
            : "继续观看 \(title)"
        let status = BrowsePresentation.continueStatus(item, compatibilityMode: compatibilityMode)
        VStack(alignment: .leading, spacing: 0) {
            Button { model.resumeWatching(item) } label: {
                MediaPoster(model: model, item: item, role: .landscape, previewKind: .continuing)
                    .aspectRatio(ContinueCard.imageAspectRatio, contentMode: .fit)
                    .overlay { ArtworkStatus(item: item, showRating: false) }
                    .overlay(alignment: .bottom) { clock(status) }
                    .overlay {
                        if isLoading {
                            ProgressView().padding(12).background(.regularMaterial, in: Circle())
                        } else {
                            Image(systemName: item.type == "Series" ? "play.rectangle.fill" : "play.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(.white)
                                .background(Color.black.opacity(0.48), in: RoundedRectangle(cornerRadius: item.type == "Series" ? 5 : 16))
                                .shadow(color: .black.opacity(0.55), radius: 5, y: 2)
                                .scaleEffect(emphasized ? 1.38 : 1)
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: emphasized)
                                .accessibilityHidden(true)
                        }
                    }
                    .modifier(ArtworkEdge(radius: 10, highlighted: emphasized))
            }
            .buttonStyle(.plain)
            .focused($resumeFocused)
            .onHover { hovered = $0 }
            .accessibilityLabel("继续观看 \(title)，\(status.subtitle)")
            .accessibilityValue(status.progressClock ?? "")
            .accessibilityIdentifier("resume-\(item.id)")
            .help(resumeHelp)
            .accessibilityHint(item.type == "Series" ? "无法确定时打开详情选集" : "")
            .disabled(resumeDisabled)
            DetailEntryButton(model: model, item: item, kind: kind) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).shelfRefreshRegion()
                    Text(status.subtitle)
                        .font(.system(size: 11)).lineLimit(1).foregroundStyle(caption).shelfRefreshRegion()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 5)
                .frame(minHeight: HomeHeroCarousel.continuingCaptionHeight).contentShape(Rectangle())
            }
            .help(item.type == "Series" ? "查看 \(item.name) 详情与分集" : "查看 \(BrowsePresentation.detailName(item)) 详情")
        }
    }

    @ViewBuilder private func clock(_ status: BrowsePresentation.ContinueStatus) -> some View {
        if status.progress > 0 {
            VStack(spacing: 6) {
                if let text = status.progressClock {
                    Text(text).font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white).shadow(color: .black, radius: 2)
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 9)
                }
                GeometryReader { geometry in
                    Capsule().fill(.white.opacity(0.36))
                    Capsule().fill(SeatStyle.accent).frame(width: geometry.size.width * status.progress)
                }
                .frame(height: 3).padding(.horizontal, 9)
            }
            .padding(.top, 22).padding(.bottom, 7)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.81)], startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
