import Foundation
import SeatCore

/// Stable route identifiers shared by navigation, restoration and detail return.
enum BrowseDestination: String, CaseIterable {
    case home, favorites, library, libraryRecent, continuing, recent, movies, series, other, servers
    case searchList, searchLibrary, searchServer

    var title: String {
        switch self {
        case .home: return "首页"
        case .favorites: return "我的收藏"
        case .library: return "片库"
        case .continuing: return "继续观看"
        case .recent, .libraryRecent: return "最近添加"
        case .movies: return "全部电影"
        case .series: return "全部剧集"
        case .other: return "其他视频"
        case .servers: return "管理服务器"
        case .searchList, .searchLibrary, .searchServer: return "搜索"
        }
    }

    var isServerBrowse: Bool {
        switch self {
        case .favorites, .continuing, .recent, .movies, .series, .other, .searchServer: return true
        default: return false
        }
    }

    var supportsTypeSort: Bool { self == .movies || self == .series || self == .other }
    var isLibraryList: Bool { self == .library || self == .libraryRecent }
    var isSearchableList: Bool { isLibraryList || (isServerBrowse && !isSearch) }
    var isSearch: Bool { self == .searchList || self == .searchLibrary || self == .searchServer }
    var isRestorable: Bool { self != .servers && !isSearch }

    func isAvailable(on connection: ServerConnection?) -> Bool {
        self != .favorites || connection?.kind.supportsFavorites != false
    }
}
