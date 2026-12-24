import Foundation
import SwiftUI

/// The poster and its surrounding colour fields follow the same motion.
enum SeatMotion {
    static let posterDuration: Double = 0.62
    static let posterCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.25, y: 0.04),
                                             endControlPoint: UnitPoint(x: 0.75, y: 0.96))
    static let posterDissolve: Animation = .timingCurve(posterCurve, duration: posterDuration)

    enum Travel {
        case automatic, manual, redirect

        var animation: Animation {
            switch self {
            case .automatic: posterDissolve
            case .manual: .timingCurve(0.22, 0.16, 0.68, 1, duration: 0.55)
            case .redirect: .smooth(duration: 0.36)
            }
        }
    }

    /// SwiftUI's model value is already the endpoint during interpolation.
    /// Keep the same physical axis and layer order when the input reverses.
    struct Drive {
        private let initial: Travel
        private var active: Int?
        private var redirected = false
        private(set) var returning = false
        var progress: Double

        init(_ initial: Travel = .automatic, progress: Double = 0) {
            self.initial = initial
            self.progress = progress
        }

        var target: Double { returning ? 0 : 1 }
        var travel: Travel { returning || redirected ? .redirect : initial }
        var needsLayout: Bool { active == nil && progress != target }

        mutating func reverse() {
            if active != nil || progress != 0 { redirected = true }
            returning.toggle()
        }

        /// A double reversal in one update can end at the original target.
        /// Keep the existing animation's real completion in that case.
        func canStart(_ token: Int) -> Bool {
            active != token && (active == nil || progress != target)
        }

        mutating func start(_ token: Int) {
            guard canStart(token) else { return }
            active = token
            progress = target
        }

        mutating func completed(_ token: Int) -> Bool {
            guard token == active else { return false }
            active = nil
            return progress == target
        }
    }
}

/// Presentation state is separate from the user's requested selection. While a
/// slide is moving, reverse input retargets the same pair of surfaces. Other
/// destinations coalesce until the visible pair has finished.
struct HomeCarouselMotion {
    enum Input { case automatic, step, selection }

    private(set) var currentID: String?
    // Unlike the animation generation, this survives a reset to the same slide.
    // A fresh carousel's initial presentation has no explicit selection.
    private(set) var selectionID: UUID?
    private(set) var outgoingID: String?
    private(set) var direction = 1
    private var animation = SeatMotion.Drive(progress: 1)
    private(set) var generation = 0
    private(set) var pendingID: String?
    private var pendingDirection = 1
    private var preparingArrival = true
    var travel: SeatMotion.Travel { animation.travel }
    var returning: Bool { animation.returning }
    var progress: Double { animation.progress }
    var needsLayout: Bool { animation.needsLayout }

    var isTransitioning: Bool { outgoingID != nil }
    var originID: String? { returning ? currentID : outgoingID }
    var target: Double { animation.target }

    // Pausing a settled cover and then hiding Home can happen in the same
    // click. Neither should start a new generation of the animation task.
    func needsSettlement(at selectedID: String?) -> Bool {
        isTransitioning || currentID != selectedID
    }

    /// Used when the source, recommendation set, visibility or motion policy
    /// changes. Completion callbacks belonging to the old presentation expire.
    mutating func reset(to id: String?) {
        generation &+= 1
        display(id)
        outgoingID = nil
        pendingID = nil
        pendingDirection = 1
        preparingArrival = true
        direction = 1
        animation = .init(progress: 1)
    }

