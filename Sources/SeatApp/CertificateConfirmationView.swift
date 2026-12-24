import Foundation
import SwiftUI
import SeatCore

/// A login attempt is immutable so a late handshake can never approve newly edited input.
struct ServerLoginAttempt: Equatable {
    let kind: ServerKind
    let address: String
    let username: String
    let password: String
    let allowHTTP: Bool
    let compatibilityMode: Bool
    let deviceID: String
    let plexResource: PlexServerResource?
}

struct ServerLoginServices {
    var authenticate: (ServerLoginAttempt, CertificatePin?) async throws -> AuthenticatedServer
    var inspect: (URL) async throws -> CertificateInspection
    var libraries: (AuthenticatedServer, String) async throws -> [MediaLibrary]

    static let live = ServerLoginServices(authenticate: { attempt, pin in
        try await MediaServerClient.authenticate(kind: attempt.kind, address: attempt.address,
            username: attempt.username, password: attempt.password, allowInsecureHTTP: attempt.allowHTTP,
            deviceID: attempt.deviceID, compatibilityMode: attempt.compatibilityMode, certificatePin: pin, plexResource: attempt.plexResource)
    }, inspect: { try await CertificateInspector.inspect(url: $0) }, libraries: { result, deviceID in
        try await MediaServerClient(connection: result.connection, token: result.token, deviceID: deviceID).libraries()
    })
}

@MainActor
final class ServerLoginState: ObservableObject {
    struct Challenge: Identifiable {
        let id: UUID
        let inspection: CertificateInspection
        let previousFingerprint: String?
        fileprivate let attempt: ServerLoginAttempt
    }
    @Published private(set) var kind: ServerKind = .emby
    @Published var addressForm = ServerAddressForm() { didSet { if addressForm != oldValue { inputChanged(clearPin: true) } } }
    @Published var username = "" { didSet { if username != oldValue { inputChanged() } } }
    @Published var password = "" { didSet { if password != oldValue { inputChanged() } } }
    @Published private(set) var compatibilityMode = false
    @Published private(set) var working = false
    @Published var error: String?
    @Published private(set) var authenticated: AuthenticatedServer?
    @Published private(set) var libraries: [MediaLibrary] = []
    @Published private(set) var challenge: Challenge?
    private var pin: CertificatePin?
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private let deviceID: String
    private let diagnostics: SeatErrorRecorder
    private let services: ServerLoginServices
    private let plexServices: PlexLoginServices
    private let existing: ServerConnection?
    @Published private(set) var plexResources: [PlexServerResource] = []
    @Published private(set) var plexResourceID: String?
    @Published private(set) var plexURL: URL?
    @Published private(set) var awaitingPlex = false
    @Published var plexManual = false {
        didSet {
            if oldValue != plexManual && !isInitializing {
                resetPlex(); clearPassword(); inputChanged(clearPin: true)
            }
        }
    }
    var usesPlexAccount: Bool { kind == .plex && !plexManual }
    var needsPlexAuthorization: Bool { usesPlexAccount && plexResources.isEmpty }
    var plexResource: PlexServerResource? { plexResources.first { $0.identifier == plexResourceID } }

    private var isInitializing = true
    private var clearingPassword = false

    /// Compatibility accessors keep one editable address model as the source of truth.
    var address: String {
        get { addressForm.preview ?? addressForm.host }
        set { addressForm.updateHost(newValue, defaultPath: source.defaultPath) }
    }
    var allowHTTP: Bool {
        get { !addressForm.useHTTPS }
        set { addressForm.useHTTPS = !newValue }
    }
    var source: ServerLoginSource {
        get {
            if kind == .emby && compatibilityMode { return .compatible }
            return ServerLoginSource(rawValue: kind.rawValue) ?? .emby
        }
        set {
            guard source != newValue else { return }
            if source.usesToken || newValue.usesToken {
                clearPassword(); username = ""
                addressForm = ServerAddressForm()
            } else if [.fnos, .zspace].contains(newValue) || [.fnos, .zspace].contains(source) {
                // Do not carry a password into a different local HTTP service.
                clearPassword()
            }
            resetPlex()
            plexManual = false
            kind = newValue.kind
            compatibilityMode = newValue == .compatible || newValue == .ugreen
            addressForm = newValue.applyingDefaults(to: addressForm)
            inputChanged(clearPin: true)
        }
    }
    var validationMessage: String? {
        if usesPlexAccount { return nil }
        if let issue = addressForm.validationMessage { return issue }
        if let url = try? addressForm.endpoint().baseURL, !kind.acceptsEndpoint(url) {
            return "请粘贴 KinoFlow 设置中的 HTTPS 服务器地址，域名应为 kinoflow.cn 或其子域名。"
        }
        return nil
    }
    var canSubmit: Bool {
        guard !working, challenge == nil else { return false }
        if needsPlexAuthorization { return true }
        guard let attempt else { return false }
        if usesPlexAccount { return true }
        if source.usesToken, attempt.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        return kind == .plex || !attempt.username.isEmpty
    }

