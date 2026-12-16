import SwiftUI
import SeatCore

enum MediaDetailInformation {
    struct Field: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    static func headline(_ item: MediaItem) -> [String] {
        let year = item.productionYear.flatMap { $0 > 0 ? String($0) : nil } ?? item.premiereDate?.formatted(.iso8601.year())
        let length = item.durationSeconds >= 60 ? "\(Int(item.durationSeconds / 60)) 分钟" : durationText(item.durationSeconds)
        return [
            year,
            item.communityRating.map { "★ " + $0.formatted(.number.precision(.fractionLength(1))) },
            item.durationSeconds > 0 ? length : nil,
            item.genres.joined(separator: " · "),
            item.officialRating
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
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

    static func versionTitle(_ source: MediaSource) -> String {
        let name = [source.name, source.container?.uppercased()].compactMap {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.first { !$0.isEmpty } ?? "媒体资源"
        let video = source.mediaStreams?.first { $0.type == "Video" }
        let format = video.flatMap(resolution) ?? video?.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let format, !format.isEmpty, !name.contains(format) else { return name }
        return "\(name) · \(format)"
    }

    static func versionOption(_ source: MediaSource, index: Int) -> String {
        var parts = ["版本 \(index + 1)", versionTitle(source)]
        if let ticks = source.runTimeTicks, ticks > 0 { parts.append(durationText(Double(ticks) / 10_000_000)) }
        if let size = source.size, size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        return parts.joined(separator: " · ")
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

    static func creditRole(_ credit: MediaCredit) -> String? {
        if let role = credit.role, !role.isEmpty { return role }
        let roles = ["Actor": "演员", "Director": "导演", "Writer": "编剧", "Producer": "制片人", "Composer": "作曲"]
        return credit.type.flatMap { roles[$0] ?? $0 }
    }

    static func kind(_ stream: MediaStream) -> String? {
        ["Video": "视频", "Audio": "音频", "Subtitle": "字幕"][stream.type ?? ""]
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

private struct CreditPortrait: View {
    @ObservedObject var model: ApplicationModel
    let person: MediaCredit
    let cache: PosterCache
    @State private var image: NSImage?
    @State private var loadedKey: String?

    private var key: String {
        String(reflecting: [model.connection?.id.uuidString, model.connection?.baseURL.absoluteString,
                            model.connection?.serverID, model.connection?.userID, model.posterRevision.uuidString]
               + (person.portraitSource?.cacheComponents ?? []))
    }

    var body: some View {
        ZStack {
            if loadedKey == key, let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(String((person.name ?? "").prefix(2))).font(.headline)
            }
        }
        .frame(width: 58, height: 58)
        .background(.quaternary)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: key) {
            image = nil
            loadedKey = nil
            guard let source = person.portraitSource, let connection = model.connection,
                  let client = try? model.client(for: connection) else { return }
            let requestKey = key
            let result = await cache.load(key: requestKey, sources: [source], client: client,
                                          role: .poster, requestWidth: 132)
            guard !Task.isCancelled, key == requestKey else { return }
            image = result
            loadedKey = requestKey
        }
    }
}

struct MediaDetailInformationView: View {
    @ObservedObject var model: ApplicationModel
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
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(people.enumerated()), id: \.offset) { _, person in
                            VStack(spacing: 5) {
                                CreditPortrait(model: model, person: person, cache: portraitCache)
                                    .shelfRefreshRegion(cornerRadius: 29)
                                Text(person.name ?? "").lineLimit(2).shelfRefreshRegion()
                                if let role = MediaDetailInformation.creditRole(person) {
                                    Text(role).font(.caption).foregroundStyle(appearance.secondaryText).lineLimit(2).shelfRefreshRegion()
                                }
                            }.frame(width: 94).accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        } else if awaitsCredits {
            VStack(alignment: .leading, spacing: 12) {
                DetailPlaceholderLine(width: 80, font: .title3.bold())
                ScrollView(.horizontal) {
                    HStack(spacing: 14) {
                        ForEach(0..<8, id: \.self) { _ in
                            VStack(spacing: 5) {
                                Circle().fill(appearance.placeholderFill).frame(width: 58, height: 58)
                                    .shelfRefreshRegion(cornerRadius: 29)
                                DetailPlaceholderLine(width: 66, font: .body)
                                DetailPlaceholderLine(width: 40, font: .caption)
                            }.frame(width: 94)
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
                                    LabeledContent(field.label, value: field.value)
                                        .foregroundStyle(appearance.secondaryText).textSelection(.enabled)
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
                Label(detailsTitle, systemImage: "info.circle").font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(18)
            .background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 14))
            .shelfRefreshRegion(cornerRadius: 14, isBackdrop: true)
            .accessibilityIdentifier("detail-technical-disclosure")
        }
    }

    @ViewBuilder private var streamInformation: some View {
        if !streams.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("音视频字幕信息").font(.title3.bold()).shelfRefreshRegion()
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(streams.enumerated()), id: \.offset) { _, stream in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(MediaDetailInformation.kind(stream) ?? "").font(.headline)
                                ForEach(MediaDetailInformation.fields(stream)) { field in
                                    LabeledContent(field.label, value: field.value)
                                        .font(.caption).foregroundStyle(appearance.secondaryText).textSelection(.enabled)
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
