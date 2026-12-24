import SeatCore
import SwiftUI

/// A presentation index over the complete, name-sorted server feed. A suffix
/// can help find related titles, but never establishes a server relationship.
struct SeriesPosterGrid {
    struct Choice: Identifiable {
        let number: Int
        let item: MediaItem
        var id: String { item.id }
        var label: String { "第 \(number) 季" }
        var year: String? { item.productionYear.flatMap { $0 > 0 ? String($0) : nil } }
    }

    struct Seasons {
        let title: String
        let choices: [Choice]
    }

    let id = UUID()
    let posters: [MediaItem]
    let seasonsByPosterID: [String: Seasons]

    init(items: [MediaItem], libraryIDs: [String: Set<String>]) {
        var candidates: [String: [Choice]] = [:]
        var standalone = Set<String>()
        for item in items {
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard item.type == "Series", let (title, number) = Self.seasonSuffix(name) else {
                standalone.insert(name)
                continue
            }
            candidates[title, default: []].append(Choice(number: number, item: item))
        }
        var groups: [String: Seasons] = [:]
        var hidden = Set<String>()
        for (title, entries) in candidates where entries.count > 1 && !standalone.contains(title) {
            // The origin comes from the library request, not ParentId, which
            // may refer to a folder. A shared ID in two libraries is ambiguous.
            guard let first = entries.first, let origins = libraryIDs[first.id], origins.count == 1, !origins.contains(""),
                  entries.allSatisfy({ !$0.id.isEmpty && libraryIDs[$0.id] == origins }),
                  Set(entries.map(\.id)).count == entries.count,
                  Set(entries.map(\.number)).count == entries.count else { continue }
            // Keep the group's first position in the current sort. Offer only
            // the real series records, in numeric order even when seasons skip.
            groups[first.id] = Seasons(title: title, choices: entries.sorted { $0.number < $1.number })
            hidden.formUnion(entries.dropFirst().map(\.id))
        }
        self.seasonsByPosterID = groups
        self.posters = hidden.isEmpty ? items : items.filter { !hidden.contains($0.id) }
    }

    private static func seasonSuffix(_ name: String) -> (String, Int)? {
        guard name.last == "季", let marker = name.lastIndex(of: "第") else { return nil }
        let digits = name[name.index(after: marker)...].dropLast().trimmingCharacters(in: .whitespaces)
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits), number > 0 else { return nil }
        let title = name[..<marker].trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (title, number)
    }
}

struct SeriesSeasonButton: View {
    @ObservedObject var model: ApplicationModel
    let poster: MediaItem
    let seasons: SeriesPosterGrid.Seasons
    let gridID: UUID
    let caption: Color
    @State private var showing = false
    @FocusState private var focused: Bool
    @Environment(\.detailInteractionActions) private var actions
    @Environment(\.detailFocusContext) private var focusContext

    private var sourceID: String { DetailSourceKey(kind: "series-seasons", itemID: poster.id).id }
    private var isCurrent: Bool {
        model.detail == nil && !model.isToolbarRefreshing && model.seriesPosterGrid?.id == gridID
    }

    var body: some View {
        Button { if isCurrent { showing = true } } label: {
            MovieCard(model: model, item: poster, caption: caption, seasons: seasons)
        }
        .buttonStyle(SeatPressButtonStyle())
        .accessibilityIdentifier("series-seasons-\(poster.id)")
        .accessibilityLabel("为\(seasons.title)选择季，共 \(seasons.choices.count) 季")
        .focusable()
        .focused($focused)
        .onKeyPress(keys: [.return, .space]) { _ in
            guard focused, isCurrent else { return .ignored }
            showing = true
            return .handled
        }
        .detailSource(id: sourceID)
        .task(id: focusContext.request?.id) {
            guard focusContext.request?.sourceID == sourceID else { return }
            let responder = NSApp.keyWindow?.firstResponder
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, isCurrent, NSApp.keyWindow?.firstResponder === responder else { return }
            if focusContext.consume(sourceID) { focused = true }
        }
        .popover(isPresented: $showing) { choices }
        .onChange(of: isCurrent) { _, current in if !current { showing = false } }
        .onDisappear { showing = false }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(seasons.title).font(.headline).lineLimit(2).accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(seasons.choices) { choice in
                        let name = choice.item.name + (choice.year.map { "，\($0) 年" } ?? "")
                        let status = BrowsePresentation.accessibilityStatus(choice.item)
                        let action = "查看 \(name) 详情"
                        DetailEntryButton(model: model, item: choice.item, kind: "server-series",
                                          accessibilityName: status.isEmpty ? action : action + "，" + status) {
                            HStack {
                                Text(choice.label).fontWeight(.medium)
                                if choice.item.userData.isFavorite {
                                    Image(systemName: "heart.fill").foregroundStyle(Color(red: 1, green: 0.29, blue: 0.32))
                                        .accessibilityHidden(true)
                                }
                                if choice.item.userData.played {
                                    Image(systemName: "checkmark.circle.fill").accessibilityHidden(true)
                                }
                                Spacer(minLength: 6)
                                if let year = choice.year {
                                    Text(year).monospacedDigit().foregroundStyle(.secondary)
                                }
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10).frame(minHeight: 38)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .help(name)
                    }
                }
            }
            // Fit eight complete choices. A partially visible ninth row
            // signals that the list continues when scroll bars auto-hide.
            .frame(height: min(8.5, CGFloat(seasons.choices.count)) * 42 - 4)
        }
        .padding(14).frame(width: 304)
        .environment(\.detailInteractionActions, DetailInteractionActions(open: { item, _, keyboard in
            guard showing, isCurrent else { return }
            showing = false
            // The popover goes away. Anchor the transition and keyboard return
            // to the poster, while passing the selected server identity intact.
            if let open = actions.open { open(item, sourceID, keyboard) }
            else { model.showDetail(item) }
        }))
    }
}
