import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ErrorLogViewer: ObservableObject {
    enum State: Equatable {
        case loading, loaded([SeatErrorLog.Row]), unreadable
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var isClearing = false
    @Published var message: String?
    private var revision = 0
    private let read: () async throws -> [SeatErrorLog.Row]
    private let remove: () async throws -> Void

    convenience init(diagnostics: SeatErrorRecorder) {
        self.init(read: { try await diagnostics.log.rows() },
                  remove: { try await diagnostics.clear() })
    }

    init(read: @escaping () async throws -> [SeatErrorLog.Row], remove: @escaping () async throws -> Void) {
        self.read = read
        self.remove = remove
    }

    private var entries: [SeatErrorLog.Row]? {
        guard !isClearing, case .loaded(let lines) = state, !lines.isEmpty else { return nil }
        return lines
    }

    var hasRows: Bool { entries != nil }
    var report: String? { entries?.map(\.line).joined(separator: "\n") }

    func refresh() async {
        guard !isClearing else { return }
        // A late read must never restore rows removed by a clear or replace
        // a newer snapshot delivered after a change notification.
        revision &+= 1
        let requested = revision
        let result: State
        do { result = .loaded(try await read()) }
        catch { result = .unreadable }
        guard revision == requested else { return }
        if state != result { message = nil }
        state = result
    }

    func clear() async {
        guard hasRows else { return }
        revision &+= 1
        isClearing = true
        message = nil
        let failed: Bool
        do {
            try await remove()
            failed = false
        } catch {
            failed = true
        }
        state = .loading
        isClearing = false
        // Read concurrent writes before publishing a failure. A new snapshot
        // invalidates older copy/export messages, not this clear's result.
        await refresh()
        if failed { message = "未能清空日志，请重试" }
    }

    func copy(using write: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }) {
        guard let report else { return }
        message = write(report) ? "已复制日志" : "复制失败，请重试"
    }
}

struct ErrorLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewer: ErrorLogViewer
    @State private var confirmingClear = false
    @State private var exporting = false
    @State private var exportText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("错误日志").font(.title2.bold())
                Spacer()
                if case .loaded(let lines) = viewer.state, !lines.isEmpty {
                    Text("\(lines.count) 条 · 最新在前").foregroundStyle(.secondary)
                }
                Button {
                    Task { await viewer.refresh() }
                } label: {
                    Label("刷新日志", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .disabled(viewer.isClearing)
                .help("刷新日志")
                .accessibilityIdentifier("error-log-refresh")
            }
            Text("仅在此 Mac 保留近 7 天的最多 100 条脱敏记录。分享前请检查内容。")
                .foregroundStyle(.secondary)
            logContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button("清空…", role: .destructive) { confirmingClear = true }
                    .disabled(!viewer.hasRows)
                    .accessibilityIdentifier("error-log-clear")
                    .confirmationDialog("清空所有错误日志？", isPresented: $confirmingClear, titleVisibility: .visible) {
                        Button("清空日志", role: .destructive) { Task { await viewer.clear() } }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("清空后无法恢复。已导出的文件会保留。")
                    }
                if let message = viewer.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("error-log-message")
                }
                Spacer()
                Button("复制全部") { viewer.copy() }
                    .disabled(!viewer.hasRows)
                    .accessibilityIdentifier("error-log-copy")
                Button("导出…") {
                    exportText = viewer.report
                    exporting = exportText != nil
                }
                .disabled(!viewer.hasRows)
                .accessibilityIdentifier("error-log-export")
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("error-log-close")
            }
        }
        .padding(20)
        .frame(width: 550, height: 385)
        .task { await viewer.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .seatErrorLogDidChange)) { _ in
            Task { await viewer.refresh() }
        }
        .fileExporter(isPresented: $exporting, item: exportText, contentTypes: [.plainText],
                      defaultFilename: "Seat-错误日志.txt") { result in
            exportText = nil
            switch result {
            case .success: viewer.message = "已导出日志"
            case .failure: viewer.message = "导出失败，请重试"
            }
        } onCancellation: {
            exportText = nil
        }
    }

    @ViewBuilder
    private var logContent: some View {
        switch viewer.state {
        case .loading:
            ProgressView("正在读取日志…")
        case .unreadable:
            ContentUnavailableView("未能读取错误日志", systemImage: "exclamationmark.triangle",
                                   description: Text("请点击右上角的刷新按钮重试。"))
                .accessibilityIdentifier("error-log-unreadable")
        case .loaded(let lines) where lines.isEmpty:
            ContentUnavailableView("暂无错误日志", systemImage: "doc.text",
                                   description: Text("出现错误时，相关记录会显示在这里。"))
                .accessibilityIdentifier("error-log-empty")
        case .loaded(let lines):
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lines.indices, id: \.self) { index in
                        if index != 0 { Divider() }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: lines[index].context)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(verbatim: lines[index].issue)
                                .font(.system(.callout, design: .monospaced))
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("error-log-row-\(index)")
                    }
                }
                .multilineTextAlignment(.leading)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("error-log-content")
            }
        }
    }
}
