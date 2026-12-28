import SwiftUI

/// A draft belongs to the field until Return. In particular, the input method
/// can update its marked range without triggering a lookup or saving a term.
struct BrowseSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: UUID?
    let consumeRequest: (UUID) -> Bool
    let submit: () -> Void
    let cancel: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    final class Field: NSSearchField, NSSearchFieldDelegate {
        var configuration: BrowseSearchField?
        private var pendingFocus: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            requestFocus()
        }

        func requestFocus() {
            pendingFocus?.cancel()
            guard let id = configuration?.focusRequest, window != nil else { return }
            // Don't publish focus state during updateNSView. Recheck the
            // destination in case the user already left or changed servers.
            pendingFocus = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, let window, isEnabled,
                      let configuration, configuration.focusRequest == id,
                      configuration.consumeRequest(id) else { return }
                if let editor = currentEditor() {
                    if !composing { editor.selectAll(nil) }
                } else {
                    window.makeFirstResponder(self)
                }
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard !composing else { return }
            synchronizeDraft()
        }

        private var composing: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }

        private func synchronizeDraft() {
            if configuration?.text != stringValue { configuration?.text = stringValue }
        }

        @objc func search() {
            guard !composing, isEnabled else { return }
            // The system clear button can send its action without a preceding
            // textDidChange. It must restore suggestions without submitting.
            synchronizeDraft()
            if !stringValue.isEmpty { configuration?.submit() }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard isEnabled, !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                search()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if stringValue.isEmpty {
                    configuration?.cancel()
                } else {
                    stringValue = ""
                    synchronizeDraft()
                }
                return true
            default: return false
            }
        }

        func update(_ value: BrowseSearchField) {
            let newRequest = value.focusRequest != configuration?.focusRequest || isEnabled != value.isEnabled
            configuration = value
            if isEnabled != value.isEnabled { isEnabled = value.isEnabled }
            if !composing, stringValue != value.text { stringValue = value.text }
            if newRequest { requestFocus() }
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.placeholderString = "搜索"
        field.setAccessibilityLabel("搜索")
        field.setAccessibilityIdentifier("search-query")
        field.controlSize = if #available(macOS 26, *) { .extraLarge } else { .large }
        field.sendsWholeSearchString = true
        // The model owns history for the active account.
        field.searchMenuTemplate = nil
        field.recentsAutosaveName = nil
        field.delegate = field
        field.target = field
        field.action = #selector(Field.search)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.update(self)
    }

    static func dismantleNSView(_ field: Field, coordinator: ()) {
        field.configuration = nil
        field.delegate = nil
        field.target = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        let width = proposal.width ?? 240
        // The toolbar already reserves the large search field's exact height.
        // Asking AppKit to size its text cell also lays out the field editor.
        if #available(macOS 26, *), proposal.height == 36, nsView.controlSize == .extraLarge {
            return CGSize(width: width, height: 36)
        }
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }
}

/// Keep the scope selector centered over the content until it would
/// crowd the search field or overlap the collapsed sidebar menus.
struct SearchToolbarLayout {
    let scopeStart: CGFloat
    let scopeWidth: CGFloat
    let fieldWidth: CGFloat
    let showsDisplayMode: Bool

    init(window: CGFloat, pane: CGFloat, foldedLeading: CGFloat, reveal: CGFloat, scopes: Int) {
        let leading = pane * (1 - reveal) + foldedLeading * reveal
        let gap: CGFloat = 12
        let cancel: CGFloat = 76
        let minimumField: CGFloat = 132
        scopeWidth = CGFloat(scopes) * 72
        let centered = (window + pane - scopeWidth) / 2
        let latest = window - scopeWidth - 3 * gap - cancel - minimumField
        scopeStart = max(leading + gap, min(centered, latest))
        let available = window - scopeStart - scopeWidth - 3 * gap - cancel
        showsDisplayMode = available >= 238
        fieldWidth = max(92, min(326, available - (showsDisplayMode ? 44 : 0)))
    }
}
