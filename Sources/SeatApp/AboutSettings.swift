import SwiftUI
import SeatCore

struct AboutSettings: View {
    @StateObject private var update: SeatSoftwareUpdate
    @State private var showingLog = false

    @StateObject private var log: ErrorLogViewer

    init(update: SeatSoftwareUpdate? = nil, diagnostics: SeatErrorRecorder? = nil) {
        _log = StateObject(wrappedValue: ErrorLogViewer(diagnostics: diagnostics ?? SeatErrorRecorder()))
        _update = StateObject(wrappedValue: update ?? SeatSoftwareUpdate())
    }

    static var buildType: String {
        #if DEBUG
        "Debug"
        #else
        "Release"
        #endif
    }

    var body: some View {
        Group {
            Section {
                HStack(spacing: 12) {
                    SeatMark().frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Seat").font(.title.bold())
                        Text("版本 \(SeatVersion.current)").foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("about-version")
                    }
                    Spacer()
                    Text(Self.buildType)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                        .accessibilityIdentifier("about-build")
                }
                .padding(.vertical, 4)
                HStack {
                    Label("软件更新", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    updateControls
                }
                .accessibilityElement(children: .contain)
            }
            Section {
                projectLink("开源协议", symbol: "doc.text", detail: "GPL-3.0-or-later",
                            url: SeatProject.license, id: "about-license")
                projectLink("源代码地址", symbol: "chevron.left.forwardslash.chevron.right",
                            detail: "github.com/leonthinking/Seat", url: SeatProject.repository, id: "about-source")
                projectLink("给 Seat 点个 Star", symbol: "star", detail: "前往 GitHub",
                            url: SeatProject.repository, id: "about-star")
            }
            Section {
                LabeledContent {
                    HStack(spacing: 10) {
                        if case .loaded(let rows) = log.state {
                            Text(rows.isEmpty ? "暂无错误日志" : "\(rows.count) 条")
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("about-error-count")
                        }
                        Button("查看日志…") {
                            log.message = nil
                            showingLog = true
                        }
                        .accessibilityLabel("查看错误日志")
                        .accessibilityIdentifier("about-error-log")
                        .sheet(isPresented: $showingLog) { ErrorLogView(viewer: log) }
                    }
                    .task { await log.refresh() }
                    .onReceive(NotificationCenter.default.publisher(for: .seatErrorLogDidChange)) { _ in
                        if !showingLog { Task { await log.refresh() } }
                    }
                } label: {
                    Label("错误日志", systemImage: "doc.text.magnifyingglass")
                }
                projectLink("提需求", symbol: "lightbulb", detail: "提交功能建议",
                            url: SeatProject.featureRequest, id: "about-feature")
                projectLink("提 Bug", symbol: "ladybug", detail: "报告问题",
                            url: SeatProject.bugReport, id: "about-bug")
            } footer: {
                Text("错误日志仅保存在此 Mac。反馈将打开 GitHub，日志不会自动附加。")
            }
        }
    }

    private var updateControls: some View {
        HStack(spacing: 10) {
            switch update.status {
            case .idle:
                if !SeatProject.allowsOnlineActions { Text("离线演示").foregroundStyle(.secondary) }
            case .checking:
                ProgressView().controlSize(.small).accessibilityLabel("正在检查更新")
            case .current:
                Text("已是最新版本").foregroundStyle(.secondary)
                    .accessibilityIdentifier("about-update-current")
            case .available(let tag):
                Link("查看新版本 \(tag) ↗", destination: SeatProject.release(tag: tag))
                    .disabled(!SeatProject.allowsOnlineActions)
                    .accessibilityIdentifier("about-release")
            case .failed:
                Text("检查失败，请稍后重试").foregroundStyle(.secondary)
                    .accessibilityIdentifier("about-update-failed")
            }
            Button("检查更新") { Task { await update.check() } }
                .disabled(!SeatProject.allowsOnlineActions || update.status == .checking)
                .accessibilityLabel("检查更新")
                .accessibilityIdentifier("about-check-update")
                .help("从 Seat 的 GitHub 发行页检查最新版本，不会自动下载或安装")
        }
        .accessibilityElement(children: .contain)
    }

    private func projectLink(_ title: String, symbol: String, detail: String, url: URL, id: String) -> some View {
        LabeledContent {
            Link(destination: url) {
                HStack(spacing: 5) {
                    Text(detail)
                    Image(systemName: "arrow.up.right").font(.caption)
                }
            }
            .accessibilityLabel("\(title)，\(detail)")
            .disabled(!SeatProject.allowsOnlineActions)
            .accessibilityIdentifier(id)
            .help(url.path.hasSuffix("issues/new") ? "在 GitHub 上填写反馈" : url.absoluteString)
        } label: {
            Label(title, systemImage: symbol)
        }
    }
}
