import SwiftUI
import SeatCore

enum MediaDetailInformation {
    struct Field: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    private static let genreLabels = [
        "action": "动作", "adventure": "冒险", "animation": "动画", "comedy": "喜剧",
        "crime": "犯罪", "documentary": "纪录片", "drama": "剧情", "family": "家庭",
        "fantasy": "奇幻", "history": "历史", "horror": "恐怖", "music": "音乐",
        "mystery": "悬疑", "romance": "爱情", "science fiction": "科幻", "sci-fi": "科幻",
        "thriller": "惊悚", "war": "战争", "western": "西部", "tv movie": "电视电影",
        "action & adventure": "动作冒险", "sci-fi & fantasy": "科幻奇幻", "other": "其他"
    ]

    private static func genres(_ genres: [String]) -> String {
        var labels: [String] = []
        for genre in genres {
            let name = genre.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = genreLabels[name.lowercased()] ?? name
            if !label.isEmpty, !labels.contains(label) { labels.append(label) }
        }
        if labels.count > 1 { labels.removeAll { $0 == "其他" } }
        return labels.joined(separator: " · ")
    }

    static func year(_ item: MediaItem) -> String? {
        item.productionYear.flatMap { $0 > 0 ? String($0) : nil } ?? item.premiereDate?.formatted(.iso8601.year())
    }

    static func duration(_ item: MediaItem) -> String? {
        guard item.durationSeconds > 0 else { return nil }
        return item.durationSeconds >= 60 ? "\(Int(item.durationSeconds / 60)) 分钟" : durationText(item.durationSeconds)
    }

