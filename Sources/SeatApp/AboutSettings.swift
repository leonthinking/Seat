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
            HStack(spacing: 10) {
                SeatMark().frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Seat").font(.title.bold())
                    HStack(spacing: 6) {
                        Text("版本 \(SeatVersion.current)")
                            .textSelection(.enabled)
                            .accessibilityIdentifier("about-version")
                        Text("·").accessibilityHidden(true)
                        Text(Self.buildType).accessibilityIdentifier("about-build")
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 6)
            SettingsRow("软件更新") {
                updateControls
            }
            SettingsDivider()
            SettingsRow("开源协议") {
                projectLink("GPL-3.0-or-later", url: SeatProject.license, id: "about-license")
                    .accessibilityLabel("开源协议，GPL-3.0-or-later")
            }
            SettingsRow("源代码") {
                projectLink("github.com/leonthinking/Seat", url: SeatProject.repository, id: "about-source")
                    .accessibilityLabel("源代码，github.com/leonthinking/Seat")
            }
            SettingsRow("支持项目") {
                projectLink("给 Seat 点个 Star", url: SeatProject.repository, id: "about-star")
            }
            SettingsDivider()
            SettingsRow("错误日志") {
                HStack(spacing: 10) {
                    Button("查看日志…") {
                        log.message = nil
                        showingLog = true
                    }
                    .accessibilityLabel("查看错误日志")
                    .accessibilityIdentifier("about-error-log")
                    .sheet(isPresented: $showingLog) { ErrorLogView(viewer: log) }
                    if case .loaded(let rows) = log.state {
                        Text(rows.isEmpty ? "暂无错误日志" : "\(rows.count) 条")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("about-error-count")
                    }
                }
                .task { await log.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: .seatErrorLogDidChange)) { _ in
                    if !showingLog { Task { await log.refresh() } }
                }
            }
            SettingsRow("反馈") {
                HStack(spacing: 18) {
                    projectLink("提需求", url: SeatProject.featureRequest, id: "about-feature")
                    projectLink("提 Bug", url: SeatProject.bugReport, id: "about-bug")
                }
                SettingsNote("在 GitHub 上提交反馈。日志只保存在此 Mac，不会自动附加。")
            }
        }
    }

    private var updateControls: some View {
        HStack(spacing: 10) {
            Button("检查更新") { Task { await update.check() } }
                .fixedSize()
                .disabled(!SeatProject.allowsOnlineActions || update.status == .checking)
                .accessibilityLabel("检查更新")
                .accessibilityIdentifier("about-check-update")
                .help("从 Seat 的 GitHub 发行页检查最新版本，不会自动下载或安装")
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
                    .foregroundStyle(SettingsAppearance.accent)
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(!SeatProject.allowsOnlineActions)
                    .accessibilityIdentifier("about-release")
            case .failed:
                Label("检查失败，请稍后重试", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(SettingsAppearance.error)
                    .accessibilityIdentifier("about-update-failed")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func projectLink(_ title: String, url: URL, id: String) -> some View {
        Link(destination: url) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
            }
            .foregroundStyle(SettingsAppearance.accent)
        }
        .disabled(!SeatProject.allowsOnlineActions)
        .accessibilityIdentifier(id)
        .help(url.path.hasSuffix("issues/new") ? "在 GitHub 上填写反馈" : url.absoluteString)
    }
}
