import SwiftUI
import WebKit

// MARK: - Hidden Signer Host WebView

@MainActor
final class SignerWebViewHosts {
    enum Placement { case background, inspector }

    private var webView: WKWebView?
    private weak var background: UIView?
    private weak var inspector: UIView?

    init(webView: WKWebView) {
        self.webView = webView
    }

    func attach(_ view: UIView, at placement: Placement) {
        switch placement {
        case .background: background = view
        case .inspector: inspector = view
        }
        updateMount()
    }

    func detach(_ view: UIView, at placement: Placement) {
        switch placement {
        case .background where background === view: background = nil
        case .inspector where inspector === view: inspector = nil
        default: return
        }
        updateMount()
    }

    func releaseWebView() {
        background = nil
        inspector = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    private func updateMount() {
        guard let webView else { return }
        let target = inspector ?? background
        guard webView.superview !== target else { return }
        webView.removeFromSuperview()
        if let target {
            webView.frame = target.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            target.addSubview(webView)
        }
    }
}

struct SignerHostWebViewRepresentable: UIViewRepresentable {
    let hosts: SignerWebViewHosts
    var placement: SignerWebViewHosts.Placement = .background

    func makeUIView(context: Context) -> HostView {
        let view = HostView(frame: .zero)
        view.update(hosts: hosts, placement: placement)
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        view.update(hosts: hosts, placement: placement)
    }

    static func dismantleUIView(_ view: HostView, coordinator: Void) {
        view.releaseHost()
    }

    final class HostView: UIView {
        private var hosts: SignerWebViewHosts?
        private var placement: SignerWebViewHosts.Placement = .background

        func update(hosts: SignerWebViewHosts, placement: SignerWebViewHosts.Placement) {
            if self.hosts !== hosts || self.placement != placement {
                releaseHost()
                self.hosts = hosts
                self.placement = placement
            }
            if window != nil { hosts.attach(self, at: placement) }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                hosts?.attach(self, at: placement)
            } else {
                hosts?.detach(self, at: placement)
            }
        }

        func releaseHost() {
            hosts?.detach(self, at: placement)
            hosts = nil
        }
    }
}

// MARK: - Interactive Google Login Sheet

enum AccountSetupTarget {
    case existing(UUID)
    case new(label: String)

    var accountID: UUID? {
        if case .existing(let id) = self { return id }
        return nil
    }

    @MainActor
    func displayLabel(in pool: WebViewSignerPool) -> String {
        switch self {
        case .existing(let id):
            return pool.profile(for: id)?.label ?? "账号"
        case .new(let label):
            return label.isEmpty ? "新账号" : label
        }
    }
}

enum WebLoginSaveState {
    case signedOut, saved, unsaved

    init(session: StoredSession, existing: AccountProfile?) {
        guard let current = session.sapisidValues else {
            self = .signedOut
            return
        }
        // An existing account opens its own WebKit store. Simply opening it
        // does not constitute a new login, nor does a routine cookie rotation.
        guard let existing, existing.loginRequired != true,
              let previous = existing.session.sapisidValues, previous == current,
              existing.session.authUserIndex == session.authUserIndex,
              !session.invalidatesCredentialRevision(comparedTo: existing.session) else {
            self = .unsaved
            return
        }
        self = .saved
    }
}

struct LoginWebViewSheet: View {
    let target: AccountSetupTarget
    var onAccountAdded: (() -> Void)? = nil

    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss

    @State private var currentURL = ""
    @State private var loginState = WebLoginSaveState.signedOut
    @State private var loginCheckID = UUID()
    @State private var showExitConfirmation = false
    @State private var isLoading = true
    @State private var isFinishing = false
    @State private var credentialEdit: UUID?
    @State private var loginPreparationError: String?
    @State private var loginErrorMessage = ""
    @State private var showLoginError = false
    @State private var pageZoom: CGFloat = 1.0
    @State private var draftDataStore = WKWebsiteDataStore.nonPersistent()
    @State private var detectedEmail = ""

