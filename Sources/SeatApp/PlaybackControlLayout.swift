import SwiftUI

/// Play, timeline and More are structural. The two transport pairs stay
/// symmetric so hiding either pair never moves the play button off centre.
struct PlaybackControlLayout: Equatable, Codable, Sendable {
    enum Item: String, CaseIterable, Identifiable, Sendable {
        case volume, rate, subtitles, audio, fullScreen, pictureInPicture
        var id: Self { self }
    }

    private(set) var order: [Item]
    var hidden: Set<Item>
    var showSeeking: Bool
    var showEpisodeNavigation: Bool

    init(order: [Item] = Item.allCases, hidden: Set<Item> = [.pictureInPicture],
         showSeeking: Bool = true, showEpisodeNavigation: Bool = true) {
        var seen = Set<Item>()
        self.order = (order + Item.allCases).filter { seen.insert($0).inserted }
        self.hidden = hidden
        self.showSeeking = showSeeking
        self.showEpisodeNavigation = showEpisodeNavigation
    }

    mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        guard (0...order.count).contains(destination), offsets.allSatisfy(order.indices.contains) else { return }
        order.move(fromOffsets: offsets, toOffset: destination)
    }

    private enum CodingKeys: String, CodingKey {
        case order, hidden, showSeeking, showEpisodeNavigation
    }

    // Decode each entry separately. A renamed or malformed item must not
    // discard the user's other controls or the containing app preferences.
    private struct Entry: Decodable {
        let item: Item?
        init(from decoder: Decoder) throws {
            item = (try? decoder.singleValueContainer().decode(String.self)).flatMap(Item.init(rawValue:))
        }
    }

    init(from decoder: Decoder) throws {
        guard let fields = try? decoder.container(keyedBy: CodingKeys.self) else {
            self.init()
            return
        }
        let stored = try? fields.decode([Entry].self, forKey: .order)
        let hidden = try? fields.decode([Entry].self, forKey: .hidden)
        self.init(order: stored?.compactMap(\.item) ?? [],
                  hidden: hidden.map { Set($0.compactMap(\.item)) } ?? [.pictureInPicture],
                  showSeeking: (try? fields.decode(Bool.self, forKey: .showSeeking)) ?? true,
                  showEpisodeNavigation: (try? fields.decode(Bool.self, forKey: .showEpisodeNavigation)) ?? true)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(order.map(\.rawValue), forKey: .order)
        try fields.encode(order.filter(hidden.contains).map(\.rawValue), forKey: .hidden)
        try fields.encode(showSeeking, forKey: .showSeeking)
        try fields.encode(showEpisodeNavigation, forKey: .showEpisodeNavigation)
    }
}

extension PlaybackControlLayout {
    /// Split the ordered controls around the centred transport. More keeps
    /// the same dedicated slot even when all the optional tools are hidden.
    struct Placement: Equatable {
        let leading: [Item]
        let trailing: [Item]
        let end: Item?
        let overflow: [Item]
    }

    func placement(width: CGFloat) -> Placement {
        let visible = order.filter { !hidden.contains($0) && ($0 != .pictureInPicture || width >= 700) }
        let split = visible.count / 2
        return Placement(leading: Array(visible.prefix(split)),
                         trailing: Array(visible.dropFirst(split).dropLast()),
                         end: visible.last,
                         // Picture in Picture always has its own menu command.
                         overflow: order.filter { hidden.contains($0) || $0 == .pictureInPicture })
    }
}
