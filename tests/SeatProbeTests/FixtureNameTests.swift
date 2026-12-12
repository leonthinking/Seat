import XCTest
@testable import SeatProbe

final class FixtureNameTests: XCTestCase {
    func testUsesCurrentFixtureAndCanReadExistingVolumes() {
        for suffix in ["Test Movies", "Direct Test", "Compatibility Test"] {
            let old = "Theater " + suffix
            let previous = "SeatSix " + suffix
            let current = "Seat " + suffix
            XCTAssertEqual(preferredFixture([old, previous, current], named: suffix, name: \.self), current)
            XCTAssertEqual(preferredFixture([old, previous], named: suffix, name: \.self), previous)
            XCTAssertEqual(preferredFixture([old], named: suffix, name: \.self), old)
            XCTAssertNil(preferredFixture(["My " + suffix], named: suffix, name: \.self))
        }
    }
}