    static func classifications(_ item: MediaItem) -> [String] {
        [genres(item.genres), item.officialRating]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func headline(_ item: MediaItem) -> [String] {
        let rating = item.communityRating.map { "★ " + $0.formatted(.number.precision(.fractionLength(1))) }
        return [year(item), rating, duration(item)].compactMap { $0 } + classifications(item)
    }

    private static func resolution(_ stream: MediaStream) -> String? {
        guard let w = stream.width, let h = stream.height, w > 0, h > 0 else { return nil }
        return "\(w) × \(h)"
    }

    /// Only a single matching source can identify a cut or its stream list.
    static func versionIndex(id: String, sources: [MediaSource]) -> Int? {
        guard let index = sources.firstIndex(where: { $0.id == id }),
              MediaServerClient.isPlaybackCandidate(sources[index]),
              !sources.dropFirst(index + 1).contains(where: { $0.id == id }) else { return nil }
        return index
    }

    private static func versionLabel(_ source: MediaSource) -> String {
        let name = source.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let container = source.container?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let words = name.uppercased().split { !$0.isLetter && !$0.isNumber }
        let label: String
        if name.isEmpty { label = container.isEmpty ? "媒体资源" : container }
        else if container.isEmpty || name.uppercased() == container || words.contains(Substring(container)) ||
                    name.uppercased().hasSuffix("." + container) {
            label = name
        } else { label = "\(name) · \(container)" }
        return label
    }

    static func versionTitle(_ source: MediaSource) -> String {
        let label = versionLabel(source)
        let video = source.mediaStreams?.first { $0.type == "Video" }
        if let video, let format = resolution(video) {
            let pattern = #"(?<![0-9])"# + format.replacingOccurrences(of: " × ", with: #"\s*[×xX]\s*"#) + #"(?![0-9])"#
            return label.range(of: pattern, options: .regularExpression) == nil ? "\(label) · \(format)" : label
        }
        let display = video?.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return display.isEmpty || label.localizedCaseInsensitiveContains(display) ? label : "\(label) · \(display)"
    }

    /// Use the encoded frame, not a filename guess. Scope releases often omit
    /// letterboxing (for example, a 1920 × 816 encode of a 1080p master).
    private static func pictureClass(_ video: MediaStream) -> String? {
        guard let width = video.width, let height = video.height, width > 0, height > 0 else { return nil }
        switch (width, height) {
        case (3840, 1440...2160), (4096, 1440...2160): return "4K"
        case (1920, 720...1080): return "1080p"
        case (1280, 480...720): return "720p"
        default: return resolution(video)
        }
    }

    static func codecName(_ stream: MediaStream?) -> String? {
        guard let name = stream?.codec?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !name.isEmpty else { return nil }
        switch name {
        case "H264", "AVC": return "H.264"
        case "H265", "H.265": return "HEVC"
        default: return name
        }
    }

    /// Facts come exclusively from this source, even if the parent item has
    /// more complete technical metadata or the name contains a different codec.
    private static func comparison(_ source: MediaSource) -> String {
        let video = source.mediaStreams?.first { $0.type == "Video" }
        let display = video?.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let picture = video.flatMap(pictureClass) ?? display
        var facts = picture.isEmpty ? [] : [picture]
        if let codec = codecName(video) {
            // A display title can be the only resolution hint and already
            // contain the codec, sometimes under its alternate spelling.
            let normalized = picture.uppercased().replacingOccurrences(of: ".", with: "")
            let aliases: [String]
            switch codec {
            case "H.264": aliases = ["H264", "AVC"]
            case "HEVC": aliases = ["H265", "HEVC"]
            default: aliases = [codec.replacingOccurrences(of: ".", with: "")]
            }
            if !aliases.contains(where: { normalized.contains($0) }) { facts.append(codec) }
        }
        if let size = source.size, size > 0 {
            facts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        } else if let ticks = source.runTimeTicks, ticks > 0 {
            facts.append(durationText(Double(ticks) / 10_000_000))
        }
        return facts.joined(separator: " · ")
    }

    struct VersionChoice {
        let title: String
        let summary: String
        let selectionID: String?
        let caption: String

        /// A quality tier can describe several different encoded frame sizes.
        /// Index dimensions and ambiguous source IDs once per set of choices.
        static func all(_ sources: [MediaSource]) -> [VersionChoice] {
            var sizes: [String: Set<String>] = [:]
            var counts: [String: Int] = [:]
            let frames = sources.map { source -> (tier: String, size: String)? in
                counts[source.id, default: 0] += 1
                guard let video = source.mediaStreams?.first(where: { $0.type == "Video" }),
                      let tier = MediaDetailInformation.pictureClass(video),
                      let size = MediaDetailInformation.resolution(video), tier != size else { return nil }
                sizes[tier, default: []].insert(size)
                return (tier, size)
            }
            return sources.indices.map { index in
                let source = sources[index]
                let size = frames[index].flatMap { (sizes[$0.tier]?.count ?? 0) > 1 ? $0.size : nil }
                let available = counts[source.id] == 1 && MediaServerClient.isPlaybackCandidate(source)
                return VersionChoice(source: source, index: index, available: available, size: size)
            }
        }

        private init(source: MediaSource, index: Int, available: Bool, size: String?) {
            let label = MediaDetailInformation.versionLabel(source)
            selectionID = available ? source.id : nil
            guard available else {
                title = label
                summary = "不可用"
                caption = "版本 \(index + 1) · \(label) · 不可用"
                return
            }
            let facts = MediaDetailInformation.comparison(source)
            let audio = source.mediaStreams?.filter { $0.type == "Audio" } ?? []
            let preferred = audio.count == 1 ? audio : audio.filter { $0.isDefault == true }
            let codec = MediaDetailInformation.codecName(preferred.count == 1 ? preferred.first : nil).flatMap {
                label.localizedCaseInsensitiveContains($0) ? nil : $0
            }
            title = facts.isEmpty ? label : facts
            summary = [size, facts.isEmpty ? nil : label, codec].compactMap { $0 }.joined(separator: " · ")
            var parts = ["版本 \(index + 1)", title, summary]
            if (source.size ?? 0) > 0, let ticks = source.runTimeTicks, ticks > 0 {
                parts.append(durationText(Double(ticks) / 10_000_000))
            }
            caption = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    static func details(item: MediaItem, source: MediaSource?) -> [Field] {
        var fields: [Field] = []
        if let date = item.premiereDate {
            let label = item.type == "Movie" ? "上映日期" : "首播日期"
            fields.append(Field(label: label, value: date.formatted(.iso8601.year().month().day().dateSeparator(.dash))))
        }
        guard let id = source?.id, let index = versionIndex(id: id, sources: item.mediaSources) else { return fields }
        let source = item.mediaSources[index]
        fields.append(Field(label: "版本", value: versionTitle(source)))
        if let container = source.container, !container.isEmpty {
            fields.append(Field(label: "封装格式", value: container.uppercased()))
        }
        if let ticks = source.runTimeTicks, ticks > 0 {
            fields.append(Field(label: "版本时长", value: durationText(Double(ticks) / 10_000_000)))
        }
        if let size = source.size, size > 0 {
            fields.append(Field(label: "文件大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))
        }
        return fields
    }

    private static let creditLabels = [
        "actor": "演员", "director": "导演", "writer": "编剧", "screenplay": "编剧",
        "producer": "制片人", "executive producer": "执行制片人", "composer": "作曲",
        "original music composer": "原创音乐", "editor": "剪辑", "gueststar": "客串",
        "guest star": "客串", "director of photography": "摄影指导", "cinematographer": "摄影",
        "art director": "艺术指导", "production design": "美术设计", "costume design": "服装设计",
        "creator": "主创", "narrator": "旁白", "voice": "配音"
    ]

    static func creditRole(_ credit: MediaCredit) -> String? {
        let role = credit.role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let type = credit.type?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = role.isEmpty ? type : role
        if !role.isEmpty && type.lowercased() == "actor" {
            return role.hasPrefix("饰") ? role : "饰 " + role
        }
        if let localized = creditLabels[label.lowercased()] { return localized }
        return label.isEmpty ? nil : label
    }

    struct Credit {
        var person: MediaCredit
        let name: String
        var roles: [String]

        var initials: String {
            let parts = name.split(whereSeparator: { $0.isWhitespace || $0 == "·" })
            if let first = parts.first?.first, let last = parts.last?.first, parts.count > 1 {
                return "\(first)\(last)".uppercased()
            }
            return String(name.prefix(2))
        }
    }

    static func credits(_ people: [MediaCredit]) -> [Credit] {
        struct Identity: Hashable { let id, name: String }
        var index: [Identity: Int] = [:]
        var result: [Credit] = []
        for person in people {
            guard let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            let identity = person.personID.map { Identity(id: $0, name: name) }
            let role = creditRole(person)
            if let identity, let i = index[identity] {
                if let role, !result[i].roles.contains(role) { result[i].roles.append(role) }
                if result[i].person.portraitSource == nil, person.portraitSource != nil { result[i].person = person }
            } else {
                if let identity { index[identity] = result.count }
                result.append(Credit(person: person, name: name, roles: [role].compactMap { $0 }))
            }
        }
        return result
    }

    static func kind(_ stream: MediaStream) -> String? {
        ["Video": "视频", "Audio": "音频", "Subtitle": "字幕"][stream.type ?? ""]
    }

    /// Count only tracks resolved for the displayed version.
    static func streamSummary(_ streams: [MediaStream]) -> String {
        let counts = Dictionary(grouping: streams.compactMap(kind), by: { $0 })
        return ["视频", "音频", "字幕"].compactMap { name in
            counts[name].map { "\(name) \($0.count)" }
        }.joined(separator: " · ")
    }

    static func fields(_ stream: MediaStream) -> [Field] {
        var fields: [Field] = []
        func add(_ label: String, _ value: String?) {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            fields.append(.init(label: label, value: value))
        }
        if let index = stream.index, index >= 0 { add("轨道编号", "\(index)") }
        add("标题", stream.displayTitle)
        add("内嵌标题", stream.title)
        add("语言", stream.language)
        add("编码", stream.codec?.uppercased())
        add("配置文件", stream.profile)
        add("分辨率", resolution(stream))
        add("宽高比", stream.aspectRatio)
        if let rate = stream.frameRate ?? stream.averageFrameRate, rate.isFinite, rate > 0 {
            add("帧率", rate.formatted(.number.precision(.fractionLength(0...3))))
        }
        if let depth = stream.bitDepth, depth > 0 { add("位深度", "\(depth)") }
        add("色域", stream.colorSpace)
        add("声道布局", stream.channelLayout)
        if let count = stream.channels, count > 0 { add("声道数", "\(count)") }
        if let rate = stream.sampleRate, rate > 0 { add("采样率", "\(rate) Hz") }
        if let rate = stream.bitRate, rate > 0 { add("比特率", "\(rate) bit/s") }
        if stream.isDefault == true { add("默认", "是") }
        if stream.type == "Subtitle" {
            if let external = stream.isExternal { add("来源", external ? "外挂" : "内嵌") }
            if stream.isForced == true { add("强制字幕", "是") }
        }
        return fields
    }

    static func streams(item: MediaItem, source: MediaSource?) -> [MediaStream] {
        // An item-level stream list may refer to a different cut of a multi-version movie.
        var sourceStreams: [MediaStream]?
        if let source {
            guard let index = versionIndex(id: source.id, sources: item.mediaSources) else { return [] }
            sourceStreams = item.mediaSources[index].mediaStreams
        }
        let streams = sourceStreams ?? (item.mediaSources.count <= 1 ? item.mediaStreams : [])
        return streams.filter { kind($0) != nil }
    }
}

/// Keep every choice in reach without a second menu or a horizontal scroll.
/// Only an explicit selection can enable playback, even for mixed lists.
struct PlaybackVersionStrip: View {
    let sources: [MediaSource]
    let selectedIndex: Int?
    let select: (String) -> Void
    @Environment(\.detailArtworkAppearance) private var appearance

    var body: some View {
        let choices = MediaDetailInformation.VersionChoice.all(sources)
        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach(0..<((choices.count + 1) / 2), id: \.self) { row in
                GridRow {
                    option(choices[row * 2], at: row * 2)
                    if row * 2 + 1 < choices.count { option(choices[row * 2 + 1], at: row * 2 + 1) }
                }
            }
        }
        .frame(maxWidth: DetailHeroColumns.Controls.versions.rawValue, alignment: .leading)
        .background(SeatSidebarGeometry(id: "detail-version-strip"))
    }

    private func option(_ choice: MediaDetailInformation.VersionChoice, at index: Int) -> some View {
        let selected = selectedIndex == index && choice.selectionID != nil
        let edge = selected ? appearance.accentText : appearance.secondaryText.opacity(0.24)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let ordinal = "版本 \(index + 1)"
        return Button {
            if let id = choice.selectionID { select(id) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(choice.title).font(.callout.weight(.semibold).monospacedDigit())
                        .allowsTightening(true).minimumScaleFactor(0.82).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "\(index + 1).circle")
                        .foregroundStyle(selected ? appearance.accentText : appearance.secondaryText)
                        .fixedSize().accessibilityHidden(true)
                }
                Text(choice.summary.isEmpty ? ordinal : choice.summary).font(.caption.monospacedDigit())
                    .foregroundStyle(appearance.secondaryText).truncationMode(.middle)
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .background(appearance.panelFill, in: shape)
            .background(appearance.accentText.opacity(selected ? 0.12 : 0), in: shape)
            .overlay(shape.strokeBorder(edge, lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(choice.selectionID == nil)
        .accessibilityIdentifier("detail-version-option-\(index)")
        .accessibilityLabel(choice.caption)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(choice.caption)
        .shelfRefreshRegion(cornerRadius: 10)
    }
}

private enum CreditLayout {
    static let side: CGFloat = 80
    static let columnWidth: CGFloat = 106
    static let radius: CGFloat = 14
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
}

/// A departing detail can still create lazy children. Bind them to the
/// rail's original session and access grant, including before Views returns.
private struct CreditRail: View {
    @Environment(\.detailArtworkAppearance) private var appearance
    let model: ApplicationModel
    let people: [MediaCredit]
    let cache: PosterCache
    @State private var scope: HomeArtworkScope?
    @State private var revision: UUID

    init(model: ApplicationModel, people: [MediaCredit], cache: PosterCache) {
        self.model = model
        self.people = people
        self.cache = cache
        _scope = State(initialValue: HomeArtworkScope.presentation(model: model))
        _revision = State(initialValue: model.windowArtworkRevision)
    }

    var body: some View {
        LazyHStack(alignment: .top, spacing: 12) {
            ForEach(Array(MediaDetailInformation.credits(people).enumerated()), id: \.offset) { _, credit in
                let role = credit.roles.joined(separator: " · ")
                let label = ([credit.name] + credit.roles).joined(separator: " · ")
                VStack(spacing: 5) {
                    CreditPortrait(model: model, credit: credit, cache: cache,
                                   scope: scope, revision: revision)
                        .shelfRefreshRegion(cornerRadius: CreditLayout.radius)
                    Text(credit.name).font(.callout.weight(.medium)).shelfRefreshRegion()
                    if !role.isEmpty {
                        Text(role).font(.caption).foregroundStyle(appearance.secondaryText).shelfRefreshRegion()
                    }
                }
                .multilineTextAlignment(.center).lineLimit(2)
                .frame(width: CreditLayout.columnWidth)
                .accessibilityElement(children: .ignore).accessibilityLabel(label)
                .help(label)
            }
        }
        .shelfRefreshGrid()
    }
}

private struct CreditPortrait: View {
    @Environment(\.detailArtworkAppearance) private var appearance
    let model: ApplicationModel
    let credit: MediaDetailInformation.Credit
    let cache: PosterCache
    let scope: HomeArtworkScope?
    let revision: UUID
    @State private var image: NSImage?
    @State private var loadedKey: String?

    private var key: String? {
        guard let scope, revision == model.windowArtworkRevision, model.canBrowseCurrentMedia,
              scope == HomeArtworkScope.presentation(model: model),
              let source = credit.person.portraitSource else { return nil }
        return String(reflecting: [scope.connectionID.uuidString, scope.baseURL, scope.serverID, scope.userID,
                                   scope.posterRevision.uuidString, revision.uuidString] + source.cacheComponents)
    }

    var body: some View {
        let _ = model.cardArtworkRevision
        let requestKey = key
        ZStack {
            if let requestKey, loadedKey == requestKey, let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(credit.initials).font(.system(size: 24, weight: .medium))
                    .foregroundStyle(appearance.secondaryText)
            }
        }
        .frame(width: CreditLayout.side, height: CreditLayout.side)
        .background(appearance.secondaryText.opacity(0.12))
        .clipShape(CreditLayout.shape)
        .accessibilityHidden(true)
        .task(id: requestKey) {
            guard !Task.isCancelled, let requestKey, requestKey == key,
                  let source = credit.person.portraitSource, let connection = model.connection,
                  let client = try? model.client(for: connection) else { return }
            let result = await cache.load(key: requestKey, sources: [source], client: client,
                                          role: .poster, requestWidth: Int(CreditLayout.side * 2))
            guard !Task.isCancelled, key == requestKey else { return }
            image = result
            loadedKey = requestKey
        }
    }
}

struct MediaDetailInformationView: View {
    let model: ApplicationModel
    @Environment(\.detailArtworkAppearance) private var appearance
    let people: [MediaCredit]
    let streams: [MediaStream]
    var awaitsCredits = false
    var awaitsStreams = false
    var details: [MediaDetailInformation.Field] = []
    var detailsTitle = "详细资料"
    var expanded: Binding<Bool> = .constant(false)
    var portraitCache = PosterCache.shared

    var body: some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("演职人员").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    .background(SeatSidebarGeometry(id: "detail-credits")).shelfRefreshRegion()
                ScrollView(.horizontal) {
                    // A lazy horizontal stack otherwise takes the height of its first
                    // child, which may have a short name and no role. Reserve the
                    // two-line captions once, without pushing short roles downward.
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 5) {
                            Color.clear.frame(height: CreditLayout.side)
                            Text(verbatim: "\n").font(.callout.weight(.medium))
                            Text(verbatim: "\n").font(.caption)
                        }
                        .fixedSize()
                        .hidden().accessibilityHidden(true)
                        CreditRail(model: model, people: people, cache: portraitCache)
                    }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        } else if awaitsCredits {
            VStack(alignment: .leading, spacing: 12) {
                DetailPlaceholderLine(width: 80, font: .title3.bold())
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(0..<8, id: \.self) { _ in
                            VStack(spacing: 5) {
                                CreditLayout.shape.fill(appearance.placeholderFill)
                                    .frame(width: CreditLayout.side, height: CreditLayout.side)
                                    .shelfRefreshRegion(cornerRadius: CreditLayout.radius)
                                DetailPlaceholderLine(width: 66, font: .callout.weight(.medium))
                                DetailPlaceholderLine(width: 40, font: .caption)
                            }.frame(width: CreditLayout.columnWidth)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore).accessibilityLabel("正在读取演职人员")
        }
        if !details.isEmpty || !streams.isEmpty || awaitsStreams {
            DisclosureGroup(isExpanded: expanded) {
                if expanded.wrappedValue {
                    VStack(alignment: .leading, spacing: 14) {
                        if !details.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(details) { field in
                                    informationRow(field)
                                }
                            }
                            .frame(maxWidth: 540, alignment: .leading)
                        }
                        streamInformation
                    }
                    .padding(.top, 14)
                    .background(SeatSidebarGeometry(id: "detail-technical-information"))
                }
            } label: {
                HStack(spacing: 12) {
                    Label(detailsTitle, systemImage: "info.circle").font(.headline)
                    let summary = MediaDetailInformation.streamSummary(streams)
                    if !summary.isEmpty {
                        Text(summary).font(.callout.monospacedDigit()).foregroundStyle(appearance.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .contentShape(Rectangle())
                .shelfRefreshRegion()
            }
            .padding(.vertical, 6)
            .accessibilityIdentifier("detail-technical-disclosure")
        }
    }

    private func informationRow(_ field: MediaDetailInformation.Field) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(field.label).foregroundStyle(appearance.secondaryText).fixedSize()
            Spacer(minLength: 0)
            Text(field.value).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    @ViewBuilder private var streamInformation: some View {
        if !streams.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("音视频字幕信息").font(.title3.bold()).accessibilityAddTraits(.isHeader).shelfRefreshRegion()
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(streams.enumerated()), id: \.offset) { _, stream in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(MediaDetailInformation.kind(stream) ?? "").font(.headline)
                                Divider()
                                ForEach(MediaDetailInformation.fields(stream)) { field in
                                    informationRow(field).font(.callout.monospacedDigit())
                                }
                            }.padding(14).frame(width: 250, alignment: .leading)
                                .background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 10))
                                .shelfRefreshRegion(cornerRadius: 10, isBackdrop: true)
                        }
                    }
                }
            }
        } else if awaitsStreams {
            VStack(alignment: .leading, spacing: 12) {
                DetailPlaceholderLine(width: 110, font: .title3.bold())
                ScrollView(.horizontal) {
                    HStack(spacing: 14) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                DetailPlaceholderLine(width: 60, font: .headline)
                                DetailPlaceholderLine(width: 160, font: .caption)
                                DetailPlaceholderLine(width: 120, font: .caption)
                            }.padding(14).frame(width: 250, alignment: .leading)
                                .background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 10))
                                .shelfRefreshRegion(cornerRadius: 10, isBackdrop: true)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore).accessibilityLabel("正在读取媒体流信息")
        }
    }
}