    init(deviceID: String, existing: ServerConnection? = nil, initialSource: ServerLoginSource = .emby,
         services: ServerLoginServices = .live,
         plexServices: PlexLoginServices = .live, diagnostics: SeatErrorRecorder? = nil) {
        self.diagnostics = diagnostics ?? SeatErrorRecorder()
        self.deviceID = deviceID; self.services = services; self.plexServices = plexServices; self.existing = existing
        if let existing {
            kind = existing.kind; addressForm = ServerAddressForm(url: existing.baseURL)
            username = existing.kind == .plex ? "" : existing.username
            plexManual = existing.kind == .plex && existing.userID.hasPrefix("manual:")
            compatibilityMode = existing.compatibilityMode
            pin = existing.certificatePin
        }
        isInitializing = false
        if existing == nil { source = initialSource }
    }

    private var attempt: ServerLoginAttempt? {
        if usesPlexAccount {
            guard let resource = plexResource, let url = plexURL, resource.connections.contains(url) else { return nil }
            return ServerLoginAttempt(kind: .plex, address: url.absoluteString,
                username: resource.accountName ?? "Plex", password: "", allowHTTP: url.scheme == "http",
                compatibilityMode: false, deviceID: deviceID, plexResource: resource)
        }
        guard let endpoint = try? addressForm.endpoint(), kind.acceptsEndpoint(endpoint.baseURL) else { return nil }
        return ServerLoginAttempt(kind: kind, address: endpoint.baseURL.absoluteString,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: source.usesToken ? password.trimmingCharacters(in: .whitespacesAndNewlines) : password,
            allowHTTP: allowHTTP, compatibilityMode: compatibilityMode, deviceID: deviceID, plexResource: nil)
    }

    func selectPlexServer(_ id: String) {
        guard let resource = plexResources.first(where: { $0.identifier == id }) else { return }
        inputChanged(clearPin: true)
        applyPlexServer(resource)
    }

    private func applyPlexServer(_ resource: PlexServerResource) {
        let id = resource.identifier
        plexResourceID = id
        let previous = existing.flatMap { $0.serverID == "plex:" + id ? $0.baseURL : nil }
        plexURL = resource.connections.first { $0 == previous } ?? resource.connections.first
        if previous == plexURL { pin = existing?.certificatePin }
    }

    func selectPlexURL(_ url: URL) {
        guard plexResource?.connections.contains(url) == true else { return }
        inputChanged(clearPin: true)
        plexURL = url
    }

    func resetPlex() {
        inputChanged(clearPin: true)
        plexResources = []; plexResourceID = nil; plexURL = nil
    }

    private func authorizePlex() {
        invalidate()
        let requestID = generation
        working = true; error = nil
        task = Task {
            defer {
                if generation == requestID { working = false; awaitingPlex = false }
            }
            do {
                let pin = try await plexServices.requestPin(deviceID)
                try Task.checkCancellation()
                guard generation == requestID, needsPlexAuthorization else { return }
                guard plexServices.open(pin.authorizationURL) else {
                    error = "无法打开 Plex 登录页，请检查默认浏览器后重试。"; return
                }
                awaitingPlex = true
                let resources = try await plexServices.waitForServers(pin, deviceID)
                try Task.checkCancellation()
                guard generation == requestID, needsPlexAuthorization else { return }
                let servers = resources.filter { !$0.connections.isEmpty }
                guard let first = servers.first else {
                    error = "账号下没有可直连的 Plex 服务器。请确认服务器已启动并允许此账号访问。"; return
                }
                plexResources = servers
                let previous = servers.first { "plex:" + $0.identifier == existing?.serverID }
                applyPlexServer(previous ?? first)
            } catch {
                guard !Task.isCancelled, generation == requestID else { return }
                diagnostics.record(.login, error: error)
                self.error = (error as? PlexAccountError)?.localizedDescription ?? "Plex 授权失败，请稍后重试。"
            }
        }
    }
    private func inputChanged(clearPin: Bool = false) {
        guard !isInitializing, !clearingPassword else { return }
        invalidate(); if clearPin { pin = nil }; authenticated = nil; libraries = []; error = nil
    }
    private func invalidate() {
        generation = UUID(); task?.cancel(); task = nil; working = false; awaitingPlex = false; challenge = nil
    }
    private func clearPassword() {
        clearingPassword = true; password = ""; clearingPassword = false
    }
    func cancel() { resetPlex(); clearPassword() }
    func back() { invalidate(); authenticated = nil; libraries = []; error = nil }
    func cancelTrust() { invalidate(); pin = nil; error = "未信任此证书，未继续登录。" }