    /// Returns true when a new animation or a redirect needs to be driven.
    @discardableResult
    mutating func request(id: String, direction requestedDirection: Int, animated: Bool,
                          input: Input = .step) -> Bool {
        guard !id.isEmpty else { return false }
        guard animated, currentID != nil else {
            reset(to: id)
            return false
        }
        if isTransitioning {
            // Two consecutive steps in the same direction can also reach the
            // outgoing item in a two-item carousel. Preserve that full lap.
            if id == outgoingID, input == .selection || normalized(requestedDirection) != direction {
                generation &+= 1
                outgoingID = currentID
                display(id)
                direction = -direction
                animation.reverse()
                pendingID = nil
                preparingArrival.toggle()
                return true
            }
            // Returning to the already arriving slide cancels a queued jump.
            pendingID = id == currentID ? nil : id
            pendingDirection = normalized(requestedDirection)
            // Once a second input has mounted the next neighbour, keep it
            // mounted even if a third input arrives before prefetch starts.
            if pendingID != nil { preparingArrival = true }
            return false
        }
        guard id != currentID else { return false }
        begin(id: id, direction: requestedDirection, travel: input == .automatic ? .automatic : .manual)
        return true
    }

    func canDrive(_ token: Int) -> Bool {
        generation == token && isTransitioning && animation.canStart(token)
    }

    mutating func drive(generation token: Int) {
        guard generation == token, isTransitioning else { return }
        animation.start(token)
    }

    mutating func completeDrive(_ token: Int) {
        guard animation.completed(token) else { return }
        _ = finish(generation: generation)
    }

    mutating func setProgress(_ value: Double, generation expectedGeneration: Int) {
        guard generation == expectedGeneration, isTransitioning, value.isFinite else { return }
        animation.progress = min(1, max(0, value))
    }

    /// Called by the animation completion, not a wall-clock delay. Returns true
    /// when a queued destination starts another animation with a new generation.
    @discardableResult
    mutating func finish(generation expectedGeneration: Int) -> Bool {
        guard generation == expectedGeneration, isTransitioning else { return false }
        let nextID = pendingID
        let nextDirection = pendingDirection
        outgoingID = nil
        pendingID = nil
        preparingArrival = true
        animation = .init(progress: 1)
        guard let nextID, nextID != currentID else { return false }
        begin(id: nextID, direction: nextDirection)
        return true
    }

    mutating func prepareArrival(generation expected: Int) {
        guard generation == expected, isTransitioning, !preparingArrival else { return }
        preparingArrival = true
    }

    /// Neighbors remain mounted to prepare their images. At most five unique
    /// works are retained: the visible pair, two neighbors and the latest intent.
    func renderedIDs(in ids: [String]) -> [String] {
        var candidates = [currentID, outgoingID]
        // A first step can reuse both already mounted neighbours. Keep them
        // until the input has been presented. An explicit jump always wins,
        // including a new request received during that short interval.
        let center = preparingArrival ? currentID : (outgoingID ?? currentID)
        if let center, let index = ids.firstIndex(of: center) {
            candidates.append(ids[(index + ids.count - 1) % ids.count])
            candidates.append(ids[(index + 1) % ids.count])
        }
        candidates.append(pendingID)
        // Paint order is defined by zIndex. Preserve the ForEach order when
        // the exact same mounted slides change roles on an input frame.
        var wanted = Set(candidates.compactMap { $0 })
        return ids.filter { wanted.remove($0) != nil }
    }

    /// Offsets are measured in viewport widths. The outgoing slide and arriving
    /// slide always move together, including first/last-item wraparound.
    func offset(for id: String) -> Double {
        guard isTransitioning else { return 0 }
        let fraction = returning ? 1 - progress : progress
        if id == currentID { return Double(direction) * (1 - fraction) }
        if id == outgoingID { return -Double(direction) * fraction }
        return 0
    }

    func isVisible(_ id: String) -> Bool { id == currentID || id == outgoingID }
    func isInteractive(_ id: String) -> Bool { id == currentID }

    private mutating func display(_ id: String?) {
        if currentID != nil, id != currentID { selectionID = UUID() }
        currentID = id
    }

    private mutating func begin(id: String, direction requestedDirection: Int, travel: SeatMotion.Travel = .manual) {
        generation &+= 1
        outgoingID = currentID
        display(id)
        direction = normalized(requestedDirection)
        preparingArrival = false
        animation = .init(travel)
    }

    private func normalized(_ value: Int) -> Int { value < 0 ? -1 : 1 }
}
