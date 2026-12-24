import AppKit
import SeatCore
import SwiftUI

/// Process-local browsing positions. No media or account data is written to disk.
@MainActor
final class BrowseScrollMemory: ObservableObject {
    private var positions: [String: CGFloat] = [:]
    private var searchScopes: [String] = []
    // Disclosure geometry is part of a detail's return position. Restoring an
    // offset against a newly collapsed synopsis would land on a different episode.
    @Published private var overviewScopes: Set<String> = []
    @Published private var resourceScopes: Set<String> = []
    func overviewExpanded(for scope: String) -> Bool { overviewScopes.contains(scope) }
    func setOverviewExpanded(_ expanded: Bool, for scope: String) {
        if expanded { overviewScopes.insert(scope) } else { overviewScopes.remove(scope) }
    }
    func resourcesExpanded(for scope: String) -> Bool { resourceScopes.contains(scope) }
    func setResourcesExpanded(_ expanded: Bool, for scope: String) {
        if expanded { resourceScopes.insert(scope) } else { resourceScopes.remove(scope) }
    }
    func position(for scope: String) -> CGFloat? { positions[scope] }
    func record(_ position: CGFloat, for scope: String) {
        guard position.isFinite else { return }
        // Batches get fresh IDs even when no history entry is pushed.
        // Keep a bounded window of recent searches in both display modes.
        if scope.hasPrefix("search|"), searchScopes.last != scope {
            searchScopes.removeAll { $0 == scope }
            searchScopes.append(scope)
            if searchScopes.count > (BrowseHistory.capacity + 1) * 2 {
                positions.removeValue(forKey: searchScopes.removeFirst())
            }
        }
        positions[scope] = max(0, position)
    }

    static func recommendationScope(_ connection: ServerConnection, itemID: String, seasonID: String) -> String {
        // Delimit the complete identity before the season, including opaque
        // server IDs containing separators or sharing the same prefix.
        let key = [connection.id.uuidString, connection.serverID, connection.userID, itemID]
        return "recommendation|" + String(reflecting: key) + "|" + seasonID
    }

    func beginRecommendation(_ connection: ServerConnection, itemID: String) {
        // The first season is not known until the catalog replies. Clear
        // only this banner's detail positions, never its episode grid,
        // an ordinary library visit, or a different account's history.
        let prefix = Self.recommendationScope(connection, itemID: itemID, seasonID: "")
        positions = positions.filter { !$0.key.hasPrefix(prefix) }
    }
}

// In a flipped SwiftUI scroll view, the top of a page can be a negative
// clip origin. Persist the distance from that top, never the raw origin.
private extension NSClipView {
    var browseTop: CGFloat { documentRect.minY - contentInsets.top }
    var browseOffset: CGFloat { bounds.minY - browseTop }
}

