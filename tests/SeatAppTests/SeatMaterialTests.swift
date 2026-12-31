import XCTest
@testable import SeatApp

final class SeatMaterialTests: XCTestCase {
    func testGlassFallbackAndAccessibilityKeepSurfaceAndMotionIndependent() {
        for supportsGlass in [false, true] {
            let standard: SeatMaterialPolicy.Surface = supportsGlass ? .liquidGlass : .material
            for (opaque, contrast, expected) in [(false, false, standard), (true, false, .opaque),
                                                  (false, true, .opaque), (true, true, .opaque)] {
                for reduced in [false, true] {
                    let value = SeatMaterialPolicy(supportsLiquidGlass: supportsGlass, reduceTransparency: opaque,
                                                   increasedContrast: contrast, reduceMotion: reduced)
                    let context = "glass=\(supportsGlass), opaque=\(opaque), contrast=\(contrast), reduced=\(reduced)"
                    XCTAssertEqual(value.surface, expected, context)
                    XCTAssertEqual(value.emphasizesBoundary, contrast, context)
                    XCTAssertEqual(value.allowsAnimation, !reduced, context)
                    XCTAssertEqual(value.allowsInteractiveGlass, expected == .liquidGlass && !reduced, context)
                }
            }
        }
    }
}
