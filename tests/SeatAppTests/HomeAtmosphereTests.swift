import AppKit
import XCTest
@testable import SeatApp

@MainActor
final class HomeAtmosphereTests: XCTestCase {
    func testSidebarReversalUsesTheCancelledFieldWhenTheOriginalHasNoImage() throws {
        let b = HomeSidebarField(image: try image(width: 32, height: 18, left: .white, right: .white),
                                 tone: .light, samples: nil)
        var wash = HomeSidebarDissolve(retained: nil)
        let advance = HomeSidebarRequest(retained: nil, incoming: b, moving: true, travel: .manual)
        let back = HomeSidebarRequest(retained: nil, incoming: nil, moving: true,
                                      travel: .redirect, departing: b)
        wash.request(advance)
        let first = wash.generation
        var beforeLayout = wash
        beforeLayout.request(back)
        var simultaneous = beforeLayout
        simultaneous.request(advance)
        XCTAssertTrue(simultaneous.needsLayout)
        XCTAssertEqual(simultaneous.travel, .manual)
        simultaneous.drive(simultaneous.generation)
        simultaneous.completeDrive(simultaneous.generation)
        XCTAssertEqual(simultaneous.origin, b)
        XCTAssertFalse(simultaneous.isTransitioning)
        beforeLayout.request(.init(retained: nil, incoming: b, moving: true, travel: .redirect))
        XCTAssertTrue(beforeLayout.needsLayout)
        XCTAssertEqual(beforeLayout.travel, .manual)
        XCTAssertFalse(beforeLayout.canDrive(first))
        wash.drive(first)
        wash.request(back)
        let turn = wash.generation
        XCTAssertNotEqual(first, turn)
        wash.request(back)
        XCTAssertEqual(wash.generation, turn, "A delayed duplicate must not reverse the same field twice")
        wash.drive(turn)
        wash.completeDrive(first)
        XCTAssertTrue(wash.isTransitioning)
        XCTAssertEqual(wash.progress, 0)
        wash.completeDrive(turn)
        XCTAssertFalse(wash.isTransitioning)
        XCTAssertNil(wash.origin)
        XCTAssertNil(wash.destination)
    }

    func testSidebarReversalRecognizesAnUpgradedPreviewButNotAnotherPendingPoster() throws {
        func field(_ key: String) throws -> HomeSidebarField {
            HomeSidebarField(image: try image(width: 32, height: 18, left: .white, right: .white),
                             tone: .light, samples: nil, heroRequestKey: key)
        }
        let preview = try field("b")
        let upgraded = try field("b")
        let unrelated = try field("c")
        let selection = UUID()
        var wash = HomeSidebarDissolve(retained: nil)
        wash.request(.init(retained: nil, incoming: preview, moving: true, selectionID: selection, travel: .manual))
        let first = wash.generation
        wash.drive(first)
        var other = wash
        other.request(.init(retained: nil, incoming: unrelated, moving: true, selectionID: UUID(), travel: .manual))
        other.request(.init(retained: nil, incoming: nil, moving: true, travel: .redirect, departing: unrelated))
        XCTAssertEqual(other.generation, first, "A queued image is not the visible destination")
        wash.request(.init(retained: nil, incoming: upgraded, moving: true, selectionID: selection, travel: .manual))
        var finishUpgrade = wash
        finishUpgrade.completeDrive(first)
        XCTAssertTrue(finishUpgrade.origin?.image === preview.image)
        XCTAssertTrue(finishUpgrade.destination?.image === upgraded.image)
        XCTAssertTrue(finishUpgrade.isTransitioning)
        wash.request(.init(retained: nil, incoming: nil, moving: true, travel: .redirect, departing: upgraded))
        XCTAssertNotEqual(wash.generation, first)
        wash.drive(wash.generation)
        wash.completeDrive(wash.generation)
        XCTAssertNil(wash.origin)
        XCTAssertFalse(wash.isTransitioning)
    }

