import AppKit
import SwiftUI
import XCTest
import SeatCore
@testable import SeatApp

final class ToolbarSourcePickerTests: XCTestCase {
    @MainActor
    func testDuplicateNamesKeepStableLabelsAndServerActionsRestoreSelection() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = ApplicationModel(storage: try ApplicationStorage(directory: directory))
        let first = ServerConnection(kind: .emby, name: "家庭影院", baseURL: try XCTUnwrap(URL(string: "https://fixture.invalid")),
                                     serverID: "server", userID: "user", username: "private-account", libraryIDs: [])
        var second = first
        second.id = UUID()
        model.saved.connections = [first, second]
        model.saved.selectedID = first.id
        model.libraries = [.init(id: "b", name: "电影"), .init(id: "a", name: "电影"), .init(id: "c", name: "电影（1）")]
        let servers = model.serverTitles
        let libraries = model.libraryTitles
        XCTAssertEqual(Set(servers.values), ["家庭影院（1）", "家庭影院（2）"])
        XCTAssertEqual(libraries, ["a": "电影（2）", "b": "电影（3）", "c": "电影（1）"])
        model.saved.connections.reverse()
        model.libraries.reverse()
        XCTAssertEqual(model.serverTitles, servers)
        XCTAssertEqual(model.libraryTitles, libraries)
        XCTAssertEqual(SeatSidebar(model: model).libraryDestinations.map(\.title), model.libraries.map(model.libraryTitle))

        let host = NSHostingView(rootView: ToolbarSourcePicker(model: model, maxWidth: 150).fixedSize())
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        func popup(in view: NSView) -> NSPopUpButton? {
            if let control = view as? NSPopUpButton { return control }
            return view.subviews.lazy.compactMap { popup(in: $0) }.first
        }
        let button = try XCTUnwrap(popup(in: host))
        XCTAssertEqual(button.titleOfSelectedItem, servers[first.id])
        XCTAssertEqual(button.itemTitles.last, "添加服务器")
        XCTAssertEqual(button.itemArray.map(\.representedObject).compactMap { $0 as? UUID }, [second.id, first.id])
        XCTAssertTrue(button.toolTip?.contains(model.serverTitle(first)) == true)
        model.reauthenticate = second
        button.selectItem(at: button.numberOfItems - 1)
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
        XCTAssertTrue(model.showLogin)
        XCTAssertNil(model.reauthenticate)
        XCTAssertEqual(button.selectedItem?.representedObject as? UUID, first.id)
        XCTAssertEqual(model.connection?.id, first.id)
    }

    @MainActor
    func testSourceCapsuleFitsItsCurrentNameWithoutDrawingASecondBezel() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = ApplicationModel(storage: try ApplicationStorage(directory: directory))
        let short = ServerConnection(kind: .emby, name: "我的 NAS", baseURL: try XCTUnwrap(URL(string: "https://fixture.invalid")),
                                     serverID: "short", userID: "viewer", username: "viewer", libraryIDs: [])
        var long = short
        long.id = UUID()
        long.name = String(repeating: "很长的媒体服务器名称", count: 8)
        model.saved.connections = [short, long]

        func measure(_ selected: UUID) throws -> CGSize {
            model.saved.selectedID = selected
            let host = NSHostingView(rootView: ToolbarSourcePicker(model: model, maxWidth: 150).fixedSize())
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            func popups(in view: NSView) -> [NSPopUpButton] {
                if let popup = view as? NSPopUpButton { return [popup] }
                return view.subviews.flatMap { popups(in: $0) }
            }
            let controls = popups(in: host)
            XCTAssertEqual(controls.count, 1)
            let popup = try XCTUnwrap(controls.first)
            XCTAssertEqual(popup.selectedItem?.representedObject as? UUID, selected)
            if #available(macOS 26, *) {
                XCTAssertTrue(popup.isBordered)
                XCTAssertEqual(popup.bezelStyle, .glass, "The native pop-up owns the complete glass surface")
                XCTAssertEqual(popup.borderShape, .capsule)
                XCTAssertEqual(popup.controlSize, .extraLarge)
                XCTAssertEqual(popup.alignment, .center, "Center the native name in the space beside its arrow")
            } else {
                XCTAssertTrue(popup.isBordered, "Older systems use the native rounded pop-up bezel")
                XCTAssertEqual(popup.bezelStyle, .rounded)
                XCTAssertEqual(popup.controlSize, .large)
            }
            return host.fittingSize
        }

        let compact = try measure(short.id)
        let capped = try measure(long.id)
        XCTAssertLessThan(compact.width, 120, "An unselected long server name must not leave a wide empty capsule")
        XCTAssertEqual(capped.width, 150, accuracy: 1)
        XCTAssertEqual(compact.height, 36, accuracy: 1)
        XCTAssertEqual(compact.height, capped.height, accuracy: 1)
    }
}
