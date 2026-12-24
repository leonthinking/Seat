import SwiftUI
import SeatCore

struct ServerLoginView: View {
    @ObservedObject var model: ApplicationModel
    let existing: ServerConnection?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var loginState: ServerLoginState
    @State private var name: String
    @State private var selectedLibraries: Set<String> = []
    @State private var showPassword = false
    @FocusState private var focusedField: Field?
    private enum Field: Hashable { case name, host, port, path, username, password }

    init(model: ApplicationModel, existing: ServerConnection?, initialSource: ServerLoginSource = .emby, state: ServerLoginState? = nil) {
        self.model = model; self.existing = existing
        _loginState = StateObject(wrappedValue: state ?? ServerLoginState(deviceID: model.deviceID,
            existing: existing, initialSource: initialSource, diagnostics: model.diagnostics))
        _name = State(initialValue: existing?.name ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loginState.authenticated != nil { librarySummary }
            ScrollView {
                if loginState.authenticated == nil {
                    loginForm.padding(.horizontal, 24).padding(.vertical, 18)
                } else {
                    libraryForm.padding(.horizontal, 24).padding(.bottom, 16)
                }
            }
            .id(loginState.authenticated != nil)
            .scrollBounceBehavior(.basedOnSize)
            if let error = loginState.error {
                ScrollView {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 12)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .frame(height: 64)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 24).padding(.bottom, 12)
                .accessibilityIdentifier("server-login-error")
            }
            Divider()
            footer
        }
        .frame(minWidth: 460, idealWidth: 560, maxWidth: 560,
               minHeight: 480, idealHeight: 630, maxHeight: 630)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark).tint(SeatStyle.accent)
        .onAppear { focusedField = loginState.usesPlexAccount ? nil : (existing == nil ? .host : .password) }
        .onChange(of: loginState.source) { _, _ in focusConnectionForm() }
        .onChange(of: loginState.plexManual) { _, _ in focusConnectionForm() }
        .onChange(of: focusedField) { previous, current in
            if previous == .host, current != .host { loginState.addressForm.updateHost(loginState.addressForm.host, defaultPath: loginState.source.defaultPath) }
        }
        .onChange(of: loginState.working) { _, working in if working { showPassword = false } }
        .onChange(of: loginState.authenticated != nil) { _, authenticated in
            guard authenticated else { return }
            showPassword = false
            let available = Set(loginState.libraries.map(\.id))
            if let existing, let connected = loginState.authenticated?.connection,
               connected.serverID == existing.serverID, connected.userID == existing.userID {
                selectedLibraries = available.intersection(existing.libraryIDs)
            } else { selectedLibraries = available }
        }
        .sheet(item: Binding(get: { loginState.challenge }, set: { if $0 == nil, loginState.challenge != nil { loginState.cancelTrust() } })) { challenge in
            CertificateConfirmationView(challenge: challenge,
                approve: { loginState.approve(challenge.id) }, cancel: { loginState.cancelTrust() })
        }
        .interactiveDismissDisabled(loginState.working || loginState.challenge != nil)
        .onDisappear { showPassword = false; loginState.cancel() }
    }

    private func focusConnectionForm() {
        showPassword = false
        focusedField = nil
        // The address control is inserted when leaving browser authorization.
        // Wait for AppKit to mount it before asking for keyboard focus.
        DispatchQueue.main.async {
            if !loginState.usesPlexAccount && loginState.authenticated == nil { focusedField = .host }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: loginState.authenticated == nil ? "externaldrive.connected.to.line.below" : "rectangle.stack")
                .font(.system(size: 22, weight: .medium)).foregroundStyle(SeatStyle.accent)
                .frame(width: 42, height: 42)
                .background(SeatStyle.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(loginState.authenticated == nil ? (existing == nil ? "添加服务器" : "重新连接服务器") : "选择媒体库")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(loginState.authenticated == nil ? "连接你的电影与剧集" : "选择要在 Seat 中浏览的内容")
                    .font(.system(size: 11)).foregroundStyle(SeatStyle.secondary)
            }
            Spacer()
            Text(loginState.authenticated == nil ? "1 / 2" : "2 / 2")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel(loginState.authenticated == nil ? "第 1 步，共 2 步" : "第 2 步，共 2 步")
            Button(action: cancel) { Image(systemName: "xmark").frame(width: 24, height: 24) }
                .buttonStyle(.borderless).accessibilityLabel("取消并关闭").help("取消并关闭")
        }.padding(.horizontal, 24).padding(.vertical, 14)
    }

    private var loginForm: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    sectionTitle("服务器类型", symbol: "server.rack")
                    Spacer()
                    ServerSourcePicker(selection: $loginState.source).frame(width: 190)
                }
                Text(loginState.source.hint).font(.system(size: 11)).foregroundStyle(SeatStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if loginState.kind == .plex {
                Picker("Plex 登录方式", selection: $loginState.plexManual) {
                    Text("Plex 账号").tag(false)
                    Text("手动输入令牌").tag(true)
                }.pickerStyle(.segmented).accessibilityIdentifier("server-plex-method")
            }
            field("名称", hint: "可选") {
                TextField(loginState.source.usesHostName ? "留空使用服务器地址" : "留空自动获取服务器名称", text: $name)
                    .focused($focusedField, equals: .name).accessibilityLabel("连接名称")
                    .accessibilityIdentifier("server-name")
                    .onSubmit { focusedField = loginState.usesPlexAccount ? nil : .host }
            }
            if loginState.usesPlexAccount {
                plexAccount
            } else {
                connectionFields
                accountFields
            }
        }.disabled(loginState.working)
    }

    private var plexAccount: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let resource = loginState.plexResource {
                HStack {
                    Label(resource.accountName ?? "已登录 Plex", systemImage: "checkmark.circle.fill")
                        .lineLimit(1).foregroundStyle(SeatStyle.accent)
                    Spacer()
                    Button("更换账号") { loginState.resetPlex() }.buttonStyle(.link)
                }
                Picker("Plex 服务器", selection: Binding(get: { resource.identifier }, set: loginState.selectPlexServer)) {
                    ForEach(loginState.plexResources) { server in Text(server.name).tag(server.identifier) }
                }.accessibilityIdentifier("server-plex-resource")
                Picker("连接地址", selection: Binding(get: { loginState.plexURL }, set: { if let url = $0 { loginState.selectPlexURL(url) } })) {
                    ForEach(resource.connections, id: \.self) { address in
                        Text(address.absoluteString).tag(Optional(address))
                    }
                }.accessibilityIdentifier("server-plex-address")
                if let url = loginState.plexURL {
                    Text(url.absoluteString).font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SeatStyle.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if url.scheme == "http" { httpWarning }
                }
            } else {
                Label(loginState.awaitingPlex ? "请在浏览器中完成 Plex 授权" : "使用 Plex 账号连接",
                      systemImage: "safari").font(.system(size: 15, weight: .medium))
                Text(loginState.awaitingPlex ? "授权后回到这里，选择要连接的服务器和地址。" :
                    "登录会打开 Plex 官方网页。Seat 会列出该账号可直连的服务器，只在这台 Mac 上保存所选服务器的访问令牌。")
                    .font(.system(size: 12)).foregroundStyle(SeatStyle.secondary).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18).background(SeatStyle.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var httpWarning: some View {
        Label("HTTP 仅限可信局域网，账号凭证和媒体将以明文传输。", systemImage: "lock.open")
            .accessibilityIdentifier("server-http-warning")
            .font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private var connectionFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("连接信息", symbol: "network")
                Spacer()
                Toggle("HTTPS", isOn: $loginState.addressForm.useHTTPS)
                    .disabled(loginState.kind == .kinoflow && loginState.addressForm.useHTTPS)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12))
                    .accessibilityIdentifier("server-https")
            }
            field("服务器地址") {
                TextField("IP、域名或完整服务器地址", text: Binding(
                    get: { loginState.addressForm.host },
                    set: { loginState.addressForm.editHost($0, defaultPath: loginState.source.defaultPath) }))
                    .focused($focusedField, equals: .host).textContentType(.URL)
                    .accessibilityLabel("服务器地址").accessibilityIdentifier("server-host")
                    .onSubmit {
                        loginState.addressForm.updateHost(loginState.addressForm.host, defaultPath: loginState.source.defaultPath)
                        focusedField = loginState.kind == .plex ? .password : .username
                    }
            }
            HStack(alignment: .top, spacing: 14) {
                field("路径", hint: "可选") {
                    TextField(loginState.kind == .plex ? "反向代理路径，通常留空" : "例如 /emby 或 /jellyfin", text: $loginState.addressForm.path)
                        .focused($focusedField, equals: .path).accessibilityLabel("服务器路径")
                        .accessibilityIdentifier("server-path")
                        .onSubmit { focusedField = .port }
                }
                field("端口", hint: "可选") {
                    TextField(loginState.addressForm.useHTTPS ? "443" : "80", text: $loginState.addressForm.port)
                        .focused($focusedField, equals: .port).accessibilityLabel("端口号")
                        .accessibilityIdentifier("server-port")
                        .onSubmit { focusedField = loginState.kind == .plex ? .password : .username }
                }.frame(width: 126)
            }
            if let message = loginState.validationMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("server-address-validation")
            } else if let preview = loginState.addressForm.preview {
                Text(preview).font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SeatStyle.secondary).textSelection(.enabled)
                    .lineLimit(2).truncationMode(.middle).accessibilityIdentifier("server-address-preview")
            }
            if !loginState.addressForm.useHTTPS { httpWarning }
        }
    }

    private var accountFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("服务器账户", symbol: "person.crop.circle")
            HStack(alignment: .top, spacing: 14) {
                if loginState.kind != .plex {
                    field("用户名", hint: "必填") {
                        TextField("服务器账户", text: $loginState.username).textContentType(.username)
                            .focused($focusedField, equals: .username).accessibilityLabel("用户名")
                            .accessibilityIdentifier("server-username")
                            .onSubmit { focusedField = .password }
                    }
                }
                field(loginState.source.passwordLabel, hint: loginState.source.usesToken ? "必填" : "可留空") {
                    HStack(spacing: 8) {
                        Group {
                            if showPassword { TextField(loginState.source.passwordLabel, text: $loginState.password) }
                            else { SecureField(loginState.source.passwordLabel, text: $loginState.password) }
                        }.textContentType(.password).focused($focusedField, equals: .password)
                            .accessibilityLabel(loginState.source.passwordLabel).accessibilityIdentifier("server-password")
                        Button {
                            focusedField = nil
                            showPassword.toggle()
                            // The secure and plain controls are different native fields.
                            // Restore focus after SwiftUI has replaced the old control.
                            DispatchQueue.main.async { focusedField = .password }
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .frame(width: 26, height: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(SeatStyle.secondary)
                        .help((showPassword ? "隐藏" : "显示") + loginState.source.passwordLabel)
                        .accessibilityLabel((showPassword ? "隐藏" : "显示") + loginState.source.passwordLabel)
                        .accessibilityIdentifier("server-password-visibility")
                    }
                }
            }
        }
    }

    // Keep selection feedback and bulk actions available even at the end of a long list.
    private var librarySummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(loginState.authenticated?.connection.name ?? "", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(SeatStyle.accent)
                    .lineLimit(1).truncationMode(.middle)
                Text(loginState.authenticated?.connection.username ?? "")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("账户，\(loginState.authenticated?.connection.username ?? "")")
            }
            if !loginState.libraries.isEmpty {
                HStack {
                    Text("已选择 \(selectedLibraries.count) / \(loginState.libraries.count) 个媒体库")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityIdentifier("server-library-count")
                    Spacer()
                    let allSelected = selectedLibraries.count == loginState.libraries.count
                    Button(allSelected ? "取消全选" : "全选") {
                        selectedLibraries = allSelected ? [] : Set(loginState.libraries.map(\.id))
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("server-library-toggle-all")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24).padding(.vertical, 14)
    }

    @ViewBuilder
    private var libraryForm: some View {
        if loginState.libraries.isEmpty {
            Text("服务器暂无可用的视频媒体库。可以先保存连接，添加媒体后再重新选择。")
                .font(.callout).foregroundStyle(.secondary).padding(.vertical, 22)
        } else {
            VStack(spacing: 0) {
                ForEach(loginState.libraries) { library in
                    if library.id != loginState.libraries.first?.id { Divider().padding(.leading, 40) }
                    Toggle(isOn: Binding(get: { selectedLibraries.contains(library.id) }, set: {
                        if $0 { selectedLibraries.insert(library.id) } else { selectedLibraries.remove(library.id) }
                    })) {
                        Label(library.name, systemImage: library.collectionType == "tvshows" ? "tv" : "film")
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox)
                    .padding(.horizontal, 12)
                    .help(library.name)
                    .accessibilityIdentifier("server-library-\(library.id)")
                }
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var submitLabel: String {
        if loginState.authenticated != nil { return selectedLibraries.isEmpty ? "保存连接" : "添加媒体库" }
        if loginState.needsPlexAuthorization {
            if loginState.awaitingPlex { return "等待授权…" }
            return loginState.working ? "正在准备…" : "登录 Plex"
        }
        return loginState.working ? "正在连接…" : "连接服务器"
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if loginState.authenticated != nil {
                Button("返回修改") {
                    loginState.back()
                    selectedLibraries = []
                    DispatchQueue.main.async { focusedField = loginState.usesPlexAccount ? nil : .password }
                }
            } else {
                Label("连接仅保存在此 Mac", systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if loginState.working { ProgressView().controlSize(.small).accessibilityLabel("正在连接") }
            Button("取消", action: cancel).keyboardShortcut(.cancelAction)
            Button(submitLabel) {
                if loginState.authenticated == nil { loginState.login() } else { save() }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(loginState.authenticated == nil ? !loginState.canSubmit : loginState.working)
            .keyboardShortcut(.defaultAction).accessibilityIdentifier("server-submit")
        }.padding(.horizontal, 24).padding(.vertical, 16)
    }

    private func sectionTitle(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func field<Content: View>(_ title: String, hint: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(title)
                if let hint { Text(hint).foregroundStyle(.secondary) }
            }.font(.callout)
            content().textFieldStyle(.roundedBorder).controlSize(.large)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func save() {
        guard let authenticated = loginState.authenticated else { return }
        do {
            try model.add(authenticated, libraryIDs: loginState.libraries.map(\.id).filter { selectedLibraries.contains($0) },
                          name: name.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        } catch { loginState.error = error.localizedDescription }
    }
    private func cancel() { showPassword = false; loginState.cancel(); dismiss() }
}
