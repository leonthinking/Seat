import Combine
import AppKit
import SeatCore
import SwiftUI
import XCTest
@testable import SeatApp

@MainActor
final class DetailPresentationTests: XCTestCase {
    private let bounds = CGRect(x: 192, y: 0, width: 1415, height: 978)
    private let card = CGRect(x: 232, y: 300, width: 160, height: 240)
    private let context = "library|movies|query=|sort=name"

    func testPageTravelKeepsRefreshRegionsStableAndMovesClicksWithTheCard() async throws {
        let size = CGSize(width: 240, height: 96)
        var measured = [ShelfRefreshRegion]()
        var source = CGRect.null
        var clicks = 0
        func page(_ displacement: CGFloat) -> some View {
            ZStack {
                Color.black
                Color.red.frame(width: 80, height: size.height)
                    .contentShape(Rectangle())
                    .onTapGesture { clicks += 1 }
                    .shelfRefreshRegion(cornerRadius: 9)
                    .detailSource(id: "card")
            }
            .frame(width: size.width, height: size.height)
            .shelfRefreshPage()
            .geometryGroup()
            .offset(x: 80 * displacement)
            .shelfRefreshViewport(size)
            .onPreferenceChange(ShelfRefreshRegionsKey.self) { measured = $0 }
            .resolveDetailSourceFrames()
            .onPreferenceChange(DetailSourceFrameKey.self) { source = $0["card"] ?? .null }
        }
        let controller = NSHostingController(rootView: page(0))
        controller.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.contentViewController = nil; window.close() }
        let view = controller.view
        view.frame.size = size
        func click(_ x: CGFloat) throws {
            let point = view.convert(NSPoint(x: x, y: 48), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
            }
        }
        var origin: CGRect?
        for step: CGFloat in [0, 0.5, 1, 0, -0.5, -1, 0] {
            controller.rootView = page(step)
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let region = try XCTUnwrap(measured.first)
            XCTAssertEqual(region.frame.minX, 80, accuracy: 1)
            XCTAssertFalse(source.isNull)
            if let origin { XCTAssertEqual(source.minX, origin.minX + 80 * step, accuracy: 1) }
            else { origin = source }
            for x in stride(from: 10, to: 240, by: 20) {
                let pixel = Int(CGFloat(x * bitmap.pixelsWide) / size.width)
                let color = try XCTUnwrap(bitmap.colorAt(x: pixel, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                XCTAssertEqual(color.redComponent > 0.6, abs(CGFloat(x) - (120 + step * 80)) < 40,
                               "The rendered page must actually travel at step \(step), x=\(x)")
            }
            let before = clicks
            let direction: CGFloat = step >= 0 ? 1 : -1
            try click(120 + step * 80 + direction * 20)
            try await Task.sleep(for: .milliseconds(15))
            XCTAssertEqual(clicks, before + 1, "A click on visible content at \(step) must still reach its target")
            if step != 0 {
                try click(120 - direction * 20)
                try await Task.sleep(for: .milliseconds(15))
                XCTAssertEqual(clicks, before + 1, "The resting layout is not another active target")
            }
        }
    }

    func testMountedCardsKeepCommandIdentityButUseCurrentRouteAndFocusRequest() throws {
        final class Input: ObservableObject {
            @Published var route = "home"
            @Published var request: DetailReturnFocusRequest?
        }
        final class Probe {
            var renders = 0
            var events = [String]()
            var actions = DetailInteractionActions()
            var focus = DetailFocusContext()
        }
        struct Card: View {
            let probe: Probe
            @Environment(\.detailInteractionActions) var actions
            @Environment(\.detailFocusContext) var focus
            var body: some View {
                probe.renders += 1
                probe.actions = actions
                probe.focus = focus
                return Color.clear
            }
        }
        // Only update the parent commands. Keep the same card instance so
        // its own input changes cannot be mistaken for environment updates.
        struct Routes: ViewModifier {
            @ObservedObject var input: Input
            let probe: Probe
            func body(content: Content) -> some View {
                let route = input.route
                content.modifier(DetailCommandsModifier(
                    actions: DetailInteractionActions(goBack: { probe.events.append("back \(route)") }),
                    focus: DetailFocusContext(request: input.request, consume: { id in
                        probe.events.append("\(route) \(id)")
                        return route == "favorites"
                    })))
            }
        }
        let input = Input(), probe = Probe()
        _ = NSApplication.shared
        let host = NSHostingView(rootView: Card(probe: probe).modifier(Routes(input: input, probe: probe)))
        host.frame.size = CGSize(width: 100, height: 100)
        host.layoutSubtreeIfNeeded()
        let firstRenders = probe.renders
        let back = try XCTUnwrap(probe.actions.goBack)
        XCTAssertNil(probe.actions.open)
        XCTAssertNil(probe.actions.showSeries)
        let consume = probe.focus.consume
        back()
        for route in ["favorites", "home", "favorites"] {
            input.route = route
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(probe.renders, firstRenders, "A new handler should not invalidate every card")
        back()
        XCTAssertTrue(consume("card"))
        XCTAssertEqual(probe.events, ["back home", "back favorites", "favorites card"])
        let request = DetailReturnFocusRequest(id: UUID(), sourceID: "card", scope: identity(),
            context: context, detailID: nil, expiresAt: .greatestFiniteMagnitude)
        input.request = request
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(probe.focus.request, request)
        input.request = nil
        input.route = "home"
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(probe.focus.request)
        XCTAssertFalse(consume("other"))
        XCTAssertEqual(probe.events.last, "home other")
    }

    func testDetailHeroColumnsProtectPlaybackAndVersionChoicesAcrossWidths() {
        func frames(_ width: CGFloat, controls: DetailHeroColumns.Controls, longTitle: Bool = false,
                    expanded: Bool = false) -> DetailHeroColumns.Frames {
            DetailHeroColumns.Frames(width: width, controls: controls, expandedOverview: expanded) { index, column in
                switch index {
                case 0: return longTitle && column < 410 ? 200 : 62
                case 1: return controls == .versions ? 190 : 78
                default: return expanded ? 610 : 112
                }
            }
        }
        for controls in DetailHeroColumns.Controls.allCases {
            let wide = frames(1120, controls: controls)
            XCTAssertGreaterThanOrEqual(wide.summary.minX - wide.actions.maxX, 24)
            XCTAssertEqual(wide.summary.maxY, wide.actions.maxY)
            XCTAssertEqual(wide.title.minX, wide.actions.minX)
            XCTAssertGreaterThan(wide.actions.minY, wide.title.maxY)
            XCTAssertGreaterThanOrEqual(wide.actions.width, controls == .versions ? 396 : controls == .episodic ? 356 : 280)
            let expanded = frames(1120, controls: controls, expanded: true)
            XCTAssertEqual(expanded.actions.minY, wide.actions.minY, "Long copy must not push playback below the fold")
            XCTAssertEqual(expanded.height, expanded.summary.height)
            for column in [frames(660, controls: controls), frames(1120, controls: controls, longTitle: true)] {
                XCTAssertGreaterThan(column.summary.minY, column.actions.maxY)
                XCTAssertEqual(column.summary.minX, column.title.minX)
                XCTAssertGreaterThanOrEqual(column.actions.width, 396)
                XCTAssertEqual(column.height, column.summary.maxY)
            }
        }
    }

    func testDetailHeaderOnlyDisplaysTechnicalFactsForTheConfirmedVersion() throws {
        var item = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"movie","Name":"日出","Type":"Movie","ProductionYear":2002,
         "MediaStreams":[{"Type":"Video","Codec":"wrong"}],
         "MediaSources":[{"Id":"one","Container":"mkv","RunTimeTicks":54000000000,
                          "MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Codec":"hevc"}]},
                         {"Id":"two","Container":"mp4","RunTimeTicks":30000000000}]}
        """#.utf8))
        XCTAssertEqual(DetailHeroFacts(item: item, selectedID: "").format, [])
        let first = DetailHeroFacts(item: item, selectedID: "one")
        XCTAssertEqual(first.format, ["MKV", "1920 × 1080", "HEVC"])
        XCTAssertEqual(first.headline, ["2002", "90 分钟"])
        item.mediaSources.reverse()
        let second = DetailHeroFacts(item: item, selectedID: "two")
        XCTAssertEqual(second.format, ["MP4"])
        XCTAssertEqual(second.headline, ["2002", "50 分钟"])
        item.mediaSources.append(item.mediaSources[0])
        XCTAssertTrue(DetailHeroFacts(item: item, selectedID: "two").format.isEmpty)
        XCTAssertTrue(DetailHeroFacts(item: item, selectedID: "expired").format.isEmpty)
    }

    func testDuplicateMediaControlsHaveDistinctStableSourceKeys() {
        let hero = DetailSourceKey(kind: "hero-detail", itemID: "movie")
        let rail = DetailSourceKey(kind: "home-rail", itemID: "movie")
        XCTAssertNotEqual(hero.id, rail.id)
        XCTAssertEqual(hero.id, DetailSourceKey(kind: "hero-detail", itemID: "movie").id)
        XCTAssertNotEqual(DetailSourceKey(kind: "a|b", itemID: "c").id,
                          DetailSourceKey(kind: "a", itemID: "b|c").id)
    }

    func testMotionUsesVisibleSourceDirectionAndFallsBackForMissingOrOffscreenOrigins() {
        let leading = DetailTransitionMotion(sourceFrame: card, bounds: bounds, reduceMotion: false)
        let trailing = DetailTransitionMotion(sourceFrame: CGRect(x: 1400, y: 700, width: 100, height: 200),
                                              bounds: bounds, reduceMotion: false)
        XCTAssertLessThan(leading.offset.width, 0)
        XCTAssertGreaterThan(trailing.offset.width, 0)
        XCTAssertLessThan(leading.offset.height, 0)
        XCTAssertGreaterThan(trailing.offset.height, 0)
        for motion in [leading, trailing] {
            XCTAssertLessThanOrEqual(abs(motion.offset.width), 20)
            XCTAssertLessThanOrEqual(abs(motion.offset.height), 20)
            XCTAssertGreaterThan(motion.scale, 0.95)
            XCTAssertLessThan(motion.scale, 1)
            XCTAssertLessThanOrEqual(motion.duration, 0.25)
        }
        for source in [nil, CGRect.zero, CGRect(x: 0, y: -500, width: 100, height: 100),
                       CGRect(x: CGFloat.infinity, y: 0, width: 100, height: 100)] {
            let fallback = DetailTransitionMotion(sourceFrame: source, bounds: bounds, reduceMotion: false)
            XCTAssertEqual(fallback.offset, CGSize.zero)
            XCTAssertEqual(fallback.scale, 1)
            XCTAssertLessThanOrEqual(fallback.duration, 0.15)
        }
        let reduced = DetailTransitionMotion(sourceFrame: card, bounds: bounds, reduceMotion: true)
        XCTAssertEqual(reduced.offset, .zero)
        XCTAssertEqual(reduced.scale, 1)
        XCTAssertEqual(reduced.duration, 0)
        XCTAssertNil(reduced.animation)
    }

    func testRecommendationDissolvesSymmetricallyWithoutChangingCardMotion() {
        let hero = DetailTransitionMotion(sourceFrame: bounds, bounds: bounds, reduceMotion: false, stationary: true)
        XCTAssertTrue((0.32...0.38).contains(hero.duration), "Give hero copy time to dissolve between layouts")
        let curve = DetailTransitionMotion.heroCurve
        XCTAssertEqual(hero.animation, .timingCurve(curve, duration: hero.duration))
        // The shared picture stays pinned. The first display interval should
        // already move its copy. Both directions settle without overshoot.
        let interval = 1 / (60 * hero.duration)
        XCTAssertGreaterThan(curve.value(at: interval), 0.06)
        XCTAssertGreaterThan(curve.value(at: 1 - interval), 0.99)
        for step in 0..<100 {
            let t = Double(step) / 100
            let delta = curve.value(at: min(1, t + interval)) - curve.value(at: t)
            XCTAssertTrue((0...0.09).contains(delta))
        }
        XCTAssertEqual(hero.offset, .zero)
        XCTAssertEqual(hero.scale, 1)
        let reduced = DetailTransitionMotion(sourceFrame: bounds, bounds: bounds, reduceMotion: true, stationary: true)
        XCTAssertEqual(reduced.duration, 0)
        XCTAssertNil(reduced.animation)
        let ordinary = DetailTransitionMotion(sourceFrame: card, bounds: bounds, reduceMotion: false)
        XCTAssertEqual(ordinary.duration, 0.22)
        XCTAssertEqual(ordinary.animation, .easeOut(duration: ordinary.duration))
    }

    func testSameDetailMetadataRefreshDoesNotReplayOrReplaceItsReturnSource() {
        let presentation = DetailPresentation(), scope = identity()
        let original = open(presentation, item: "movie", source: "hero", scope: scope)
        XCTAssertTrue(presentation.finish(generation: original))
        let refresh = presentation.prepareOpen(itemID: "movie", from: "movie", sourceID: "refresh",
            scope: scope, context: context, sourceFrame: card, bounds: bounds, reduceMotion: false)
        XCTAssertEqual(refresh, original)
        XCTAssertFalse(presentation.isTransitioning)
        back(presentation, from: "movie", to: nil, scope: scope, frames: ["hero": card])
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "hero")
    }

    func testHeroPhaseAndReturnFocusPublishInsideTheNavigationTransaction() {
        let presentation = DetailPresentation(), scope = identity()
        let source = DetailSourceKey(kind: "hero-detail", itemID: "movie").id
        presentation.synchronize(scope: scope, context: context, detailID: nil, bounds: bounds, reduceMotion: false)
        var publications = 0
        let observer = presentation.objectWillChange.sink { _ in publications += 1 }
        defer { observer.cancel() }

        let opening = presentation.prepareOpen(itemID: "movie", from: nil, sourceID: source, scope: scope,
            context: context, sourceFrame: card, bounds: bounds, reduceMotion: false) { token, motion, publish in
            XCTAssertTrue(presentation.openedFromHero)
            XCTAssertTrue(motion.stationary)
            XCTAssertEqual(publications, 0)
            withAnimation(motion.animation) { publish() }
            XCTAssertEqual(presentation.generation, token)
            XCTAssertTrue(presentation.isTransitioning)
            XCTAssertEqual(publications, 1)
        }
        let refreshed = presentation.prepareOpen(itemID: "movie", from: "movie", sourceID: "refresh", scope: scope,
            context: context, sourceFrame: card, bounds: bounds, reduceMotion: false) { token, motion, publish in
            XCTAssertEqual(token, opening)
            XCTAssertEqual(motion, .idle)
            publish()
        }
        XCTAssertEqual(refreshed, opening)
        XCTAssertEqual(publications, 1)
        XCTAssertTrue(presentation.motion.stationary && presentation.isTransitioning)
        XCTAssertTrue(presentation.finish(generation: opening))
        let beforeBack = publications
        let closing = presentation.prepareBack(from: "movie", to: nil, scope: scope, context: context,
            sourceFrames: [source: card], bounds: bounds, reduceMotion: false,
            returningToRecommendation: true, now: 10) { token, motion, publish in
            XCTAssertTrue(motion.stationary)
            XCTAssertNil(presentation.returnFocusRequest)
            XCTAssertEqual(publications, beforeBack)
            withAnimation(motion.animation) { publish() }
            XCTAssertEqual(presentation.generation, token)
            XCTAssertTrue(presentation.isTransitioning)
            XCTAssertEqual(presentation.returnFocusRequest?.sourceID, source)
        }
        XCTAssertFalse(presentation.finish(generation: opening))
        XCTAssertTrue(presentation.finish(generation: closing))
        XCTAssertTrue(consume(presentation, source: source, scope: scope))
        XCTAssertFalse(consume(presentation, source: source, scope: scope))
    }

    func testAllEpisodesBackPreservesTheOriginalHeroAndKeyboardReturn() {
        let presentation = DetailPresentation(), scope = identity()
        let source = DetailSourceKey(kind: "hero-detail", itemID: "series").id
        let opening = open(presentation, item: "series", source: source, scope: scope)
        back(presentation, from: "series", to: "series", scope: scope, frames: [:])
        XCTAssertFalse(presentation.finish(generation: opening))
        XCTAssertFalse(presentation.isTransitioning, "Changing the grid inside the same detail has no new entrance")
        XCTAssertNil(presentation.returnFocusRequest)
        XCTAssertTrue(presentation.openedFromHero)
        presentation.prepareBack(from: "series", to: nil, scope: scope, context: context,
            sourceFrames: [source: card], bounds: bounds, reduceMotion: false, returningToRecommendation: true, now: 10)
        XCTAssertTrue(presentation.motion.stationary)
        XCTAssertTrue(consume(presentation, source: source, scope: scope))
    }

    func testHistoryOnlyDissolvesToTheSameVisibleRecommendationWithoutRestoringFocus() {
        let scope = identity()
        let source = DetailSourceKey(kind: "hero-detail", itemID: "movie").id
        let other = DetailSourceKey(kind: "hero-detail", itemID: "next").id
        func returnsInPlace(_ frames: [String: CGRect], fromHero: Bool = true, target: String? = nil,
                            changeAccount: Bool = false, reduceMotion: Bool = false) -> Bool {
            let presentation = DetailPresentation()
            presentation.synchronize(scope: scope, context: "home", detailID: "movie",
                                     bounds: bounds, reduceMotion: reduceMotion)
            presentation.prepareBack(from: "movie", to: target, scope: changeAccount ? identity(user: "new") : scope,
                context: "home", sourceFrames: frames, bounds: bounds, reduceMotion: reduceMotion,
                returningToRecommendation: fromHero)
            XCTAssertNil(presentation.returnFocusRequest)
            return presentation.motion.stationary
        }
        XCTAssertTrue(returnsInPlace([source: card]))
        XCTAssertFalse(returnsInPlace([source: card], fromHero: false))
        XCTAssertFalse(returnsInPlace([source: card], target: "series"))
        XCTAssertFalse(returnsInPlace([source: card], changeAccount: true))
        XCTAssertFalse(returnsInPlace([source: card], reduceMotion: true))
        XCTAssertFalse(returnsInPlace([source: card.offsetBy(dx: 0, dy: -bounds.height)]))
        XCTAssertFalse(returnsInPlace([other: card]))
        XCTAssertFalse(returnsInPlace([:]))
    }

    func testRemovingARecommendationDuringDetailDiscardsTheFirstReturnAnimationAndFocus() {
        let scope = identity()
        let source = DetailSourceKey(kind: "hero-detail", itemID: "movie").id
        for enabled in [true, false] {
            let presentation = DetailPresentation()
            open(presentation, item: "movie", source: source, scope: scope)
            // A preference update may precede layout, or a reload may replace the slide.
            presentation.prepareBack(from: "movie", to: nil, scope: scope, context: context,
                sourceFrames: enabled ? [:] : [source: card], bounds: bounds, reduceMotion: false,
                returningToRecommendation: enabled)
            XCTAssertEqual(presentation.motion, DetailTransitionMotion(sourceFrame: nil, bounds: bounds, reduceMotion: false))
            XCTAssertNil(presentation.returnFocusRequest)
        }
    }

    func testEpisodeMenuAfterForwardDoesNotLoseTheSeriesRecommendationOnReturn() {
        let presentation = DetailPresentation(), scope = identity()
        let hero = DetailSourceKey(kind: "hero-detail", itemID: "show").id
        let menu = DetailSourceKey(kind: "episode-menu", itemID: "episode").id
        let menuFrame = CGRect(x: 780, y: 560, width: 29, height: 24)
        // History restored the parent without another press on its poster.
        presentation.synchronize(scope: scope, context: "home", detailID: "show", bounds: bounds, reduceMotion: false)
        presentation.prepareOpen(itemID: "episode", from: "show", sourceID: menu, scope: scope,
            context: "home", sourceFrame: menuFrame, bounds: bounds, reduceMotion: false, restoreFocus: false)
        presentation.prepareBack(from: "episode", to: "show", scope: scope, context: "home",
            sourceFrames: [menu: menuFrame], bounds: bounds, reduceMotion: false)
        XCTAssertEqual(presentation.motion, DetailTransitionMotion(sourceFrame: menuFrame, bounds: bounds, reduceMotion: false))
        XCTAssertNil(presentation.returnFocusRequest)
        presentation.prepareBack(from: "show", to: nil, scope: scope, context: "home",
            sourceFrames: [hero: card], bounds: bounds, reduceMotion: false, returningToRecommendation: true)
        XCTAssertTrue(presentation.motion.stationary)
        XCTAssertNil(presentation.returnFocusRequest)
    }

    func testRapidNestedBackUsesModelTargetAndRejectsOldCompletions() {
        let presentation = DetailPresentation(), scope = identity()
        let first = open(presentation, item: "series", source: "library-card", scope: scope)
        XCTAssertTrue(presentation.keepsBrowseSourceVisible)
        let episode = open(presentation, item: "episode", from: "series", source: "episode-row", scope: scope)
        XCTAssertFalse(presentation.keepsBrowseSourceVisible)
        XCTAssertNotEqual(first, episode)
        XCTAssertFalse(presentation.finish(generation: first))
        XCTAssertTrue(presentation.isTransitioning)

        let returned = back(presentation, from: "episode", to: "series", scope: scope,
                            frames: ["episode-row": card])
        XCTAssertFalse(presentation.keepsBrowseSourceVisible)
        XCTAssertFalse(presentation.finish(generation: episode))
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "episode-row")
        XCTAssertEqual(presentation.returnFocusRequest?.detailID, "series")
        XCTAssertFalse(consume(presentation, source: "episode-row", scope: scope, detailID: "series", visible: false))
        XCTAssertTrue(consume(presentation, source: "episode-row", scope: scope, detailID: "series"))
        XCTAssertFalse(consume(presentation, source: "episode-row", scope: scope, detailID: "series"))
        XCTAssertTrue(presentation.finish(generation: returned))

        back(presentation, from: "series", to: nil, scope: scope, frames: ["library-card": card])
        XCTAssertTrue(presentation.keepsBrowseSourceVisible)
        XCTAssertTrue(presentation.finish(generation: presentation.generation))
        XCTAssertFalse(presentation.keepsBrowseSourceVisible)
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "library-card")
        XCTAssertNil(presentation.returnFocusRequest?.detailID)
    }

    func testNewOpenDuringBackCancelsPendingReturnFocusAndOldAnimation() {
        let presentation = DetailPresentation(), scope = identity()
        open(presentation, item: "first", source: "first-card", scope: scope)
        let returning = back(presentation, from: "first", to: nil, scope: scope, frames: ["first-card": card])
        XCTAssertNotNil(presentation.returnFocusRequest)
        let next = open(presentation, item: "second", source: "second-card", scope: scope)
        XCTAssertNil(presentation.returnFocusRequest)
        XCTAssertFalse(presentation.finish(generation: returning))
        XCTAssertTrue(presentation.isTransitioning)
        XCTAssertTrue(presentation.finish(generation: next))
        back(presentation, from: "second", to: nil, scope: scope, frames: ["second-card": card])
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "second-card")
    }

    func testEveryIdentityFieldAndRouteChangeInvalidateVisualsAndFocusEvenForSameMedia() {
        let original = identity()
        let replacements = [identity(connectionID: UUID()), identity(server: "other-server"),
            identity(user: "other-user"), identity(url: "https://other.invalid"),
            identity(library: "other-library"), identity(revision: UUID())]
        for replacement in replacements + [original] {
            let presentation = DetailPresentation()
            open(presentation, item: "movie", source: "card", scope: original)
            let returning = back(presentation, from: "movie", to: nil, scope: original, frames: ["card": card])
            presentation.synchronize(scope: replacement, context: replacement == original ? "home" : context,
                                     detailID: nil, bounds: bounds, reduceMotion: false)
            XCTAssertNil(presentation.returnFocusRequest)
            XCTAssertFalse(presentation.isTransitioning)
            XCTAssertFalse(presentation.finish(generation: returning))
            back(presentation, from: "movie", to: nil, scope: replacement, frames: ["card": card])
            XCTAssertNil(presentation.returnFocusRequest, "Invalidation cannot resurrect the old control by matching item ID")
        }
    }

    func testResizeCancelsOldAnimationButKeepsCurrentVisitReturnProvenance() {
        let presentation = DetailPresentation(), scope = identity()
        let entering = open(presentation, item: "movie", source: "card", scope: scope)
        let resized = CGRect(x: 250, y: 0, width: 1000, height: 820)
        presentation.synchronize(scope: scope, context: context, detailID: "movie", bounds: resized, reduceMotion: false)
        XCTAssertFalse(presentation.isTransitioning)
        XCTAssertFalse(presentation.finish(generation: entering))
        presentation.prepareBack(from: "movie", to: nil, scope: scope, context: context,
            sourceFrames: ["card": card], bounds: resized, reduceMotion: false, now: 10)
        XCTAssertTrue(DetailTransitionMotion.isVisible(card, in: resized))
        XCTAssertEqual(presentation.motion, DetailTransitionMotion(sourceFrame: nil, bounds: resized, reduceMotion: false),
                       "The old layout's card can still intersect the new viewport without being the correct anchor")
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "card")
        XCTAssertTrue(presentation.consumeReturnFocus(sourceID: "card", scope: scope, context: context, detailID: nil,
            isVisible: true, frame: card.offsetBy(dx: 58, dy: 0), viewport: resized, now: 10.2))
    }

    func testSwitchingTabsAfterHeroReturnDoesNotRepublishTheSettledTransition() {
        let scope = identity()
        let source = DetailSourceKey(kind: "hero-detail", itemID: "movie").id
        for completed in [true, false] {
            let presentation = DetailPresentation()
            let entering = presentation.prepareOpen(itemID: "movie", from: nil, sourceID: source,
                scope: scope, context: "home", sourceFrame: card, bounds: bounds, reduceMotion: false)
            let entrance = presentation.motion
            XCTAssertTrue(entrance.stationary)
            XCTAssertTrue(presentation.finish(generation: entering))
            XCTAssertEqual(presentation.motion, entrance, "The mounted detail still needs its transition")

            let returning = presentation.prepareBack(from: "movie", to: nil, scope: scope, context: "home",
                sourceFrames: [source: card], bounds: bounds, reduceMotion: false, returningToRecommendation: true, now: 10)
            XCTAssertTrue(presentation.motion.stationary && presentation.isTransitioning)
            XCTAssertEqual(presentation.returnFocusRequest?.sourceID, source)
            var publications = 0
            let observer = presentation.objectWillChange.sink { _ in publications += 1 }
            defer { observer.cancel() }
            if completed {
                XCTAssertTrue(presentation.finish(generation: returning))
                XCTAssertFalse(presentation.isTransitioning)
                XCTAssertEqual(publications, 1, "Settle the return in one update")
                XCTAssertTrue(presentation.consumeReturnFocus(sourceID: source, scope: scope, context: "home",
                    detailID: nil, isVisible: true, frame: card, viewport: bounds, now: 10.5))
                XCTAssertNil(presentation.returnFocusRequest)
            }

            publications = 0
            presentation.synchronize(scope: scope, context: "favorites", detailID: nil, bounds: bounds, reduceMotion: false)
            if completed {
                XCTAssertEqual(publications, 0, "The first tab switch after Back should have no transition left to clear")
            } else {
                XCTAssertGreaterThan(publications, 0, "An interrupted return must notify its observers")
            }
            XCTAssertFalse(presentation.isTransitioning)
            XCTAssertEqual(presentation.motion, .idle)
            XCTAssertNil(presentation.returnFocusRequest)
            XCTAssertFalse(presentation.finish(generation: returning))
        }
    }

    func testReopeningAfterSettledReturnRetiresUnconsumedHeroFocusAndLateCompletion() {
        let original = identity()
        let source = DetailSourceKey(kind: "hero-detail", itemID: "movie").id
        for nextScope in [original, identity(user: "other-user")] {
            let presentation = DetailPresentation()
            let entering = open(presentation, item: "movie", source: source, scope: original)
            XCTAssertTrue(presentation.finish(generation: entering))
            let returning = presentation.prepareBack(from: "movie", to: nil, scope: original, context: context,
                sourceFrames: [source: card], bounds: bounds, reduceMotion: false, returningToRecommendation: true, now: 10)
            XCTAssertTrue(presentation.finish(generation: returning))
            XCTAssertEqual(presentation.motion, .idle)
            XCTAssertEqual(presentation.returnFocusRequest?.sourceID, source)

            let next = open(presentation, item: "movie", source: source, scope: nextScope)
            XCTAssertNil(presentation.returnFocusRequest)
            XCTAssertFalse(consume(presentation, source: source, scope: original))
            XCTAssertFalse(presentation.finish(generation: returning))
            XCTAssertTrue(presentation.isTransitioning && presentation.motion.stationary)
            XCTAssertTrue(presentation.finish(generation: next))
        }
    }

    func testIdleTabAndSearchChangesRetireStaleCompletionsWithoutRepublishingTheWindow() {
        let presentation = DetailPresentation(), scope = identity()
        var count = 0
        let subscription = presentation.objectWillChange.sink { _ in count += 1 }
        defer { subscription.cancel() }
        for route in ["home", "favorites", "home", "search", context] {
            let previous = presentation.generation
            presentation.synchronize(scope: scope, context: route, detailID: nil, bounds: bounds, reduceMotion: false)
            XCTAssertFalse(presentation.finish(generation: previous))
            XCTAssertEqual(count, 0)
        }
        let entering = open(presentation, item: "movie", source: "card", scope: scope)
        XCTAssertTrue(presentation.isTransitioning)
        XCTAssertEqual(count, 1)
        presentation.synchronize(scope: scope, context: "favorites", detailID: nil, bounds: bounds, reduceMotion: false)
        XCTAssertFalse(presentation.finish(generation: entering))
        XCTAssertFalse(presentation.isTransitioning)
        XCTAssertEqual(presentation.motion, .idle)
        XCTAssertEqual(count, 2)
    }

    func testSidebarResizingDoesNotPublishOnIdleBrowseOrSettledDetail() {
        let presentation = DetailPresentation(), scope = identity()
        presentation.synchronize(scope: scope, context: context, detailID: nil, bounds: bounds, reduceMotion: false)
        var publications = 0
        let subscription = presentation.objectWillChange.sink { _ in publications += 1 }
        defer { subscription.cancel() }

        for detailID: String? in [nil, "movie"] {
            if let detailID {
                let entering = open(presentation, item: detailID, source: "card", scope: scope)
                let transition = presentation.motion
                XCTAssertTrue(presentation.finish(generation: entering))
                XCTAssertFalse(presentation.isTransitioning)
                XCTAssertEqual(presentation.motion, transition)
            }
            let original = presentation.generation
            publications = 0
            presentation.cancelReturnFocus()
            for x in [128, 64, 0, 64, 128, 192] {
                let frame = CGRect(x: CGFloat(x), y: 0, width: bounds.maxX - CGFloat(x), height: bounds.height)
                presentation.synchronize(scope: scope, context: context, detailID: detailID,
                                         bounds: frame, reduceMotion: false)
            }
            // The root's completion task can also run for an idle generation.
            presentation.finish(generation: original)
            XCTAssertEqual(presentation.generation, original)
            XCTAssertEqual(publications, 0, "Resizing an idle page must not invalidate its root view")
        }
        back(presentation, from: "movie", to: nil, scope: scope, frames: ["card": card])
        XCTAssertEqual(presentation.motion, DetailTransitionMotion(sourceFrame: card, bounds: bounds, reduceMotion: false),
                       "An unchanged final viewport should retain its directional animation")
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "card")
    }

    func testSidebarResizingCancelsSettledReturnFocusOnlyOnceIncludingReducedMotion() {
        let scope = identity()
        for reduced in [false, true] {
            let presentation = DetailPresentation()
            presentation.prepareOpen(itemID: "movie", from: nil, sourceID: "card", scope: scope,
                context: context, sourceFrame: card, bounds: bounds, reduceMotion: reduced)
            let returning = presentation.prepareBack(from: "movie", to: nil, scope: scope, context: context,
                sourceFrames: ["card": card], bounds: bounds, reduceMotion: reduced)
            presentation.finish(generation: returning)
            XCTAssertNotNil(presentation.returnFocusRequest)
            presentation.synchronize(scope: scope, context: context, detailID: nil,
                                     bounds: bounds.offsetBy(dx: -16, dy: 0), reduceMotion: reduced)
            XCTAssertNil(presentation.returnFocusRequest)
            XCTAssertFalse(presentation.finish(generation: returning))
            let settled = presentation.generation
            presentation.synchronize(scope: scope, context: context, detailID: nil,
                                     bounds: bounds.offsetBy(dx: -32, dy: 0), reduceMotion: reduced)
            XCTAssertEqual(presentation.generation, settled)
        }
    }

    func testReduceMotionChangeImmediatelySettlesAndInvalidatesOldCompletion() {
        let presentation = DetailPresentation(), scope = identity()
        let entering = open(presentation, item: "movie", source: "card", scope: scope)
        presentation.synchronize(scope: scope, context: context, detailID: "movie", bounds: bounds, reduceMotion: true)
        XCTAssertFalse(presentation.isTransitioning)
        XCTAssertEqual(presentation.motion.offset, .zero)
        XCTAssertEqual(presentation.motion.scale, 1)
        XCTAssertNil(presentation.motion.animation)
        XCTAssertFalse(presentation.finish(generation: entering))
        presentation.prepareBack(from: "movie", to: nil, scope: scope, context: context,
            sourceFrames: ["card": card], bounds: bounds, reduceMotion: true, now: 10)
        XCTAssertFalse(presentation.isTransitioning)
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "card", "Reduced motion must not discard keyboard provenance")
    }

    func testFocusRequiresCurrentVisibleSourceAndExpiresOrCancelsWithNewUserIntent() {
        let presentation = DetailPresentation(), scope = identity()
        open(presentation, item: "movie", source: "card", scope: scope)
        back(presentation, from: "movie", to: nil, scope: scope, frames: ["card": card])
        XCTAssertFalse(consume(presentation, source: "other-card", scope: scope))
        XCTAssertFalse(consume(presentation, source: "card", scope: identity(user: "other")))
        XCTAssertFalse(consume(presentation, source: "card", scope: scope, detailID: "other-detail"))
        XCTAssertFalse(consume(presentation, source: "card", scope: scope, visible: false))
        XCTAssertFalse(presentation.consumeReturnFocus(sourceID: "card", scope: scope, context: context,
            detailID: nil, isVisible: true, frame: CGRect(x: 0, y: -1000, width: 100, height: 100), viewport: bounds, now: 10.2))
        XCTAssertFalse(presentation.consumeReturnFocus(sourceID: "card", scope: scope, context: "other-route",
            detailID: nil, isVisible: true, frame: card, viewport: bounds, now: 10.2))
        XCTAssertNotNil(presentation.returnFocusRequest)
        XCTAssertFalse(consume(presentation, source: "card", scope: scope, now: 12))
        XCTAssertNil(presentation.returnFocusRequest)

        open(presentation, item: "movie", source: "card", scope: scope)
        back(presentation, from: "movie", to: nil, scope: scope, frames: ["card": card])
        presentation.cancelReturnFocus()
        XCTAssertFalse(consume(presentation, source: "card", scope: scope))
    }

    func testMouseOriginAndUnknownNavigationDoNotInventKeyboardFocus() {
        let presentation = DetailPresentation(), scope = identity()
        presentation.prepareOpen(itemID: "movie", from: nil, sourceID: "card", scope: scope, context: context,
            sourceFrame: card, bounds: bounds, reduceMotion: false, restoreFocus: false)
        back(presentation, from: "movie", to: nil, scope: scope, frames: ["card": card])
        XCTAssertNil(presentation.returnFocusRequest)

        open(presentation, item: "movie", source: "card", scope: scope)
        presentation.synchronize(scope: scope, context: context, detailID: "external", bounds: bounds, reduceMotion: false)
        back(presentation, from: "external", to: nil, scope: scope, frames: ["card": card])
        XCTAssertNil(presentation.returnFocusRequest)
    }

    @discardableResult
    private func open(_ value: DetailPresentation, item: String, from: String? = nil,
                      source: String, scope: HomeArtworkScope) -> UUID {
        value.prepareOpen(itemID: item, from: from, sourceID: source, scope: scope, context: context,
                          sourceFrame: card, bounds: bounds, reduceMotion: false)
    }

    @discardableResult
    private func back(_ value: DetailPresentation, from: String, to: String?, scope: HomeArtworkScope,
                      frames: [String: CGRect]) -> UUID {
        value.prepareBack(from: from, to: to, scope: scope, context: context,
                          sourceFrames: frames, bounds: bounds, reduceMotion: false, now: 10)
    }

    private func consume(_ value: DetailPresentation, source: String, scope: HomeArtworkScope,
                         detailID: String? = nil, visible: Bool = true, now: TimeInterval = 10.2) -> Bool {
        value.consumeReturnFocus(sourceID: source, scope: scope, context: context, detailID: detailID,
                                 isVisible: visible, frame: card, viewport: bounds, now: now)
    }

    private func identity(connectionID: UUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                          server: String = "server", user: String = "user", url: String = "https://fixture.invalid",
                          library: String = "movies", revision: UUID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!) -> HomeArtworkScope {
        HomeArtworkScope(connectionID: connectionID, serverID: server, userID: user,
                         baseURL: url, libraryID: library, posterRevision: revision)
    }
}