    func testSidebarReversesOnlyOnTheMatchingFieldAndIgnoresLateCallbacks() throws {
        let a = HomeSidebarField(image: try image(width: 32, height: 18, left: .white, right: .white),
                                 tone: .light, samples: nil)
        let b = HomeSidebarField(image: try image(width: 32, height: 18, left: .black, right: .black),
                                 tone: .dark, samples: nil)
        var wash = HomeSidebarDissolve(retained: a)
        wash.request(.init(retained: a, incoming: b, moving: true, selectionID: UUID(), travel: .manual))
        let first = wash.generation
        wash.drive(first)
        XCTAssertEqual(wash.travel, .manual)
        wash.request(.init(retained: a, incoming: nil, moving: true, selectionID: UUID(), travel: .redirect))
        XCTAssertEqual(wash.generation, first)
        wash.request(.init(retained: a, incoming: a, moving: true, selectionID: UUID(), travel: .redirect))
        let back = wash.generation
        wash.drive(back)
        wash.completeDrive(first)
        XCTAssertEqual(wash.travel, .redirect)
        XCTAssertEqual(wash.origin, a)
        XCTAssertEqual(wash.destination, b)
        XCTAssertEqual(wash.progress, 0)
        XCTAssertTrue(wash.isTransitioning)
        var again = wash
        wash.completeDrive(back)
        XCTAssertEqual(wash.destination, a)
        XCTAssertFalse(wash.isTransitioning)
        again.request(.init(retained: a, incoming: b, moving: true, selectionID: UUID(), travel: .redirect))
        again.drive(again.generation)
        again.completeDrive(back)
        XCTAssertEqual(again.progress, 1)
        XCTAssertTrue(again.isTransitioning)
        again.completeDrive(again.generation)
        XCTAssertEqual(again.origin, b)
        XCTAssertFalse(again.isTransitioning)
    }

    func testToolbarContrastFollowsTheVisiblePartOfACentredBackdrop() {
        let band = ToolbarTitleBand(aspect: 2, columns: [true, false, false, true, false, false, false, false])
        let title = CGRect(x: 48, y: 12, width: 40, height: 24)
        let wide = CGSize(width: 1600, height: 900)
        XCTAssertTrue(band.needsContrast(in: title, viewport: wide))
        // With a 440 pt minimum height the 880 pt image loses its first
        // 200 pt. The same label now lands in the third column.
        let narrow = CGSize(width: 480, height: 700)
        XCTAssertFalse(band.needsContrast(in: title, viewport: narrow))
        XCTAssertTrue(band.needsContrast(in: title.offsetBy(dx: 90, dy: 0), viewport: narrow))
        XCTAssertFalse(band.needsContrast(in: title.offsetBy(dx: 500, dy: 0), viewport: narrow))
    }