/// Observe the real clip view so programmatic catalog replacement and nested
/// detail navigation obey the same rules as mouse/trackpad scrolling on macOS 14+.
struct BrowseScrollRestoration: NSViewRepresentable {
    let memory: BrowseScrollMemory
    let scope: String
    var provisionalScope: String? = nil
    let isReady: () -> Bool
    let isVisible: () -> Bool
    // A user-initiated jump takes priority over the target season's saved
    // position. Use the same clip view for both operations to avoid a race.
    var revealTopRequest = 0
    var revealTopInset: CGFloat = 0

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.changed = { [weak coordinator = context.coordinator, weak probe] in
            guard let probe else { return }
            coordinator?.attach(probe)
        }
        return probe
    }
    func updateNSView(_ view: Probe, context: Context) {
        context.coordinator.configure(memory: memory, scope: scope, provisionalScope: provisionalScope, ready: isReady, visible: isVisible)
        context.coordinator.attach(view)
        context.coordinator.revealTop(of: view, request: revealTopRequest, inset: revealTopInset)
        DispatchQueue.main.async { [weak view, weak coordinator = context.coordinator] in
            if let view { coordinator?.attach(view) }
        }
    }
    static func dismantleNSView(_ view: Probe, coordinator: Coordinator) {
        view.changed = nil
        coordinator.detach()
    }

    final class Probe: NSView {
        var changed: (() -> Void)?
        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); changed?() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); changed?() }
        override func layout() { super.layout(); changed?() }
    }

    @MainActor
    final class Coordinator {
        private weak var scroll: NSScrollView?
        private var memory: BrowseScrollMemory?
        private var scope = ""
        private var ready: () -> Bool = { false }
        private var visible: () -> Bool = { false }
        private var wasReady = false
        private var wasVisible = false
        private var needsRestore = true
        private var scheduled = false
        private var attempts = 0
        private var boundsObserver: NSObjectProtocol?
        private var liveScrollObserver: NSObjectProtocol?
        private var userScrollDuringLoad: CGFloat?
        private var lastRequest = 0
        private weak var revealProbe: Probe?
        private var revealInset: CGFloat = 0

        func revealTop(of probe: Probe, request: Int, inset: CGFloat) {
            guard lastRequest != request else { return }
            lastRequest = request
            guard request != 0, visible() else { return }
            revealProbe = probe
            revealInset = inset
            needsRestore = true
            scheduleRestoration()
        }

        func configure(memory: BrowseScrollMemory, scope: String, provisionalScope: String?, ready: @escaping () -> Bool, visible: @escaping () -> Bool) {
            let nowReady = ready(), nowVisible = visible()
            if self.scope != scope {
                revealProbe = nil
                // Startup may discover this page's first library after the user
                // has scrolled. Only that unassigned scope can transfer a gesture.
                if self.scope == provisionalScope, wasVisible, nowVisible, let y = userScrollDuringLoad {
                    memory.record(y, for: scope)
                }
                userScrollDuringLoad = nil
            }
            if nowReady || !nowVisible { userScrollDuringLoad = nil }
            if self.scope != scope || (!wasReady && nowReady) || (!wasVisible && nowVisible) {
                needsRestore = true; attempts = 0
            }
            self.memory = memory; self.scope = scope; self.ready = ready; self.visible = visible
            wasReady = nowReady; wasVisible = nowVisible
            scheduleRestoration()
        }

        func attach(_ probe: Probe) {
            guard let enclosing = probe.enclosingScrollView else { return }
            if scroll !== enclosing {
                detach()
                scroll = enclosing; needsRestore = true; attempts = 0
                enclosing.contentView.postsBoundsChangedNotifications = true
                boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                    object: enclosing.contentView, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.recordPosition() }
                    }
                liveScrollObserver = NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
                    object: enclosing, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.recordLiveScroll() }
                    }
            }
            scheduleRestoration()
        }

        private func recordPosition() {
            guard !needsRestore, ready(), visible(), let scroll else { return }
            memory?.record(scroll.contentView.browseOffset, for: scope)
        }

        private func recordLiveScroll() {
            guard visible(), let scroll else { return }
            revealProbe = nil
            let offset = scroll.contentView.browseOffset
            if !ready() { userScrollDuringLoad = offset }
            needsRestore = false
            memory?.record(offset, for: scope)
        }

        private func scheduleRestoration() {
            guard needsRestore, !scheduled, scroll != nil, ready(), visible() else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.restore()
            }
        }

        private func restore() {
            guard needsRestore, ready(), visible(), let scroll, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            // Layout can synchronously attach another document, deliver a
            // reveal request, change scopes, or finish a live scroll.
            func stillAttached() -> Bool {
                needsRestore && ready() && visible() && self.scroll === scroll
                    && scroll.contentView === clip && scroll.documentView === document
            }
            var targetsTop: Bool { revealProbe == nil && (memory?.position(for: scope) ?? 0) == 0 }
            // A page that opens at its top needs the clip's insets, not
            // the final height of every other page in the window. Allow
            // pending layout within this scroll view to settle first.
            if targetsTop {
                scroll.layoutSubtreeIfNeeded()
                guard stillAttached() else { scheduleRestoration(); return }
                if targetsTop, clip.bounds.height > 0, clip.browseOffset == 0 {
                    needsRestore = false
                    return
                }
            }
            // The catalog's completion notification can precede the new SwiftUI
            // document layout. Do not consume its saved position against a placeholder.
            scroll.window?.contentView?.layoutSubtreeIfNeeded()
            document.layoutSubtreeIfNeeded()
            guard stillAttached() else { scheduleRestoration(); return }
            let start = clip.browseTop
            let maximum = max(0, clip.documentRect.maxY + clip.contentInsets.bottom - clip.bounds.height - start)
            if let probe = revealProbe, probe.enclosingScrollView === scroll {
                revealProbe = nil
                // The episode request and the clip can reserve the same toolbar.
                let clearance = max(revealInset, clip.contentInsets.top)
                let origin = probe.convert(probe.bounds, to: clip).minY - clearance
                memory?.record(min(maximum, origin - start), for: scope)
            }
            let desired = memory?.position(for: scope) ?? 0
            if maximum + 1 < desired && attempts < 5 {
                attempts += 1; scheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    self?.scheduled = false; self?.restore()
                }
                return
            }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: start + min(desired, maximum)))
            scroll.reflectScrolledClipView(clip)
            needsRestore = false
        }

        func detach() {
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let liveScrollObserver { NotificationCenter.default.removeObserver(liveScrollObserver) }
            boundsObserver = nil; liveScrollObserver = nil; scroll = nil
        }
        deinit {
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let liveScrollObserver { NotificationCenter.default.removeObserver(liveScrollObserver) }
        }
    }
}