    func login() {
        guard !working, challenge == nil else { return }
        if needsPlexAuthorization { authorizePlex(); return }
        guard let submitted = attempt else {
            error = validationMessage ?? "请输入服务器地址。"; return
        }
        guard submitted.kind == .plex || !submitted.username.isEmpty else { error = "请输入服务器用户名。"; return }
        if source.usesToken, !usesPlexAccount, submitted.password.isEmpty {
            error = "请输入\(source.passwordLabel)。"; return
        }
        begin(submitted, certificatePin: pin)
    }
    func approve(_ challengeID: UUID) {
        guard let candidate = challenge, candidate.id == challengeID, candidate.attempt == attempt,
              candidate.inspection.canApprove else { return }
        do {
            let approved = try candidate.inspection.makePin()
            challenge = nil; pin = approved
            begin(candidate.attempt, certificatePin: approved)
        } catch { self.error = error.localizedDescription }
    }
    private func begin(_ submitted: ServerLoginAttempt, certificatePin: CertificatePin?) {
        invalidate()
        let requestID = generation
        working = true; error = nil
        task = Task {
            defer { if generation == requestID { working = false } }
            do {
                var result = try await services.authenticate(submitted, certificatePin)
                try Task.checkCancellation()
                guard generation == requestID, attempt == submitted else { return }
                if source.usesHostName, result.connection.name == submitted.kind.name,
                   let host = URL(string: submitted.address)?.host {
                    // The compatibility API has no public server-name discovery. Its
                    // protocol fallback is not a useful name when adding multiple NASes.
                    result.connection.name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
                }
                let available = try await services.libraries(result, deviceID)
                try Task.checkCancellation()
                guard generation == requestID, attempt == submitted else { return }
                authenticated = result; libraries = available; clearPassword()
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, generation == requestID, attempt == submitted else { return }
                guard submitted.kind != .kinoflow, Self.isCertificateFailure(error) else {
                    diagnostics.record(.login, error: error)
                    self.error = error.localizedDescription; return
                }
                do {
                    let endpoint = try ServerEndpoint(address: submitted.address, allowInsecureHTTP: submitted.allowHTTP)
                    // No account, password, token or previous certificate exception enters inspection.
                    let inspection = try await services.inspect(endpoint.baseURL)
                    try Task.checkCancellation()
                    guard generation == requestID, attempt == submitted else { return }
                    challenge = Challenge(id: UUID(), inspection: inspection,
                        previousFingerprint: certificatePin?.sha256Fingerprint, attempt: submitted)
                } catch is CancellationError { }
                catch {
                    guard !Task.isCancelled, generation == requestID else { return }
                    diagnostics.record(.login, error: error)
                    self.error = error.localizedDescription
                }
            }
        }
    }
    private static func isCertificateFailure(_ error: Error) -> Bool {
        guard let error = error as? MediaServerError else { return false }
        if case .certificate = error { return true }
        return false
    }
}

struct CertificateConfirmationView: View {
    let challenge: ServerLoginState.Challenge
    let approve: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("核对此服务器证书", systemImage: "exclamationmark.shield")
                .font(.system(size: 23, weight: .semibold)).foregroundStyle(.orange)
            Text("服务器的身份未通过系统验证。只有在你能确认地址和证书来自自己的服务器时，才继续登录。此选择仅适用于 Seat 中的这一个服务器地址和端口。")
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            if let previous = challenge.previousFingerprint, previous != challenge.inspection.sha256Fingerprint {
                Text("证书与先前信任的证书不同。服务器可能更换了证书，也可能有连接被截获的风险，请重新核对。")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    field("服务器地址（含端口）", challenge.inspection.origin)
                    field("颁发给", challenge.inspection.subject)
                    field("颁发者", challenge.inspection.issuer)
                    field("有效期", "\(date(challenge.inspection.validFrom)) — \(date(challenge.inspection.validUntil))")
                    field("SHA-256 指纹（请与服务器端核对）", challenge.inspection.sha256Fingerprint, mono: true)
                    if let previous = challenge.previousFingerprint {
                        field("先前信任的 SHA-256 指纹", previous, mono: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    .background(SeatStyle.panel, in: RoundedRectangle(cornerRadius: 9))
            }.frame(maxHeight: 320)
            if let failure = challenge.inspection.trustFailureDescription {
                Text(failure).font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("自签名证书或证书名称与地址不一致时，系统无法确认对方身份。请从服务器管理员提供的独立渠道核对上面的完整指纹。")
                .font(.system(size: 11)).foregroundStyle(SeatStyle.secondary).fixedSize(horizontal: false, vertical: true)
            if !challenge.inspection.canApprove {
                Text("此证书已过期、尚未生效或无法安全使用。请先在服务器修复证书，再重新连接。")
                    .font(.system(size: 12)).foregroundStyle(.orange)
            }
            HStack {
                Button("取消", role: .cancel, action: cancel).keyboardShortcut(.defaultAction)
                Spacer()
                Button("仅信任这张证书并继续", action: approve)
                    .disabled(!challenge.inspection.canApprove)
                    .buttonStyle(.bordered)
                    // Deliberately no defaultAction: Return must never grant certificate trust.
            }
        }.padding(28).frame(width: 570).background(SeatStyle.background)
            .preferredColorScheme(.dark).interactiveDismissDisabled().onExitCommand(perform: cancel)
    }
    private func field(_ title: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 10)).foregroundStyle(SeatStyle.secondary)
            Text(value).font(.system(size: 11, design: mono ? .monospaced : .default)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private func date(_ value: Date?) -> String {
        guard let value else { return "无法读取" }
        return value.formatted(date: .numeric, time: .standard)
    }
}