    func testBackdropThumbnailPreservesSpatialColorAndBoundsMemory() throws {
        let original = try image(width: 1600, height: 900, left: .red, right: .blue)
        let thumbnail = try XCTUnwrap(HomeAtmosphereArtwork.thumbnail(from: original))
        let cgImage = try XCTUnwrap(thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cgImage.width, 160)
        XCTAssertEqual(cgImage.height, 90)
        let pixels = NSBitmapImageRep(cgImage: cgImage)
        let left = try XCTUnwrap(pixels.colorAt(x: 20, y: 45)?.usingColorSpace(.sRGB))
        let right = try XCTUnwrap(pixels.colorAt(x: 140, y: 45)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(left.redComponent, 0.9)
        XCTAssertLessThan(left.blueComponent, 0.1)
        XCTAssertGreaterThan(right.blueComponent, 0.9)
        XCTAssertLessThan(right.redComponent, 0.1,
                          "The ambient image must retain regional colors instead of flattening to an average")
    }

    func testSmallArtworkIsNotUpscaledAndSolidSourcesStayDistinct() throws {
        let red = try XCTUnwrap(HomeAtmosphereArtwork.thumbnail(from: image(width: 60, height: 30, left: .red, right: .red)))
        let blue = try XCTUnwrap(HomeAtmosphereArtwork.thumbnail(from: image(width: 60, height: 30, left: .blue, right: .blue)))
        XCTAssertEqual(red.size, NSSize(width: 60, height: 30))
        XCTAssertEqual(blue.size, red.size)
        let redPixels = NSBitmapImageRep(cgImage: try XCTUnwrap(red.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let bluePixels = NSBitmapImageRep(cgImage: try XCTUnwrap(blue.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        XCTAssertGreaterThan(try XCTUnwrap(redPixels.colorAt(x: 30, y: 15)).redComponent, 0.9)
        XCTAssertGreaterThan(try XCTUnwrap(bluePixels.colorAt(x: 30, y: 15)).blueComponent, 0.9)
    }

    func testBlurSoftensBoundariesAndExtendsOpaqueEdgeColors() throws {
        let original = try image(width: 1600, height: 900, left: .red, right: .blue)
        let snapshot = try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope(), itemID: "movie", requestKey: "hero",
                                     loadedKey: "hero", image: original, accessRevision: UUID()))
        let bitmap = try XCTUnwrap(snapshot.blurredBackground.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(bitmap.width, 160)
        XCTAssertEqual(bitmap.height, 90)
        let pixels = NSBitmapImageRep(cgImage: bitmap)
        func color(x: Int, y: Int) throws -> NSColor {
            try XCTUnwrap(pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }
        let left = try color(x: 0, y: 0), right = try color(x: 159, y: 89)
        XCTAssertEqual(left.alphaComponent, 1, accuracy: 0.01)
        XCTAssertEqual(right.alphaComponent, 1, accuracy: 0.01)
        XCTAssertGreaterThan(left.redComponent, 0.95)
        XCTAssertLessThan(left.blueComponent, 0.05)
        XCTAssertGreaterThan(right.blueComponent, 0.95)
        XCTAssertLessThan(right.redComponent, 0.05)
        let before = try color(x: 76, y: 45), after = try color(x: 83, y: 45)
        XCTAssertGreaterThan(before.blueComponent, 0.1)
        XCTAssertGreaterThan(after.redComponent, 0.1)
        XCTAssertGreaterThan(before.redComponent, after.redComponent)
        XCTAssertGreaterThan(after.blueComponent, before.blueComponent)
    }

    func testPortraitPosterBlursVerticalColorBandsAtWindowScale() throws {
        for width in [2, 107] {
            let height = 160
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(NSColor.red.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
            context.setFillColor(NSColor.blue.cgColor)
            context.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
            let portrait = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: CGSize(width: width, height: height))
            let blurred = try XCTUnwrap(HomeAtmosphereArtwork.blurredBackground(from: portrait))
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(blurred.cgImage(forProposedRect: nil, context: nil, hints: nil)))
            // Ten thumbnail rows are about 61 points at the default height.
            for y in [69, 90] {
                let color = try XCTUnwrap(bitmap.colorAt(x: width / 2, y: y)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(min(color.redComponent, color.blueComponent), 0.16)
            }
        }
    }

    func testSnapshotRejectsUnloadedMissingAndChangedRequests() throws {
        let scope = scope(), artwork = try image(width: 320, height: 180, left: .red, right: .blue)
        let accessRevision = UUID()
        func snapshot(_ loadedKey: String?, image: NSImage? = nil) -> HomeArtworkSnapshot? {
            HomeArtworkSnapshot.make(scope: scope, itemID: "movie", requestKey: "current-request",
                                     loadedKey: loadedKey, image: image, accessRevision: accessRevision)
        }
        XCTAssertNil(snapshot(nil, image: artwork))
        XCTAssertNil(snapshot("previous-request", image: artwork))
        XCTAssertNil(snapshot("current-request"))
        let transparent = try image(width: 320, height: 180, left: .clear, right: .clear)
        XCTAssertNil(snapshot("current-request", image: transparent), "A decoded image with no visible pixels cannot set a window color")
        let partiallyVisible = try image(width: 320, height: 180, left: .clear, right: .blue)
        XCTAssertNotNil(snapshot("current-request", image: partiallyVisible))
        XCTAssertNil(HomeArtworkSnapshot.make(scope: nil, itemID: "movie", requestKey: "current-request",
                                              loadedKey: "current-request", image: artwork, accessRevision: accessRevision))
        let accepted = try XCTUnwrap(snapshot("current-request", image: artwork))
        XCTAssertEqual(accepted.itemID, "movie")
        XCTAssertTrue(accepted.isCurrent(requestKey: "current-request", scope: scope))
        XCTAssertFalse(accepted.isCurrent(requestKey: "next-request", scope: scope),
                       "A late or previously loaded image must not tint the newly selected hero")
        XCTAssertFalse(accepted.isCurrent(requestKey: "current-request", scope: nil))
        XCTAssertEqual(accepted, accepted)
    }

    func testScopeRejectsEveryConnectionAccountLibraryAndRevisionChange() throws {
        let original = scope()
        let artwork = try image(width: 320, height: 180, left: .red, right: .blue)
        let snapshot = try XCTUnwrap(HomeArtworkSnapshot.make(scope: original, itemID: "movie", requestKey: "loaded",
                                                              loadedKey: "loaded", image: artwork, accessRevision: UUID()))
        let changed: [HomeArtworkScope] = [
            scope(connectionID: UUID()), scope(serverID: "other-server"), scope(userID: "other-user"),
            scope(baseURL: "https://other.example.invalid"), scope(libraryID: "other-library"), scope(posterRevision: UUID())
        ]
        XCTAssertTrue(snapshot.matches(scope: original))
        XCTAssertFalse(snapshot.matches(scope: nil))
        for value in changed {
            XCTAssertFalse(snapshot.matches(scope: value), "Old artwork must be cleared when any scope identity changes")
        }
    }

    func testAccessibilityPolicyUsesNeutralBackdropAndHonorsReducedMotion() {
        for reduceTransparency in [false, true] {
            for highContrast in [false, true] {
                let normal = HomeAtmospherePolicy(reduceTransparency: reduceTransparency,
                                                  increasedContrast: highContrast, reduceMotion: false)
                let reduced = HomeAtmospherePolicy(reduceTransparency: reduceTransparency,
                                                   increasedContrast: highContrast, reduceMotion: true)
                XCTAssertEqual(normal.showsArtwork, !reduceTransparency && !highContrast)
                XCTAssertEqual(reduced.showsArtwork, normal.showsArtwork)
                XCTAssertEqual(normal.allowsAnimation, normal.showsArtwork)
                XCTAssertFalse(reduced.allowsAnimation)
                let sidebar = SeatSidebarAppearancePolicy(reduceTransparency: reduceTransparency,
                    increasedContrast: highContrast, reduceMotion: true, tone: .light)
                XCTAssertEqual(sidebar.tone, normal.showsArtwork ? .light : .neutral)
                XCTAssertEqual(sidebar.ink, normal.showsArtwork ? SeatSidebarAppearancePolicy.darkInk : .white)
                XCTAssertFalse(sidebar.allowsAnimation)
            }
        }
    }

    func testHomeShelfChoosesInkForTheBlendedHeadingInEitherDirection() throws {
        let scope = scope(), revision = UUID()
        func snapshot(_ id: String, _ color: NSColor) throws -> HomeArtworkSnapshot {
            let art = try image(width: 64, height: 36, left: color, right: color)
            return try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: id, requestKey: id,
                loadedKey: id, image: art, accessRevision: revision))
        }
        let white = try snapshot("white", .white)
        let blue = try snapshot("blue", .blue)
        let black = try snapshot("black", .black)
        XCTAssertTrue(white.homeAppearance.isLight)
        XCTAssertFalse(blue.homeAppearance.isLight)

        // At 50% white and blue the field is still bright enough for black
        // ink, independent of which poster is arriving. Missing art is dark.
        for dark in [blue, nil] {
            for progress in [0.0, 0.5, 0.75, 1.0] {
                let expected = progress <= 0.5 ? white : dark
                XCTAssertEqual(HomeShelfArtwork(outgoing: white, incoming: dark, progress: progress).dominant, expected)
                XCTAssertEqual(HomeShelfArtwork(outgoing: dark, incoming: white, progress: 1 - progress).dominant, expected)
            }
        }
        // SwiftUI may have set the final model value before the visible blend arrives.
        let sameInk = HomeShelfArtwork(outgoing: black, incoming: blue, progress: 1)
        XCTAssertEqual(sameInk.dominant(at: 0.49), black)
        XCTAssertEqual(sameInk.dominant(at: 0.5), blue)
        let disappearing = HomeShelfArtwork(outgoing: white, incoming: nil, progress: 1)
        XCTAssertEqual(disappearing.dominant(at: 0.5), white)
        XCTAssertNil(disappearing.dominant(at: 0.75))
        XCTAssertNil(disappearing.dominant)
        XCTAssertNil(HomeShelfArtwork(progress: 0.5).dominant)

        // White A was the last accepted image. With missing B and incoming
        // dark C, the shelf blends from neutral but the sidebar starts white.
        let gray = try snapshot("gray", .darkGray)
        let retained = try XCTUnwrap(white.sidebarField)
        let viewport = HomeSidebarViewport(windowSize: CGSize(width: 1220, height: 820), width: 192)
        let slide = HomeShelfArtwork(incoming: gray, progress: 0.5, movesSidebar: true)
        XCTAssertEqual(slide.dominant?.homeAppearance.tone, .dark)
        var dissolve = HomeSidebarDissolve(retained: retained)
        dissolve.request(.init(retained: retained, incoming: gray.sidebarField, moving: true))
        var sidebar = HomeSidebarBlend(dissolve: dissolve, viewport: viewport, progress: slide.progress, inkChanged: { _ in })
        XCTAssertEqual(dissolve.origin, retained)
        XCTAssertEqual(dissolve.destination, gray.sidebarField)
        XCTAssertEqual(sidebar.tone, .light, "Dark ink stays readable over the retained white blend")
        sidebar.progress = 1
        XCTAssertEqual(sidebar.tone, .light, "The gray poster keeps the same dark sidebar ink")
        XCTAssertEqual(gray.homeAppearance.tone, .dark, "The shelf still uses the gray poster's light ink")

        // Rapid A → B → missing C must not inherit uncommitted B. A newly
        // loaded but offscreen image must likewise leave A untouched.
        for ignored in [HomeShelfArtwork(outgoing: blue, progress: 0.3, movesSidebar: true),
                        HomeShelfArtwork(incoming: gray, movesSidebar: false)] {
            var unchanged = HomeSidebarDissolve(retained: retained)
            unchanged.request(.init(retained: retained, incoming: ignored.incoming?.sidebarField, moving: ignored.movesSidebar))
            XCTAssertEqual(unchanged.origin, retained)
            XCTAssertFalse(unchanged.isTransitioning)
            XCTAssertEqual(unchanged.destination?.tone, .light)
        }
    }

    func testSidebarKeepsDarkInkAcrossBrightAndDarkSlidesWithoutChangingShelfColor() throws {
        let scope = scope(), revision = UUID()
        let viewport = HomeSidebarViewport(windowSize: CGSize(width: 1607, height: 978), width: 277)
        var previous: HomeSidebarField?
        for (id, color) in [("white", NSColor.white), ("night", .black), ("red", .red),
                            ("mint", .green), ("blue", .blue), ("whiteAgain", .white)] {
            let art = try image(width: 320, height: 180, left: color, right: color)
            let poster = try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: id, requestKey: id,
                loadedKey: id, image: art, accessRevision: revision))
            let field = try XCTUnwrap(poster.sidebarField)
            XCTAssertEqual(field.sidebarTone, .light, id)
            XCTAssertEqual(field.tone, poster.homeAppearance.tone, "Do not retint the rest of the window")
            let original = try XCTUnwrap(poster.homeAppearance.colorField)
            XCTAssertTrue(field.image === original)
            let shelf = try XCTUnwrap(ArtworkColorSamples(image: original, maximumDimension: 12))
            XCTAssertEqual(poster.headingColor, shelf.headingColor, "The shelf retains the poster's own brightness")
            let tint = field.sample(in: viewport)
            XCTAssertGreaterThan(tint.relativeLuminance, 0.28, "Leave room for selected and hovered rows on \(id)")
            if !poster.homeAppearance.isLight {
                XCTAssertLessThan(tint.relativeLuminance, 0.6, "Dark posters must retain depth")
                XCTAssertLessThan(poster.headingColor.relativeLuminance, 0.19)
            }
            if id == "red" { XCTAssertGreaterThan(tint.red - tint.blue, 0.20) }
            if id == "blue" { XCTAssertGreaterThan(tint.blue - tint.red, 0.25) }
            if let previous {
                var dissolve = HomeSidebarDissolve(retained: previous)
                dissolve.request(.init(retained: previous, incoming: field, moving: true))
                for frame in 0...20 {
                    let blend = HomeSidebarBlend(dissolve: dissolve, viewport: viewport,
                                                 progress: Double(frame) / 20, inkChanged: { _ in })
                    XCTAssertEqual(blend.tone, .light, "Never flip sidebar labels at frame \(frame) for \(id)")
                }
            }
            previous = field
        }
    }

    func testSidebarDissolveBridgesPaletteHandoffAndCoalescesRapidRequests() throws {
        func field(_ color: NSColor) throws -> HomeSidebarField {
            HomeSidebarField(image: try image(width: 64, height: 36, left: color, right: color),
                             tone: .dark, samples: nil)
        }
        let a = try field(.red), b = try field(.blue), c = try field(.green)
        let selection = UUID()
        var dissolve = HomeSidebarDissolve(retained: a)
        dissolve.request(.init(retained: a, incoming: b, moving: true, selectionID: selection))
        let first = dissolve.generation
        XCTAssertEqual(dissolve.destination, b)
        // The carousel settles before the window acknowledges its image.
        dissolve.request(.init(retained: a, incoming: b, moving: false, selectionID: selection))
        dissolve.finish(first)
        XCTAssertFalse(dissolve.isTransitioning)
        XCTAssertEqual(dissolve.origin, b)
        dissolve.request(.init(retained: b, incoming: b, moving: false, selectionID: selection))
        XCTAssertEqual(dissolve.generation, first, "The same image must not trigger another fade")

        // Rapid B → C → A → missing should end at the last accepted B.
        dissolve.request(.init(retained: b, incoming: c, moving: true))
        let second = dissolve.generation
        dissolve.request(.init(retained: b, incoming: a, moving: true))
        dissolve.request(.init(retained: b, incoming: nil, moving: true))
        XCTAssertEqual(dissolve.origin, b)
        XCTAssertEqual(dissolve.destination, c)
        dissolve.finish(second)
        XCTAssertEqual(dissolve.origin, c)
        XCTAssertFalse(dissolve.isTransitioning, "Wait for the missing slide to settle before falling back")
        dissolve.request(.init(retained: b, incoming: nil, moving: false))
        XCTAssertEqual(dissolve.destination, b)
        dissolve.finish(second)
        XCTAssertTrue(dissolve.isTransitioning, "The old completion cannot finish the return fade")
        dissolve.finish(dissolve.generation)
        XCTAssertEqual(dissolve.origin, b)
        XCTAssertFalse(dissolve.isTransitioning)

        let replaced = UUID()
        dissolve.request(.init(retained: b, incoming: nil, moving: true, selectionID: replaced))
        dissolve.request(.init(retained: b, incoming: c, moving: false, selectionID: UUID()))
        dissolve.request(.init(retained: b, incoming: a, moving: false, selectionID: replaced))
        XCTAssertFalse(dissolve.isTransitioning, "A replaced selection cannot authorize late artwork")
        XCTAssertEqual(dissolve.origin, b)

        // A remains the last accepted palette throughout two queued slides.
        // A late C must dissolve directly from B, including when the sidebar
        // finishes its first fade just before the second slide starts.
        for finished in [false, true] {
            let next = UUID()
            var queued = HomeSidebarDissolve(retained: a)
            queued.request(.init(retained: a, incoming: b, moving: true, selectionID: UUID()))
            let firstFade = queued.generation
            if finished { queued.finish(firstFade) }
            queued.request(.init(retained: a, incoming: nil, moving: true, selectionID: next))
            if !finished { queued.finish(firstFade) }
            XCTAssertEqual(queued.origin, b)
            XCTAssertEqual(queued.destination, b)
            XCTAssertEqual(queued.generation, firstFade, "Do not start a B → A fade while C is loading")
            queued.request(.init(retained: a, incoming: c, moving: true, selectionID: next))
            XCTAssertEqual(queued.origin, b)
            XCTAssertEqual(queued.destination, c)
            queued.request(.init(retained: a, incoming: c, moving: false, selectionID: next))
            queued.finish(queued.generation)
            XCTAssertEqual(queued.origin, c)
            XCTAssertFalse(queued.isTransitioning)
        }
    }

    func testSidebarDissolvePreservesDetailUntilTheNextVisibleBanner() throws {
        let art = try image(width: 64, height: 36, left: .white, right: .white)
        let field = HomeSidebarField(image: art, tone: .light, samples: ArtworkColorSamples(image: art, maximumDimension: 12))
        var dissolve = HomeSidebarDissolve(retained: nil)
        dissolve.request(.init(retained: nil, incoming: field, moving: false))
        XCTAssertFalse(dissolve.isTransitioning)
        XCTAssertNil(dissolve.origin)
        let selection = UUID()
        dissolve.request(.init(retained: nil, incoming: nil, moving: true, selectionID: selection))
        dissolve.request(.init(retained: nil, incoming: nil, moving: false, selectionID: selection))
        XCTAssertFalse(dissolve.isTransitioning)
        dissolve.request(.init(retained: nil, incoming: field, moving: false, selectionID: selection))
        XCTAssertTrue(dissolve.isTransitioning, "Even artwork received after settling must fade in")
        let viewport = HomeSidebarViewport(windowSize: CGSize(width: 1220, height: 820), width: 192)
        var blend = HomeSidebarBlend(dissolve: dissolve, viewport: viewport, progress: 0, inkChanged: { _ in })
        XCTAssertEqual(blend.tone, .dark)
        blend.progress = 0.75
        XCTAssertEqual(blend.tone, .light)
        let previous = dissolve.generation
        dissolve.resetToDetail()
        dissolve.request(.init(retained: nil, incoming: field, moving: true))
        dissolve.finish(previous)
        XCTAssertNil(dissolve.origin)
        XCTAssertTrue(dissolve.isTransitioning, "A new detail invalidates the old completion")

        // The tinted upper rows remain brighter over a light detail. At 38%
        // of a fade to white those rows already need dark ink.
        for (left, expected) in [(NSColor.white, DetailArtworkTone.light), (.black, .dark)] {
            let detail = try image(width: 64, height: 36, left: left, right: .black)
            var fromDetail = HomeSidebarDissolve(retained: nil)
            fromDetail.request(.init(retained: nil, incoming: field, moving: true, selectionID: UUID()),
                               detailBackground: detail)
            let midpoint = HomeSidebarBlend(dissolve: fromDetail, viewport: viewport,
                                            progress: 0.38, inkChanged: { _ in })
            XCTAssertEqual(midpoint.tone, expected)
            fromDetail.finish(fromDetail.generation)
            XCTAssertNil(fromDetail.detailColor)
        }
    }

    func testSidebarInkTracksTheVisibleLeadingSliceAcrossAspectRatios() throws {
        let scope = scope(), revision = UUID()
        func snapshot(_ id: String, left: NSColor, right: NSColor) throws -> HomeArtworkSnapshot {
            let art = try image(width: 320, height: 180, left: left, right: right)
            return try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: id, requestKey: id,
                loadedKey: id, image: art, accessRevision: revision))
        }
        // These two posters have the same full-frame average. Preserve the
        // distinct leading crops without flipping ink during either dissolve.
        let left = try snapshot("bright-left", left: .white, right: .black)
        let right = try snapshot("bright-right", left: .black, right: .white)
        let dark = try snapshot("black", left: .black, right: .black)
        for size in [CGSize(width: 1607, height: 978), CGSize(width: 1920, height: 650),
                     CGSize(width: 1060, height: 2410)] {
            for width: CGFloat in [192, 320] {
                let viewport = HomeSidebarViewport(windowSize: size, width: width)
                let scaled = viewport.scaledSize(for: left.image.size)
                XCTAssertEqual(scaled.width / scaled.height, 16.0 / 9, accuracy: 0.001)
                XCTAssertEqual(min(scaled.width / size.width, scaled.height / size.height), 1, accuracy: 0.001)
                let brightEdge = try XCTUnwrap(left.sidebarField).sample(in: viewport)
                let dimEdge = try XCTUnwrap(right.sidebarField).sample(in: viewport)
                XCTAssertGreaterThan(brightEdge.relativeLuminance, dimEdge.relativeLuminance + 0.25)
                for source in [left, right] {
                    let field = try XCTUnwrap(source.sidebarField)
                    var dissolve = HomeSidebarDissolve(retained: field)
                    dissolve.request(.init(retained: field, incoming: dark.sidebarField, moving: true))
                    let blend = HomeSidebarBlend(dissolve: dissolve, viewport: viewport, progress: 0.55, inkChanged: { _ in })
                    XCTAssertEqual(blend.tone, .light, "Window \(size), sidebar \(width), poster \(source.itemID)")
                }
            }
        }
    }

    private func scope(connectionID: UUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                       serverID: String = "server", userID: String = "user",
                       baseURL: String = "https://example.invalid", libraryID: String = "movies",
                       posterRevision: UUID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!) -> HomeArtworkScope {
        HomeArtworkScope(connectionID: connectionID, serverID: serverID, userID: userID,
                         baseURL: baseURL, libraryID: libraryID, posterRevision: posterRevision)
    }

    private func image(width: Int, height: Int, left: NSColor, right: NSColor) throws -> NSImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(left.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(right.cgColor)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: NSSize(width: width, height: height))
    }
}