    private var hasSAPISID: Bool { loginState != .signedOut }

    private var loginDataStore: WKWebsiteDataStore {
        if let id = target.accountID { return container.pool.dataStore(for: id) }
        return draftDataStore
    }

    private var initialLoginURL: URL? {
        let index = target.accountID.flatMap { container.pool.profile(for: $0)?.session.authUserIndex } ?? "0"
        return PlaygroundHookScript.temporaryChatURL(authUserIndex: index)
    }

    private var browserAuthUserIndex: UInt? {
        URL(string: currentURL).flatMap { PlaygroundHookScript.authUserIndex(in: $0) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    StatusPill(
                        title: hasSAPISID ? "已检测到 Google 登录态" : "请完成 Google 登录",
                        color: hasSAPISID ? AppTheme.success : AppTheme.warning
                    )
                    Spacer()
                    Button {
                        pageZoom = (pageZoom >= 0.99) ? 0.8 : 1.0
                    } label: {
                        Text(pageZoom >= 0.99 ? "100%" : "80%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)

                Divider()

                if target.accountID == nil || credentialEdit != nil,
                   let initialLoginURL {
                    InteractiveLoginWebView(
                        initialURL: initialLoginURL,
                        dataStore: loginDataStore,
                        pageZoom: pageZoom,
                        currentURL: $currentURL,
                        isLoading: $isLoading,
                        onSessionChanged: { loginCheckID = UUID() },
                        onEmailDetected: { email in
                            detectedEmail = email
                            if !email.isEmpty { loginCheckID = UUID() }
                        }
                    )
                } else if let loginPreparationError {
                    if #available(iOS 17.0, *) {
                        ContentUnavailableView("暂时无法登录", systemImage: "person.crop.circle.badge.exclamationmark",
                                               description: Text(loginPreparationError))
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.badge.exclamationmark")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("暂时无法登录")
                                .font(.headline)
                            Text(loginPreparationError)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding()
                    }
                } else if initialLoginURL == nil {
                    if #available(iOS 17.0, *) {
                        ContentUnavailableView("无法打开 AI Studio 页面", systemImage: "globe")
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "globe")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("无法打开 AI Studio 页面")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding()
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("登录 · \(target.displayLabel(in: container.pool))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { requestExit() }
                        .disabled(isFinishing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        isFinishing = true
                        Task { await finishLogin() }
                    } label: {
                        if isFinishing {
                            ProgressView()
                        } else {
                            Text(target.accountID == nil ? "添加账号" : "完成登录")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isFinishing || (target.accountID != nil && credentialEdit == nil))
                }
            }
            .task {
                if let id = target.accountID, credentialEdit == nil {
                    do {
                        let edit = try await container.pool.beginCredentialEdit(for: id)
                        if Task.isCancelled {
                            container.pool.endCredentialEdit(for: id, edit: edit)
                            return
                        }
                        credentialEdit = edit
                        loginCheckID = UUID()
                        loginPreparationError = nil
                    } catch {
                        if !Task.isCancelled { loginPreparationError = error.localizedDescription }
                    }
                }
            }
            .task(id: loginCheckID) { await updateLoginStatus() }
            .onDisappear {
                if let id = target.accountID, let credentialEdit {
                    container.pool.endCredentialEdit(for: id, edit: credentialEdit)
                }
            }
            .alert(loginErrorMessage, isPresented: $showLoginError) {
                Button("好", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(isFinishing || loginState == .unsaved)
        .background {
            if loginState == .unsaved {
                LoginDismissAttempt(onAttempt: requestExit)
                    .frame(width: 0, height: 0)
            }
        }
        .alert(target.accountID == nil ? "新账号尚未保存" : "登录状态尚未保存",
               isPresented: $showExitConfirmation) {
            Button("留在此页", role: .cancel) {}
            Button("直接退出", role: .destructive) { dismiss() }
        } message: {
            Text(target.accountID == nil
                 ? "直接退出将不会添加刚登录的账号。确定退出吗？"
                 : "直接退出将不会保存本次登录。确定退出吗？")
        }
    }

    private func requestExit() {
        guard !isFinishing, !showLoginError else { return }
        if loginState == .unsaved {
            showExitConfirmation = true
        } else {
            dismiss()
        }
    }

    private func updateLoginStatus() async {
        guard target.accountID == nil || credentialEdit != nil else { return }
        var session = StoredSession()
        session.cookies = await AccountSignerInstance.googleCookies(from: loginDataStore)
        guard !Task.isCancelled, !isFinishing else { return }
        let existing = target.accountID.flatMap { container.pool.profile(for: $0) }
        session.authUserIndex = browserAuthUserIndex.map(String.init) ?? existing?.session.authUserIndex ?? "0"
        session.email = detectedEmail
        loginState = WebLoginSaveState(session: session, existing: existing)
    }

    private func draftSession() async -> StoredSession {
        var session = StoredSession()
        session.cookies = await AccountSignerInstance.googleCookies(from: draftDataStore)
        if let browserAuthUserIndex { session.authUserIndex = String(browserAuthUserIndex) }
        session.email = detectedEmail
        session.updatedAt = Date()
        return session
    }

    private func finishLogin() async {
        defer { isFinishing = false }

        switch target {
        case .existing(let id):
            guard let credentialEdit, await container.pool.finishInteractiveLogin(
                for: id, edit: credentialEdit, authUserIndex: browserAuthUserIndex, email: isLoading ? nil : detectedEmail
            ) else {
                loginErrorMessage = "请先完成 Google 登录"
                showLoginError = true
                return
            }
            container.refreshAfterCredentialUpdate(id: id)
        case .new(let label):
            let session = await draftSession()
            loginState = WebLoginSaveState(session: session, existing: nil)
            guard session.hasSAPISID else {
                loginErrorMessage = "请先完成 Google 登录"
                showLoginError = true
                return
            }
            do {
                let account = try await container.pool.addAccount(label: label, session: session)
                container.refreshAfterCredentialUpdate(id: account.id)
                onAccountAdded?()
            } catch {
                loginErrorMessage = error.localizedDescription
                showLoginError = true
                return
            }
        }

        loginState = .saved
        dismiss()
    }
}

// SwiftUI can block a sheet swipe on iOS 17, but does not notify the view
// about the attempt. Only observe the presented sheet while a login is pending.
private struct LoginDismissAttempt: UIViewControllerRepresentable {
    let onAttempt: () -> Void

    func makeUIViewController(context: Context) -> Observer { Observer() }

    func updateUIViewController(_ observer: Observer, context: Context) {
        observer.onAttempt = onAttempt
        observer.attach()
    }

    static func dismantleUIViewController(_ observer: Observer, coordinator: ()) {
        observer.detach()
    }

    final class Observer: UIViewController, UIAdaptivePresentationControllerDelegate {
        var onAttempt: (() -> Void)?
        private weak var sheet: UIPresentationController?
        private weak var original: UIAdaptivePresentationControllerDelegate?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil { detach() } else { attach() }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attach()
        }

        func attach() {
            guard var host = parent else { return }
            while let next = host.parent { host = next }
            guard host.presentingViewController != nil, let presentation = host.presentationController,
                  presentation.delegate !== self else { return }
            detach()
            sheet = presentation
            original = presentation.delegate
            presentation.delegate = self
        }

        func detach() {
            if let sheet, sheet.delegate === self { sheet.delegate = original }
            sheet = nil
            original = nil
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
            false
        }

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            onAttempt?()
        }
    }
}

private struct InteractiveLoginWebView: UIViewRepresentable {
    let initialURL: URL
    let dataStore: WKWebsiteDataStore
    let pageZoom: CGFloat
    @Binding var currentURL: String
    @Binding var isLoading: Bool
    let onSessionChanged: () -> Void
    let onEmailDetected: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.customUserAgent = AccountSignerInstance.safariUserAgent
        wv.pageZoom = pageZoom
        wv.navigationDelegate = context.coordinator
        dataStore.httpCookieStore.add(context.coordinator)
        wv.load(URLRequest(url: initialURL))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if abs(uiView.pageZoom - pageZoom) > 0.01 {
            uiView.pageZoom = pageZoom
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.invalidateEmailProbe()
        uiView.configuration.websiteDataStore.httpCookieStore.remove(coordinator)
        uiView.navigationDelegate = nil
        uiView.stopLoading()
        uiView.loadHTMLString("", baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        var parent: InteractiveLoginWebView
        private var currentNavigation: WKNavigation?
        private var emailProbeRevision = UUID()
        init(parent: InteractiveLoginWebView) { self.parent = parent }

        func invalidateEmailProbe() { emailProbeRevision = UUID() }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            parent.onSessionChanged()
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            currentNavigation = navigation
            invalidateEmailProbe()
            parent.onEmailDetected("")
            parent.isLoading = true
            parent.currentURL = webView.url?.absoluteString ?? ""
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard stopLoading(for: navigation, on: webView) else { return }
            parent.onSessionChanged()
            let revision = emailProbeRevision
            probeAccountEmail(on: webView, revision: revision)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak webView] in
                guard let webView else { return }
                self?.probeAccountEmail(on: webView, revision: revision)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            stopLoading(for: navigation, on: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            stopLoading(for: navigation, on: webView)
        }

        @discardableResult
        private func stopLoading(for navigation: WKNavigation?, on webView: WKWebView) -> Bool {
            guard currentNavigation === navigation else { return false }
            parent.isLoading = false
            parent.currentURL = webView.url?.absoluteString ?? ""
            return true
        }

        private func probeAccountEmail(on webView: WKWebView, revision: UUID) {
            guard emailProbeRevision == revision, let url = webView.url,
                  PlaygroundHookScript.authUserIndex(in: url) != nil else { return }
            let js = #"""
            (() => {
              const re = /([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})/;
              const d = window.WIZ_global_data;
              if (d && typeof d.oPEP7c === 'string') {
                const m = d.oPEP7c.match(re);
                if (m) return m[1];
              }
              const els = document.querySelectorAll("[data-email], button[aria-label*='@'], a[aria-label*='@'], [title*='@']");
              for (const el of els) {
                const raw = el.getAttribute("data-email") || el.getAttribute("aria-label") || el.getAttribute("title") || "";
                const m = raw.match(re);
                if (m) return m[1];
              }
              return "";
            })()
            """#
            webView.evaluateJavaScript(js) { [weak self, weak webView] res, _ in
                guard let self, self.emailProbeRevision == revision, webView?.url == url,
                      let email = res as? String, !email.isEmpty else { return }
                self.parent.onEmailDetected(email)
            }
        }
    }
}

// MARK: - Manual Cookie Import Sheet

struct CookieImportSheet: View {
    let target: AccountSetupTarget
    var onAccountAdded: (() -> Void)? = nil

    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss

    @State private var rawInput = ""
    @State private var authUserIndexInput = ""
    @State private var errorMessage: String?
    @State private var isSaving = false

    private var confirmTitle: String {
        if target.accountID == nil { return "导入并添加" }
        return container.server.isRunning ? "导入并刷新" : "导入"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $rawInput)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 190)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("Cookie 文本或 JSON")
                } footer: {
                    Text("支持三种格式：\n1. 浏览器导出的 JSON Cookie 数组（如 EditThisCookie / Playwright）\n2. 键值对 JSON（{\"SAPISID\": \"...\", ...}）\n3. 原始 HTTP Cookie 请求头（SID=...; SAPISID=...; __Secure-1PAPISID=...）")
                }

                Section {
                    TextField("Google 账号序号（可选）", text: $authUserIndexInput)
                        .keyboardType(.numberPad)
                } footer: {
                    Text(target.accountID == nil
                         ? "填写 AI Studio 地址中 /u/ 后的数字。留空使用 0。"
                         : "填写 AI Studio 地址中 /u/ 后的数字。留空沿用当前账号的序号。")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.danger)
                    }
                }

                Section {
                    Button {
                        if let paste = UIPasteboard.general.string {
                            rawInput = paste
                            errorMessage = nil
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("导入 Cookie · \(target.displayLabel(in: container.pool))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle) {
                        let indexInput = authUserIndexInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        let authUserIndex = UInt(indexInput)
                        guard indexInput.isEmpty || authUserIndex != nil else {
                            errorMessage = "Google 账号序号必须是非负整数。"
                            return
                        }

                        isSaving = true
                        errorMessage = nil
                        Task { await importCookies(authUserIndex: authUserIndex) }
                    }
                    .disabled(isSaving || rawInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func importCookies(authUserIndex: UInt?) async {
        defer { isSaving = false }
        do {
            let accountID: UUID
            switch target {
            case .existing(let id):
                try await container.pool.importManualCookies(for: id, rawInput: rawInput, authUserIndex: authUserIndex)
                accountID = id
            case .new(let label):
                let account = try await container.pool.addAccount(
                    label: label, importedCookies: rawInput, authUserIndex: authUserIndex
                )
                accountID = account.id
                onAccountAdded?()
            }

            container.refreshAfterCredentialUpdate(id: accountID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Live Account WebView Inspector Sheet

struct SignerDebugSheet: View {
    let signer: AccountSignerInstance

    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let accountLabel = container.pool.profile(for: signer.accountID)?.label ?? "账号"
        SignerDebugBodyView(
            accountID: signer.accountID,
            accountLabel: accountLabel,
            signer: signer,
            dismissAction: { dismiss() }
        )
    }
}

private struct SignerDebugBodyView: View {
    let accountID: UUID
    let accountLabel: String
    @ObservedObject var signer: AccountSignerInstance
    let dismissAction: () -> Void

    @EnvironmentObject private var container: AppContainer
    @State private var isBootstrapping = false
    @State private var bootError: String?

    private var accentColor: Color { AppTheme.accent }
    private var accentSoft: Color { AppTheme.accentSoft }
    private var accentBorder: Color { AppTheme.accentBorder }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        StatusPill(
                            title: signer.isSignerReady ? "页面会话已就绪" : "正在准备页面会话",
                            color: signer.isSignerReady ? AppTheme.success : AppTheme.warning
                        )
                        Spacer()
                        Button {
                            Task {
                                isBootstrapping = true
                                bootError = nil
                                do {
                                    try await signer.bootstrapSigner(forceReset: true, reloadPage: true)
                                    await container.server.refreshModelCatalog(for: accountID)
                                } catch {
                                    bootError = error.localizedDescription
                                }
                                isBootstrapping = false
                            }
                        } label: {
                            if isBootstrapping {
                                ProgressView().controlSize(.small)
                                    .frame(width: 72, height: 28)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption.weight(.semibold))
                                    Text("刷新会话")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(accentBorder, lineWidth: 1))
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isBootstrapping || container.pool.regionPauseMessage != nil)
                    }

                    Text("状态: \(signer.lastStatusMessage)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let bootError {
                        Text(bootError)
                            .font(.caption)
                            .foregroundStyle(AppTheme.danger)
                    }
                }
                .padding()
                .background(.ultraThinMaterial)

                Divider()

                SignerHostWebViewRepresentable(hosts: signer.webViewHosts, placement: .inspector)
            }
            .navigationTitle("AI Studio 网页 · \(accountLabel)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismissAction() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        signer.loadTemporaryChatPage()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                }
            }
        }
    }
}
