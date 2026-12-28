import Foundation
import SwiftUI
import SeatCore

/// A movie may appear in several places at once. An entrance belongs to a
/// particular control, not just to the media ID shared by those controls.
struct DetailSourceKey: Hashable, Identifiable {
    let kind: String
    let itemID: String
    var id: String { String(reflecting: [kind, itemID]) }
}

struct DetailSourceFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct DetailSourceBounds: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

extension View {
    func detailSource(id: String) -> some View {
        anchorPreference(key: DetailSourceBounds.self, value: .bounds) { [id: $0] }
    }

    // Resolve all controls in one window coordinate system, including
    // scrolling, the moving search page and the split view's leading inset.
    func resolveDetailSourceFrames() -> some View {
        backgroundPreferenceValue(DetailSourceBounds.self) { anchors in
            GeometryReader { window in
                let origin = window.frame(in: .global).origin
                Color.clear.preference(key: DetailSourceFrameKey.self,
                    value: anchors.mapValues { window[$0].offsetBy(dx: origin.x, dy: origin.y) })
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// Child controls retain their normal model actions when no root coordinator
/// is present (for example, a small isolated component preview).
struct DetailInteractionActions {
    var open: ((MediaItem, String, Bool) -> Void)?
    var goBack: (() -> Void)?
    var showSeries: ((MediaItem, String, Bool) -> Void)?

    init(open: ((MediaItem, String, Bool) -> Void)? = nil, goBack: (() -> Void)? = nil,
         showSeries: ((MediaItem, String, Bool) -> Void)? = nil) {
        self.open = open; self.goBack = goBack; self.showSeries = showSeries
    }
}

private struct DetailInteractionActionsKey: EnvironmentKey {
    static let defaultValue = DetailInteractionActions()
}

extension EnvironmentValues {
    var detailInteractionActions: DetailInteractionActions {
        get { self[DetailInteractionActionsKey.self] }
        set { self[DetailInteractionActionsKey.self] = newValue }
    }
}

/// Fade the detail surface once. Applying opacity independently to its
/// sharp image and the field behind it lets the field bleed through.
private struct HeroDissolve: ViewModifier {
    let opacity: Double
    func body(content: Content) -> some View {
        content.environment(\.heroAtHome, opacity == 0).compositingGroup().opacity(opacity)
    }
}

/// A restrained hint of the originating control's direction. It deliberately
/// does not pretend a landscape banner and a portrait poster are the same image.
struct DetailTransitionMotion: Equatable {
    static let idle = DetailTransitionMotion(sourceFrame: nil, bounds: .zero, reduceMotion: true)

    let offset: CGSize
    let scale: CGFloat
    let anchor: UnitPoint
    let duration: TimeInterval
    let stationary: Bool

    init(sourceFrame: CGRect?, bounds: CGRect, reduceMotion: Bool, stationary: Bool = false) {
        self.stationary = stationary && !reduceMotion
        guard !reduceMotion else {
            offset = .zero; scale = 1; anchor = .center; duration = 0
            return
        }
        if stationary {
            // Home and detail already share one crop. Moving either copy of
            // the picture would double its edges during the dissolve.
            offset = .zero; scale = 1; anchor = .center; duration = 0.35
            return
        }
        guard let sourceFrame, Self.isVisible(sourceFrame, in: bounds) else {
            offset = .zero; scale = 1; anchor = .center; duration = 0.14
            return
        }
        let visibleFrame = sourceFrame.intersection(bounds)
        let x = min(1, max(0, (visibleFrame.midX - bounds.minX) / bounds.width))
        let y = min(1, max(0, (visibleFrame.midY - bounds.minY) / bounds.height))
        offset = CGSize(width: (x - 0.5) * 32, height: (y - 0.5) * 24)
        scale = 0.985; anchor = UnitPoint(x: x, y: y); duration = 0.22
    }

    // Both halves already share the picture. A deliberate click should
    // start moving the title on the first frame. Use the same curve in
    // either direction without changing the time budget or the card path.
    static let heroCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.20, y: 0.32),
                                            endControlPoint: UnitPoint(x: 0.52, y: 1))

    var animation: Animation? {
        guard duration > 0 else { return nil }
        return stationary ? .timingCurve(Self.heroCurve, duration: duration) : .easeOut(duration: duration)
    }
    var transition: AnyTransition {
        guard duration > 0 else { return .identity }
        if stationary {
            return .modifier(active: HeroDissolve(opacity: 0), identity: HeroDissolve(opacity: 1))
        }
        return .opacity.combined(with: .offset(x: offset.width, y: offset.height))
            .combined(with: .scale(scale: scale, anchor: anchor))
    }

    static func isVisible(_ frame: CGRect, in bounds: CGRect) -> Bool {
        func valid(_ rect: CGRect) -> Bool {
            [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite)
                && rect.width > 0 && rect.height > 0
        }
        guard valid(frame), valid(bounds) else { return false }
        let intersection = frame.intersection(bounds)
        return !intersection.isNull && intersection.width > 1 && intersection.height > 1
    }
}

struct DetailReturnFocusRequest: Identifiable, Equatable {
    let id: UUID
    let sourceID: String
    let scope: HomeArtworkScope
    let context: String
    let detailID: String?
    let expiresAt: TimeInterval
}

/// Process-local visual provenance only. ApplicationModel owns the real detail
/// history and resolves every target; this coordinator never navigates or loads.
@MainActor
final class DetailPresentation: ObservableObject {
    private struct Visit {
        let itemID: String
        let sourceID: String?
        let sourceBounds: CGRect
        let restoresFocus: Bool
        var fromHero: Bool { sourceID == DetailSourceKey(kind: "hero-detail", itemID: itemID).id }
    }

    private struct Phase {
        var motion = DetailTransitionMotion.idle
        var moving = false
    }

    // A new animation publishes its motion and activity together. Retiring
    // a stale completion on an idle tab needs no second window update.
    private(set) var generation = UUID()
    @Published private var phase = Phase()
    var isTransitioning: Bool { phase.moving }
    var motion: DetailTransitionMotion { phase.motion }
    @Published private(set) var returnFocusRequest: DetailReturnFocusRequest?
    private var crossesBrowseBoundary = false
    var keepsBrowseSourceVisible: Bool { isTransitioning && crossesBrowseBoundary }
    private var visits: [Visit] = []
    var openedFromHero: Bool { visits.last?.fromHero == true }
    private var scope: HomeArtworkScope?
    private var context = ""
    private var detailID: String?
    private var bounds = CGRect.zero
    private var reduceMotion = false
    private var hasEnvironment = false

    // The window chooses the SwiftUI transaction after the real source and
    // target have been resolved. Publish the phase inside that transaction.
    typealias Present = (_ generation: UUID, _ motion: DetailTransitionMotion, _ publish: () -> Void) -> Void

    /// Returns a generation token for a presentation-only completion callback.
    /// Reopening the same detail is metadata refresh, not a new visual entrance.
    @discardableResult
    func prepareOpen(itemID: String, from currentDetailID: String?, sourceID: String?,
                     scope: HomeArtworkScope?, context: String, sourceFrame: CGRect?,
                     bounds: CGRect, reduceMotion: Bool, restoreFocus: Bool = true,
                     present: Present = { _, _, publish in publish() }) -> UUID {
        setEnvironment(scope: scope, context: context, bounds: bounds, reduceMotion: reduceMotion)
        guard !itemID.isEmpty, currentDetailID != itemID || detailID != itemID else {
            // Let metadata refresh without adding a second completion to
            // an entrance that is still carrying this generation.
            present(generation, .idle, {})
            return generation
        }
        if currentDetailID == nil {
            visits = []
        } else if visits.last?.itemID != currentDetailID {
            visits = [Visit(itemID: currentDetailID!, sourceID: nil, sourceBounds: bounds, restoresFocus: false)]
        }
        visits.append(Visit(itemID: itemID, sourceID: normalized(sourceID), sourceBounds: bounds, restoresFocus: restoreFocus))
        detailID = itemID
        crossesBrowseBoundary = currentDetailID == nil
        return start(sourceFrame: scope == nil ? nil : sourceFrame, bounds: bounds, reduceMotion: reduceMotion,
                     stationary: openedFromHero, present: present)
    }

    /// `targetDetailID` is the result already resolved by ApplicationModel.
    /// Nested returns use the departing detail's entrance in its parent; a
    /// return to browsing uses the first entrance, never an episode row.
    @discardableResult
    func prepareBack(from currentDetailID: String, to targetDetailID: String?, scope: HomeArtworkScope?,
                     context: String, sourceFrames: [String: CGRect], bounds: CGRect,
                     reduceMotion: Bool, returningToRecommendation: Bool = false,
                     now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                     present: Present = { _, _, publish in publish() }) -> UUID {
        setEnvironment(scope: scope, context: context, bounds: bounds, reduceMotion: reduceMotion)
        // The all-episodes grid is a visit within the same detail. Retire
        // overlapping animations without popping the original entrance.
        if targetDetailID == currentDetailID {
            if detailID != currentDetailID { visits = [] }
            detailID = currentDetailID
            cancelMotion()
            cancelReturnFocus()
            present(generation, motion, {})
            return generation
        }
        var origin: Visit?
        if visits.last?.itemID == currentDetailID {
            if let targetDetailID, let target = visits.dropLast().lastIndex(where: { $0.itemID == targetDetailID }) {
                origin = visits.last
                visits.removeSubrange((target + 1)...)
            } else if targetDetailID == nil {
                origin = visits.first
                visits = []
            } else {
                visits = []
            }
        } else { visits = [] }
        // A history visit may have no source, even after a trip through a
        // nested episode. Only the currently visible slide can own a dissolve.
        let heroID = DetailSourceKey(kind: "hero-detail", itemID: currentDetailID).id
        let stationary = returningToRecommendation && targetDetailID == nil && scope != nil
            && detailID == currentDetailID && (origin?.sourceID == nil || origin?.sourceID == heroID)
            && sourceFrames[heroID].map { DetailTransitionMotion.isVisible($0, in: bounds) } == true
        if origin?.fromHero == true && !stationary { origin = nil }
        detailID = targetDetailID
        let sourceID = origin?.sourceID
        // Hidden browse grids keep their old layout during sidebar motion. A
        // different viewport invalidates the animation anchor, not the ID used
        // for keyboard focus after the grid resumes live layout.
        let hasCurrentLayout = scope != nil && origin?.sourceBounds == bounds
        crossesBrowseBoundary = targetDetailID == nil
        let focus: DetailReturnFocusRequest?
        if let sourceID, origin?.restoresFocus == true, let scope {
            focus = DetailReturnFocusRequest(id: UUID(), sourceID: sourceID, scope: scope,
                context: context, detailID: targetDetailID, expiresAt: now + 1)
        } else { focus = nil }
        return start(sourceFrame: hasCurrentLayout ? sourceID.flatMap { sourceFrames[$0] } : nil,
                     bounds: bounds, reduceMotion: reduceMotion, stationary: stationary,
                     focus: focus, present: present)
    }

    /// Call when identity, route/filter scope, external navigation, geometry or
    /// accessibility changes. No transition may keep old-account visuals alive.
    func synchronize(scope: HomeArtworkScope?, context: String, detailID: String?,
                     bounds: CGRect, reduceMotion: Bool) {
        let environmentChanged = !hasEnvironment || self.scope != scope || self.context != context
        let geometryChanged = self.bounds != bounds
        let motionChanged = self.reduceMotion != reduceMotion
        setEnvironment(scope: scope, context: context, bounds: bounds, reduceMotion: reduceMotion)
        if environmentChanged {
            // setEnvironment already invalidated the old route and its completion.
            self.detailID = detailID
        } else if self.detailID != detailID {
            visits = []
            self.detailID = detailID
            cancelMotion()
            cancelReturnFocus()
        } else if motionChanged || (geometryChanged && (isTransitioning || returnFocusRequest != nil)) {
            // Each divider step changes bounds. Only an active transition or
            // pending keyboard return still depends on the previous geometry.
            cancelMotion()
            cancelReturnFocus()
        }
    }

    @discardableResult
    func finish(generation token: UUID) -> Bool {
        guard token == generation else { return false }
        // A mounted detail still needs its transition. After returning to
        // browsing, retire it in this same update so the next tab change
        // doesn't invalidate the entire window just to reset the motion.
        if isTransitioning {
            phase = detailID == nil ? Phase() : Phase(motion: motion, moving: false)
        }
        return true
    }

    func cancelReturnFocus() {
        if returnFocusRequest != nil { returnFocusRequest = nil }
    }

    /// A late catalog reply or stale hidden surface cannot consume the request.
    /// The caller sets its local FocusState only after this returns true.
    @discardableResult
    func consumeReturnFocus(sourceID: String, scope: HomeArtworkScope?, context: String, detailID: String?,
                            isVisible: Bool, frame: CGRect?, viewport: CGRect,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let request = returnFocusRequest else { return false }
        guard now <= request.expiresAt else { returnFocusRequest = nil; return false }
        guard request.sourceID == sourceID, request.scope == scope, request.context == context,
              request.detailID == detailID, self.detailID == detailID, isVisible,
              let frame, DetailTransitionMotion.isVisible(frame, in: viewport) else { return false }
        returnFocusRequest = nil
        return true
    }

    private func normalized(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func setEnvironment(scope: HomeArtworkScope?, context: String, bounds: CGRect, reduceMotion: Bool) {
        if !hasEnvironment || self.scope != scope || self.context != context {
            visits = []
            detailID = nil
            cancelReturnFocus()
            cancelMotion()
        }
        self.scope = scope; self.context = context; self.bounds = bounds
        self.reduceMotion = reduceMotion; hasEnvironment = true
    }

    private func start(sourceFrame: CGRect?, bounds: CGRect, reduceMotion: Bool, stationary: Bool,
                       focus: DetailReturnFocusRequest? = nil, present: Present) -> UUID {
        let token = UUID()
        let next = DetailTransitionMotion(sourceFrame: sourceFrame, bounds: bounds, reduceMotion: reduceMotion,
                                          stationary: stationary)
        present(token, next) {
            if focus == nil { cancelReturnFocus() }
            generation = token
            phase = Phase(motion: next, moving: next.duration > 0)
            if let focus { returnFocusRequest = focus }
        }
        return token
    }

    private func cancelMotion() {
        generation = UUID()
        if isTransitioning || motion != .idle { phase = Phase() }
    }
}
