import CryptoKit
import Foundation
import Network

final class MakerSuiteClient: @unchecked Sendable {
    enum UpstreamError: LocalizedError {
        case serviceNotRunning
        case notSignedIn
        case accountsRequireVerification(message: String)
        case tierRequired(tier: AccountTier, requiresPaidPlan: Bool)
        case regionPaused(message: String)
        case allCooldown(retryAfterSeconds: Int)
        case httpError(MakerSuiteHTTPError)
        case invalidWireStream(String)
        case transportError(status: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .serviceNotRunning:
                return "本地服务未运行，请在「概览」启动服务。"
            case .notSignedIn:
                return "此模型暂无可用账号，请检查账号登录状态。"
            case .accountsRequireVerification(let message):
                return message
            case .tierRequired(let tier, let requiresPaidPlan):
                if requiresPaidPlan {
                    return "此模型需要付费 \(tier.displayName) 账号（试用订阅不可用）。"
                }
                return "此模型需要 \(tier.displayName) 账号。"
            case .regionPaused(let message):
                return "\(MakerSuiteClient.regionPauseNotice)\n\(message)"
            case .allCooldown(let seconds):
                return "所有可用账号都在冷却中，请在 \(Self.cooldownDuration(seconds))后重试，或在「账号」页清除冷却。"
            case .httpError(let failure):
                if failure.kind == .verificationRequired { return failure.message }
                if failure.kind == .unsupportedRegion {
                    return "\(MakerSuiteClient.regionPauseNotice)\n\(failure.message)"
                }
                return "上游 HTTP \(failure.statusCode): \(failure.message)"
            case .invalidWireStream(let msg):
                return msg
            case .transportError(_, let message):
                return message
            }
        }

        private static func cooldownDuration(_ seconds: Int) -> String {
            if seconds < 60 { return "\(max(1, seconds)) 秒" }
            if seconds < 3_600 {
                let rest = seconds % 60
                return "\(seconds / 60) 分钟" + (rest == 0 ? "" : " \(rest) 秒")
            }
            // 长时间等待只显示到分钟，向上取整，避免提示用户提前重试。
            let minutes = seconds / 60 + (seconds % 60 == 0 ? 0 : 1)
            let rest = minutes % 60
            return "\(minutes / 60) 小时" + (rest == 0 ? "" : " \(rest) 分钟")
        }

        var statusCode: Int {
            switch self {
            case .serviceNotRunning: return 503
            case .notSignedIn: return 503
            case .accountsRequireVerification, .tierRequired, .regionPaused: return 403
            case .allCooldown: return 429
            case .httpError(let failure):
                return failure.kind == .invalidArgument ? 400 : failure.statusCode
            case .invalidWireStream: return 502
            case .transportError(let status, _): return status
            }
        }

        static func classifyTransportError(_ error: Error, hadOutput: Bool = false) -> UpstreamError? {
            if error is UpstreamError || error is CancellationError || error is AccountSignerInstance.SignerError {
                return nil
            }
            let nsError = error as NSError
            let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let isFakeIP = detail.range(of: #"\b198\.1[89]\.\d{1,3}\.\d{1,3}\b"#, options: .regularExpression) != nil

            if let h2Error = error as? HTTP2UpstreamError {
                switch h2Error {
                case .connectTimeout(let host):
                    return .transportError(status: 504, message: "连接上游超时（\(host)）")
                case .requestTimeout(let seconds):
                    return .transportError(status: 504, message: "上游等待响应超时（超过 \(seconds) 秒）")
                case .streamReset, .pingTimeout, .connectionClosed, .responseHeadersMissing:
                    return .transportError(
                        status: 502,
                        message: hadOutput ? "上游或代理在生成中途断开连接（\(detail)）" : "上游或代理连接中断（\(detail)）"
                    )
                case .invalidURL, .nonHTTP2Negotiated:
                    return .transportError(status: 502, message: "上游连接失败：\(detail)")
                }
            }
            if let nwError = error as? NWError {
                switch nwError {
                case .tls:
                    return .transportError(status: 502, message: "上游 TLS 安全连接失败，请检查代理节点或系统时间（\(detail)）")
                case .dns:
                    return .transportError(status: 502, message: "无法解析上游域名，请检查网络连接或代理配置（\(detail)）")
                case .posix(let code):
                    if code == .ECONNABORTED || code == .ENETUNREACH || code == .EHOSTUNREACH {
                        return .transportError(status: 502, message: "本机网络中断，常见于切后台、切网或代理重启（\(detail)）")
                    }
                    if code == .ETIMEDOUT {
                        return .transportError(status: 504, message: "上游连接或等待响应超时（\(detail)）")
                    }
                    return .transportError(
                        status: 502,
                        message: hadOutput ? "上游或代理在生成中途断开连接（\(detail)）" : "上游或代理连接中断（\(detail)）"
                    )
                default:
                    return .transportError(status: 502, message: "上游连接失败：\(detail)")
                }
            }

            if nsError.domain == NSURLErrorDomain {
                switch URLError.Code(rawValue: nsError.code) {
                case .timedOut:
                    return .transportError(status: 504, message: "上游连接或等待响应超时（\(detail)）")
                case .cannotFindHost, .dnsLookupFailed:
                    return .transportError(status: 502, message: "无法解析上游域名，请检查网络连接或代理配置（\(detail)）")
                case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                    return .transportError(status: 502, message: "本机当前无可用网络连接，请检查网络或代理（\(detail)）")
                case .cannotConnectToHost:
                    if isFakeIP {
                        return .transportError(status: 502, message: "无法连接代理 Fake-IP（\(detail)），请检查代理是否运行或分流设置。")
                    }
                    return .transportError(status: 502, message: "无法连接到上游服务器，请检查代理节点是否可用（\(detail)）")
                case .networkConnectionLost:
                    if isFakeIP {
                        return .transportError(status: 502, message: "代理 Fake-IP 连接中断（\(detail)），请检查代理是否运行或分流设置。")
                    }
                    return .transportError(
                        status: 502,
                        message: hadOutput ? "上游或代理在生成中途断开连接（\(detail)）" : "上游或代理连接中断（\(detail)）"
                    )
                case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                     .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
                    return .transportError(status: 502, message: "上游 TLS 安全连接失败，请检查代理节点或系统时间（\(detail)）")
                default:
                    return .transportError(status: 502, message: "上游连接失败：\(detail)")
                }
            }
            if nsError.domain == NSPOSIXErrorDomain {
                if nsError.code == Int(ECONNABORTED) || nsError.code == Int(ENETUNREACH) || nsError.code == Int(EHOSTUNREACH) {
                    return .transportError(status: 502, message: "本机网络中断，常见于切后台、切网或代理重启（\(detail)）")
                }
                if nsError.code == Int(ECONNRESET) || nsError.code == Int(EPIPE) {
                    return .transportError(
                        status: 502,
                        message: hadOutput ? "上游或代理在生成中途意外断开连接（\(detail)）" : "上游或代理连接意外中断（\(detail)）"
                    )
                }
            }
            return nil
        }

        var retryAfterSeconds: Int? {
            guard case .allCooldown(let seconds) = self else { return nil }
            return max(1, seconds)
        }
    }

    static let generateURL = URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/google.internal.alkali.applications.makersuite.v1.MakerSuiteService/GenerateContent")!
    static let benefitTierURL = URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/google.internal.alkali.applications.makersuite.v1.MakerSuiteService/GetAiStudioBenefitTier")!
    static let listModelsURL = benefitTierURL.deletingLastPathComponent().appendingPathComponent("ListModels")
    static let origin = "https://aistudio.google.com"
    static let regionPauseNotice = "Google AI Studio 不支持当前出口 IP 所在地区。上游调用已暂停，请检查出口网络后在「概览」恢复调用。"

    private struct AccountURLSessionEntry {
        let revision: UUID?
        let session: URLSession
        let multiplexer: AccountSessionMultiplexer
    }

    private final class ActiveCallHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelTask: (@Sendable () -> Void)?
        private var cancelled = false
        private let onError: ((UpstreamError) -> Void)?

        init(onError: ((UpstreamError) -> Void)? = nil) {
            self.onError = onError
        }

        func bindCancel(_ action: @escaping @Sendable () -> Void) {
            let shouldCancel: Bool = {
                lock.lock()
                defer { lock.unlock() }
                cancelTask = action
                return cancelled
            }()
            if shouldCancel { action() }
        }

        func cancel(with error: UpstreamError) {
            let action: (@Sendable () -> Void)? = {
                lock.lock()
                defer { lock.unlock() }
                guard !cancelled else { return nil }
                cancelled = true
                return cancelTask
            }()
            onError?(error)
            action?()
        }

        func cancelTaskOnly() {
            let action: (@Sendable () -> Void)? = {
                lock.lock()
                defer { lock.unlock() }
                cancelled = true
                return cancelTask
            }()
            action?()
        }
    }

    private let pool: WebViewSignerPool
    private let logger = DiagnosticLogger.shared
    private let configLock = NSLock()
    private let callsLock = NSLock()
    private var config: ProxyConfig
    private var activeCalls: [UUID: ActiveCallHandle] = [:]
    private let h2Transport = HTTP2UpstreamTransport()
    @MainActor private var accountSessions: [UUID: AccountURLSessionEntry] = [:]

    @MainActor
    init(pool: WebViewSignerPool, config: ProxyConfig) {
        self.pool = pool
        self.config = config
        pool.onRegionPauseTriggered = { [weak self] message in
            self?.cancelActiveCalls(throwing: .regionPaused(message: message))
            self?.invalidateAccountSession(for: nil, cancelInFlight: true)
        }
        pool.onAccountSessionInvalidated = { [weak self] accountID in
            self?.invalidateAccountSession(for: accountID, cancelInFlight: accountID == nil)
        }
    }

    func updateConfig(_ newConfig: ProxyConfig) {
        let proxyChanged: Bool = {
            configLock.lock()
            defer { configLock.unlock() }
            let changed = config.upstreamProxyHint != newConfig.upstreamProxyHint
            config = newConfig
            return changed
        }()
        if proxyChanged {
            Task { @MainActor [weak self] in
                self?.invalidateAccountSession(for: nil, cancelInFlight: false)
            }
        }
    }

    private func currentConfig() -> ProxyConfig {
        configLock.lock()
        defer { configLock.unlock() }
        return config
    }

    var activeCallCountForTesting: Int {
        callsLock.lock()
        defer { callsLock.unlock() }
        return activeCalls.count
    }

    private func registerActiveCall(_ id: UUID, handle: ActiveCallHandle) {
        callsLock.lock()
        activeCalls[id] = handle
        callsLock.unlock()
    }

    private func unregisterActiveCall(_ id: UUID) {
        callsLock.lock()
        activeCalls.removeValue(forKey: id)
        callsLock.unlock()
    }

    func streamGenerateContent(
        geminiBody: JSONValue,
        spec: PlaygroundModelSpec,
        trace: InvocationTrace,
        capture: UpstreamCaptureCollector? = nil
    ) -> AsyncThrowingStream<GeminiDecodedChunk, Error> {
        AsyncThrowingStream { continuation in
            let callID = UUID()
            let handle = ActiveCallHandle { error in
                continuation.finish(throwing: error)
            }
            registerActiveCall(callID, handle: handle)
            let task = Task {
                defer { self.unregisterActiveCall(callID) }
                do {
                    try await self.performStreamingWithMultiAccount(
                        callID: callID,
                        geminiBody: geminiBody,
                        spec: spec,
                        trace: trace,
                        capture: capture,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            handle.bindCancel { task.cancel() }
            continuation.onTermination = { [weak self] _ in
                handle.cancelTaskOnly()
                self?.unregisterActiveCall(callID)
            }
        }
    }

    @MainActor
    func fetchModelCatalog(for account: AccountProfile) async throws -> [PlaygroundCatalogModel] {
        try Task.checkCancellation()
        guard pool.isNetworkingEnabled else { throw UpstreamError.serviceNotRunning }
        if let message = pool.regionPauseMessage { throw UpstreamError.regionPaused(message: message) }
        guard let current = pool.profile(for: account.id), current.isEnabled, current.hasUsableLogin,
              pool.matchesSession(for: account.id, revision: account.modelCatalogRevision, authUserIndex: account.session.authUserIndex) else {
            throw CancellationError()
        }
        guard let headers = buildHeaders(from: current.session, for: Self.listModelsURL) else { throw UpstreamError.notSignedIn }

        var request = URLRequest(url: Self.listModelsURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = Data("[]".utf8)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let callID = UUID()
        let entry = accountSession(for: account.id, revision: account.modelCatalogRevision)
        let handle = ActiveCallHandle()
        registerActiveCall(callID, handle: handle)
        defer { unregisterActiveCall(callID) }
        let task = Task {
            try await entry.multiplexer.performOneShot(request, on: entry.session, endpoint: .models)
        }
        handle.bindCancel { task.cancel() }
        let (data, http) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        let failure = http.statusCode == 200 ? nil : MakerSuiteHTTPError(
            statusCode: http.statusCode, rawBody: String(decoding: data, as: UTF8.self)
        )
        if let failure, failure.kind == .unsupportedRegion {
            pauseForRegion(failure.message, currentCallID: callID)
            throw UpstreamError.httpError(failure)
        }
        guard pool.matchesSession(for: account.id, revision: account.modelCatalogRevision, authUserIndex: current.session.authUserIndex) else {
            throw CancellationError()
        }
        if let failure {
            if failure.kind == .verificationRequired {
                pool.markVerificationRequired(for: account.id, revision: account.modelCatalogRevision, message: failure.message)
            }
            throw UpstreamError.httpError(failure)
        }

        let models = try PlaygroundCatalogModel.parseListModels(data)
        await pool.ingestSetCookieHeaders(
            Self.extractStringHeaders(from: http), for: account.id, revision: account.modelCatalogRevision, url: Self.listModelsURL,
            authUserIndex: current.session.authUserIndex
        )
        try Task.checkCancellation()
        return models
    }

    @MainActor
    func fetchBenefitTier(for accountID: UUID, confirmingLogin: Bool = false, allowWhenStopped: Bool = false) async -> AccountTier? {
        guard (allowWhenStopped || pool.isNetworkingEnabled), pool.regionPauseMessage == nil, !Task.isCancelled else { return nil }
        let callID = UUID()
        let handle = ActiveCallHandle()
        registerActiveCall(callID, handle: handle)
        defer { unregisterActiveCall(callID) }
        let task = Task {
            await performFetchBenefitTier(
                for: accountID, callID: callID, confirmingLogin: confirmingLogin, allowWhenStopped: allowWhenStopped
            )
        }
        handle.bindCancel { task.cancel() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @MainActor
    private func performFetchBenefitTier(
        for accountID: UUID, callID: UUID, confirmingLogin: Bool, allowWhenStopped: Bool
    ) async -> AccountTier? {
        guard !Task.isCancelled, (allowWhenStopped || pool.isNetworkingEnabled), pool.regionPauseMessage == nil,
              let profile = pool.profile(for: accountID), confirmingLogin || profile.hasUsableLogin,
              !pool.isEditingCredentials(for: accountID),
              let headers = buildHeaders(from: profile.session, for: Self.benefitTierURL) else {
            return nil
        }
        let accountLabel = profile.label

        var request = URLRequest(url: Self.benefitTierURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = Data("[]".utf8)
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let entry = accountSession(for: accountID, revision: profile.modelCatalogRevision)
        let startedAt = ContinuousClock.now
        guard let (data, http) = try? await entry.multiplexer.performOneShot(request, on: entry.session, endpoint: .tier),
              !Task.isCancelled else {
            return nil
        }
        let durationMs = max(0, startedAt.duration(to: .now).wholeMilliseconds)
        let rawText = String(data: data, encoding: .utf8) ?? ""
        let failure = http.statusCode == 200 ? nil : MakerSuiteHTTPError(statusCode: http.statusCode, rawBody: rawText)
        let cleaned = rawText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^\\)\\]\\}'\\s*", with: "", options: .regularExpression)
        if currentConfig().rawCaptureEnabled {
            RawTrafficStore.shared.saveCapture(
                category: .control,
                method: "POST",
                clientPath: "/$rpc/MakerSuiteService/GetAiStudioBenefitTier",
                protocolKind: .debug,
                model: "GetAiStudioBenefitTier",
                accountLabel: accountLabel,
                stream: false,
                httpStatus: http.statusCode,
                durationMs: durationMs,
                clientRequestBody: "[]",
                upstreamRawResponse: rawText,
                clientRawResponse: cleaned,
                clientMergedResponse: cleaned,
                errorMessage: failure?.message
            )
        }
        if let failure, failure.kind == .unsupportedRegion {
            pauseForRegion(failure.message, currentCallID: callID)
            return nil
        }
        guard pool.matchesSession(for: accountID, revision: profile.modelCatalogRevision, authUserIndex: profile.session.authUserIndex) else {
            return nil
        }
        if let failure, failure.kind == .verificationRequired {
            pool.markVerificationRequired(for: accountID, revision: profile.modelCatalogRevision, message: failure.message)
        }
        let respHeaders = Self.extractStringHeaders(from: http)
        await pool.ingestSetCookieHeaders(
            respHeaders, for: accountID, revision: profile.modelCatalogRevision, url: Self.benefitTierURL,
            authUserIndex: profile.session.authUserIndex, allowWhenStopped: allowWhenStopped
        )
        guard http.statusCode == 200, !Task.isCancelled,
              pool.matchesSession(for: accountID, revision: profile.modelCatalogRevision, authUserIndex: profile.session.authUserIndex) else { return nil }
        guard let tier = AccountTier.parseBenefitTierResponse(cleaned) else {
            return nil
        }
        if confirmingLogin { pool.clearLoginRequired(for: accountID) }
        pool.updateTier(for: accountID, tier: tier)
        logger.info("Upstream", "账号[\(accountLabel)] 检测到等级：\(tier.displayName)")
        return tier
    }

    @MainActor
    func cancelActiveCallsForServiceStop() {
        cancelActiveCalls(throwing: .serviceNotRunning)
        invalidateAccountSession(for: nil, cancelInFlight: true)
    }

    @MainActor
    private func pauseForRegion(_ message: String, currentCallID: UUID) {
        guard pool.regionPauseMessage == nil else { return }
        pool.pauseUpstreamForRegion(message: message, notifyClient: false)
        cancelActiveCalls(throwing: .regionPaused(message: message), excluding: currentCallID)
    }

    private func cancelActiveCalls(throwing error: UpstreamError, excluding callID: UUID? = nil) {
        let handles: [ActiveCallHandle] = {
            callsLock.lock()
            defer { callsLock.unlock() }
            return activeCalls.compactMap { id, handle in id == callID ? nil : handle }
        }()
        for handle in handles {
            handle.cancel(with: error)
        }
    }

    private enum CandidateUnavailable: Error {
        case sessionChanged
        case ineligible(UpstreamError)

        func upstreamError(continuingOutput: Bool) -> UpstreamError {
            switch self {
            case .sessionChanged:
                return continuingOutput
                    ? .invalidWireStream("账号会话已更换，无法接续此前的生成。")
                    : .notSignedIn
            case .ineligible(let reason):
                return reason
            }
        }
    }

    @MainActor @discardableResult
    private func checkAccountAvailability(_ accountID: UUID, revision: UUID?, spec: PlaygroundModelSpec) throws -> AccountProfile {
        try Task.checkCancellation()
        guard pool.isNetworkingEnabled else { throw UpstreamError.serviceNotRunning }
        if let message = pool.regionPauseMessage {
            throw UpstreamError.regionPaused(message: message)
        }
        guard pool.matchesSession(for: accountID, revision: revision), let profile = pool.profile(for: accountID) else {
            throw CandidateUnavailable.sessionChanged
        }
        guard profile.isEnabled, profile.hasUsableLogin else {
            throw CandidateUnavailable.ineligible(.notSignedIn)
        }
        let accountPolicy = spec.policy(for: profile.id)
        guard accountPolicy.allows(tier: profile.session.accountTier) else {
            throw CandidateUnavailable.ineligible(
                .tierRequired(
                    tier: accountPolicy.minimumTier ?? spec.minimumTier ?? .pro,
                    requiresPaidPlan: accountPolicy.requiresPaidPlan
                )
            )
        }
        if let message = profile.verificationRequiredMessage {
            throw CandidateUnavailable.ineligible(.accountsRequireVerification(message: message))
        }
        if let cooldown = profile.activeCooldown(for: spec.upstreamModel) {
            let seconds = max(1, Int(ceil(cooldown.until.timeIntervalSinceNow)))
            throw CandidateUnavailable.ineligible(.allCooldown(retryAfterSeconds: seconds))
        }
        return profile
    }

    // MARK: - Multi-Account Failover & Auth Retry

    private func performStreamingWithMultiAccount(
        callID: UUID,
        geminiBody: JSONValue,
        spec: PlaygroundModelSpec,
        trace: InvocationTrace,
        capture: UpstreamCaptureCollector?,
        continuation: AsyncThrowingStream<GeminiDecodedChunk, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()
        let requestID = trace.id
        trace.inspectInput(geminiBody, notify: false)
        trace.enableQuotaTracking()
        let wire = try MakerSuiteWireEncoder.encodeRequest(geminiBody, upstreamModel: spec.upstreamModel)
        let digest = MakerSuiteWireEncoder.contentDigest(for: wire)
        let promptSample = Self.extractPromptSample(from: geminiBody)
        var outputContinuation = MakerSuiteOutputContinuation(
            totalLimit: spec.continuedOutputTokenLimit, defaultLimit: spec.defaultOutputTokenLimit, wire: wire
        )
        var responseID: String?

        let (selection, firstAccountPrechecked) = try await MainActor.run {
            try Task.checkCancellation()
            guard pool.isNetworkingEnabled else { throw UpstreamError.serviceNotRunning }
            if let message = pool.regionPauseMessage {
                throw UpstreamError.regionPaused(message: message)
            }
            let selection = pool.selectCandidates(for: spec) { account, reason in
                trace.add(.skipped, "\(account) · \(reason)")
            }
            var firstValid = false
            if case .ready(let ordered) = selection, let first = ordered.first {
                firstValid = (try? checkAccountAvailability(first.id, revision: first.modelCatalogRevision, spec: spec)) != nil
            }
            return (selection, firstValid)
        }
        let candidates: [AccountProfile]
        switch selection {
        case .noLoggedInAccounts:
            throw UpstreamError.notSignedIn
        case .tierNotSatisfied(let requiredTier, let requiresPaidPlan):
            throw UpstreamError.tierRequired(tier: requiredTier, requiresPaidPlan: requiresPaidPlan)
        case .allRequireVerification(let message):
            throw UpstreamError.accountsRequireVerification(message: message)
        case .allInCooldown(let seconds):
            throw UpstreamError.allCooldown(retryAfterSeconds: seconds)
        case .ready(let ordered):
            candidates = ordered
        }

        let settings = currentConfig()
        var retriesRemaining = settings.autoRetryEnabled ? settings.autoRetryCount : 0
        let retryInterval = Duration.milliseconds(settings.autoRetryIntervalMilliseconds)
        var lastError: Error?
        var lastUnavailable = UpstreamError.notSignedIn
        var attempt = 0

        for (index, account) in candidates.enumerated() {
            var didSelectAccount = false
            var authRefreshUsed = false
            var forceRebootstrap = false
            var hasYieldedAnyChunk = false
            var signedRevision: UUID?
            var signedProof: String?

            while true {
                let rebootstrapThisAttempt = forceRebootstrap
                forceRebootstrap = false
                var capturedUpstreamBytes = false

                do {
                    if !(index == 0 && attempt == 0 && !rebootstrapThisAttempt && firstAccountPrechecked) {
                        try await checkAccountAvailability(account.id, revision: account.modelCatalogRevision, spec: spec)
                    }
                    if !didSelectAccount {
                        didSelectAccount = true
                        trace.select(account, strategy: settings.routingStrategy)
                        logger.info("Pool", "[\(requestID)] 选中账号[\(account.label)]，候选 \(index + 1)/\(candidates.count)")
                    }
                    attempt += 1
                    let round = try await executeAttempt(
                        callID: callID,
                        account: account,
                        requestID: requestID,
                        attempt: attempt,
                        spec: spec,
                        wire: outputContinuation?.encodeRound(in: wire) ?? wire,
                        digest: digest,
                        promptSample: promptSample,
                        forceRebootstrap: rebootstrapThisAttempt,
                        signedRevision: &signedRevision,
                        signedProof: &signedProof,
                        outputContinuation: outputContinuation,
                        responseID: responseID,
                        capture: capture,
                        trace: trace,
                        hasYieldedAnyChunk: &hasYieldedAnyChunk,
                        capturedUpstreamBytes: &capturedUpstreamBytes,
                        continuation: continuation
                    )
                    if let token = try round.nextToken() {
                        try outputContinuation?.advance(with: token, usage: round.usage)
                        capture?.finishRound()
                        responseID = round.clientResponseID
                        hasYieldedAnyChunk = false
                        authRefreshUsed = false
                        if let next = outputContinuation {
                            logger.info("Upstream", "[\(requestID)] 开始第 \(next.roundNumber) 轮续写，累计输出上限 \(next.roundLimit) tokens")
                        }
                        continue
                    }
                    await MainActor.run { pool.recordOutcome(accountID: account.id, revision: account.modelCatalogRevision, success: true) }
                    return
                } catch let unavailable as CandidateUnavailable {
                    let continuingOutput = outputContinuation?.token != nil
                    let reason = unavailable.upstreamError(continuingOutput: continuingOutput)
                    trace.add(.skipped, "\(account.label) · \(reason.localizedDescription)")
                    if continuingOutput { throw reason }
                    lastUnavailable = reason
                    break
                } catch {
                    try Task.checkCancellation()
                    let reportedError = UpstreamError.classifyTransportError(error, hadOutput: hasYieldedAnyChunk) ?? error
                    switch reportedError as? UpstreamError {
                    case .regionPaused?, .serviceNotRunning?: throw reportedError
                    default: break
                    }
                    lastError = reportedError
                    trace.add(.failed, "\(account.label) · \(reportedError.localizedDescription)")

                    let failure: MakerSuiteHTTPError?
                    if case .httpError(let response)? = reportedError as? UpstreamError {
                        failure = response
                        logger.warn("Upstream", "[\(requestID)] 第 \(attempt) 次尝试收到 HTTP \(response.statusCode)，账号[\(account.label)]，原因 \(response.kind)")
                        if !capturedUpstreamBytes {
                            capture?.appendUpstreamData(Data(response.rawBody.utf8))
                        }

                        if response.kind == .dailyQuota {
                            let relevant = response.matchingDailyQuotas(for: spec.upstreamModel)
                            trace.recordDailyQuotaHit(
                                accountID: account.id,
                                accountLabel: account.label,
                                accountTier: account.session.accountTier,
                                upstreamModel: spec.upstreamModel,
                                hitRequestLimit: relevant.contains { $0.metric == .requests },
                                hitTokenLimit: relevant.contains { $0.metric == .tokens }
                            )
                        }

                        if response.kind == .verificationRequired {
                            await MainActor.run {
                                pool.markVerificationRequired(for: account.id, revision: account.modelCatalogRevision, message: response.message)
                            }
                        }
                    } else {
                        failure = nil
                        logger.warn("Upstream", "[\(requestID)] 第 \(attempt) 次尝试失败，账号[\(account.label)]：\(reportedError.localizedDescription)")
                    }

                    switch MakerSuiteRetryAction(
                        failure: failure, hasOutput: hasYieldedAnyChunk,
                        authRefreshUsed: authRefreshUsed, retriesRemaining: retriesRemaining
                    ) {
                    case .pauseRegion(let message):
                        await pauseForRegion(message, currentCallID: callID)
                        throw reportedError
                    case .rejectRequest:
                        throw reportedError
                    case .stopAfterOutput:
                        await MainActor.run { pool.recordOutcome(accountID: account.id, revision: account.modelCatalogRevision, success: false) }
                        throw reportedError
                    case .refreshSession:
                        authRefreshUsed = true
                        forceRebootstrap = true
                        trace.retry("\(account.label) · 刷新登录后重试")
                        logger.warn("Upstream", "[\(requestID)] 账号[\(account.label)] 将刷新登录态并重试")
                        continue
                    case .requireLogin:
                        await MainActor.run {
                            pool.markLoginRequired(for: account.id, revision: account.modelCatalogRevision)
                        }
                    case .retrySameAccount:
                        retriesRemaining -= 1
                        logger.info("Upstream", "[\(requestID)] 账号[\(account.label)] 将在 \(settings.autoRetryIntervalMilliseconds) 毫秒后重试")
                        try await Task.sleep(for: retryInterval)
                        trace.retry("\(account.label) · 等待 \(settings.autoRetryIntervalMilliseconds) ms 后重试")
                        continue
                    case .tryNextAccount:
                        break
                    }

                    if let failure, let cooldown = failure.modelCooldown(for: spec.upstreamModel) {
                        logger.info("Pool", "[\(requestID)] 账号[\(account.label)] 冷却范围 \(spec.upstreamModel)，恢复 \(cooldown.until.formatted())")
                        try await MainActor.run {
                            try Task.checkCancellation()
                            pool.markCooldown(
                                accountID: account.id, revision: account.modelCatalogRevision, scopeKey: spec.upstreamModel,
                                until: cooldown.until, reason: cooldown.reason
                            )
                        }
                        trace.add(.cooledDown, "\(account.label) · \(spec.upstreamModel) · \(cooldown.until.formatted()) 恢复")
                    }
                    await MainActor.run {
                        pool.recordOutcome(accountID: account.id, revision: account.modelCatalogRevision, success: false)
                    }
                    if outputContinuation?.token != nil {
                        // A continuation checkpoint belongs to the active request and account.
                        throw reportedError
                    }
                    if index + 1 < candidates.count {
                        logger.warn("Pool", "[\(requestID)] 账号[\(account.label)] 请求失败，正在切换下一个账号")
                    }
                    break
                }
            }
        }

        throw lastError ?? lastUnavailable
    }

    private func executeAttempt(
        callID: UUID,
        account: AccountProfile,
        requestID: String,
        attempt: Int,
        spec: PlaygroundModelSpec,
        wire originalWire: [JSONValue],
        digest: String,
        promptSample: String,
        forceRebootstrap: Bool,
        signedRevision: inout UUID?,
        signedProof: inout String?,
        outputContinuation: MakerSuiteOutputContinuation?,
        responseID: String?,
        capture: UpstreamCaptureCollector?,
        trace: InvocationTrace,
        hasYieldedAnyChunk: inout Bool,
        capturedUpstreamBytes: inout Bool,
        continuation: AsyncThrowingStream<GeminiDecodedChunk, Error>.Continuation
    ) async throws -> MakerSuiteOutputContinuation.Round {
        let model = spec.upstreamModel
        let accountID = account.id
        let accountLabel = account.label
        let isContinuationRound = outputContinuation?.token != nil
        let proof: String
        let sessionSnapshot: StoredSession
        if let existingProof = signedProof, isContinuationRound, !forceRebootstrap {
            sessionSnapshot = try await checkAccountAvailability(accountID, revision: account.modelCatalogRevision, spec: spec).session
            proof = existingProof
        } else {
            logger.debug("Session", "[\(requestID)] 为第 \(attempt) 次尝试签名，账号[\(accountLabel)]")
            let signingStarted = ContinuousClock.now
            let signed = try await signRequest(
                callID: callID, accountID: accountID, accountRevision: account.modelCatalogRevision, spec: spec, digest: digest,
                promptSample: promptSample, requestID: requestID,
                refreshSession: forceRebootstrap, previousRevision: signedRevision
            )
            trace.signed(in: signingStarted.duration(to: .now).wholeMilliseconds)
            proof = signed.proof
            sessionSnapshot = signed.session
            signedRevision = signed.revision
            signedProof = proof
        }
        var wire = originalWire
        wire[MakerSuiteWireEncoder.RequestSlot.proof] = .string(proof)

        guard let headers = buildHeaders(from: sessionSnapshot) else {
            throw CandidateUnavailable.ineligible(.notSignedIn)
        }

        let encodedBody = try JSONValue.array(wire).encodedData()
        let thinkingWireSummary: String
        if wire.count > MakerSuiteWireEncoder.RequestSlot.config,
           case .array(let genArr) = wire[MakerSuiteWireEncoder.RequestSlot.config],
           genArr.count > MakerSuiteWireEncoder.ConfigSlot.thinking {
            thinkingWireSummary = genArr[MakerSuiteWireEncoder.ConfigSlot.thinking].encodedString()
        } else {
            thinkingWireSummary = "nil"
        }
        logger.debug(
            "Upstream",
            "[\(requestID)] 发起第 \(attempt) 次上游请求 account=[\(accountLabel)] model=\(wire[MakerSuiteWireEncoder.RequestSlot.model].stringifiedScalar) thinkingWire=\(thinkingWireSummary) proofLen=\(proof.count) sampleLen=\(promptSample.count)"
        )

        var request = URLRequest(url: Self.generateURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 1_800
        request.httpBody = encodedBody
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let decoder = WireStreamDecoder()
        var round = MakerSuiteOutputContinuation.Round(outputContinuation, responseID: responseID)
        if let outputContinuation, isContinuationRound {
            trace.continued(round: outputContinuation.roundNumber, limit: outputContinuation.roundLimit)
        }
        if let capture {
            capture.beginAttempt()
            var redactedWire = wire
            redactedWire[MakerSuiteWireEncoder.RequestSlot.proof] = .string("<waa_proof len=\(proof.count)>")
            if redactedWire.count > MakerSuiteWireEncoder.RequestSlot.checkpoint {
                redactedWire[MakerSuiteWireEncoder.RequestSlot.checkpoint] = .string("<continuation_token>")
            }
            capture.setWireBody(JSONValue.array(redactedWire).encodedString())
        }
        let accountTier = account.session.accountTier
        let byteStream = try await openRawStreamingRequest(request, for: accountID, revision: account.modelCatalogRevision, spec: spec, requestID: requestID) { statusCode, headerFields in
            if (200..<300).contains(statusCode), !isContinuationRound {
                trace.recordUpstreamCallAccepted(
                    accountID: accountID,
                    accountLabel: accountLabel,
                    accountTier: accountTier,
                    upstreamModel: model
                )
            }
            guard !headerFields.isEmpty else { return }
            Task { @MainActor in
                await self.pool.ingestSetCookieHeaders(
                    headerFields, for: accountID, revision: account.modelCatalogRevision, url: Self.generateURL
                )
            }
        }
        var emittedChunks = 0
        var thoughtParts = 0
        var textParts = 0
        var lastUsage: GeminiUsageMetadata?

        for try await dataChunk in byteStream {
            try Task.checkCancellation()
            capturedUpstreamBytes = true
            capture?.appendUpstreamData(dataChunk)
            let decodedChunks: [GeminiDecodedChunk]
            do {
                decodedChunks = try decoder.feed(dataChunk)
            } catch WireStreamDecoder.DecodeError.upstreamStatus(let failure) {
                throw UpstreamError.httpError(failure)
            }
            for decoded in decodedChunks {
                guard let chunk = try round.process(decoded) else { continue }
                trace.observe(chunk)
                if emittedChunks == 0 {
                    logger.debug("Upstream", "[\(requestID)] 收到首个上游响应块，账号[\(accountLabel)]")
                }
                emittedChunks += 1
                hasYieldedAnyChunk = true
                for part in chunk.parts {
                    if part.thought { thoughtParts += 1 }
                    else if part.text != nil { textParts += 1 }
                }
                if let u = chunk.usageMetadata {
                    var merged = lastUsage ?? GeminiUsageMetadata()
                    merged.promptTokenCount = max(merged.promptTokenCount, u.promptTokenCount)
                    merged.candidatesTokenCount = max(merged.candidatesTokenCount, u.candidatesTokenCount)
                    merged.thoughtsTokenCount = max(merged.thoughtsTokenCount, u.thoughtsTokenCount)
                    merged.cachedContentTokenCount = max(merged.cachedContentTokenCount, u.cachedContentTokenCount)
                    merged.totalTokenCount = max(merged.totalTokenCount, u.totalTokenCount)
                    lastUsage = merged
                }
                continuation.yield(chunk)
            }
            if let trailingFailure = decoder.takePendingUpstreamStatus() {
                throw UpstreamError.httpError(trailingFailure)
            }
        }
        try Task.checkCancellation()
        do {
            try decoder.finish()
        } catch WireStreamDecoder.DecodeError.upstreamStatus(let failure) {
            throw UpstreamError.httpError(failure)
        }
        if let finish = round.finalChunk() {
            trace.observe(finish)
            hasYieldedAnyChunk = true
            continuation.yield(finish)
        }
        let usageLog = lastUsage.map { "in=\($0.promptTokenCount) out=\($0.candidatesTokenCount) thoughts=\($0.thoughtsTokenCount) total=\($0.totalTokenCount)" } ?? "none"
        logger.debug("Upstream", "[\(requestID)] 流式结束 account=[\(accountLabel)] chunks=\(emittedChunks) thoughtParts=\(thoughtParts) textParts=\(textParts) usage=[\(usageLog)]")
        return round
    }

    @MainActor
    private func signRequest(
        callID: UUID, accountID: UUID, accountRevision: UUID?, spec: PlaygroundModelSpec, digest: String, promptSample: String, requestID: String,
        refreshSession: Bool, previousRevision: UUID?
    ) async throws -> (proof: String, session: StoredSession, revision: UUID?) {
        try checkAccountAvailability(accountID, revision: accountRevision, spec: spec)
        do {
            let signer = try await pool.acquireSigningPage(for: accountID)
            defer { pool.releaseSigningPage(signer) }
            try checkAccountAvailability(accountID, revision: accountRevision, spec: spec)
            return try await signer.signDigest(
                digest, promptSample: promptSample, refreshSession: refreshSession, previousRevision: previousRevision, requestID: requestID
            )
        } catch AccountSignerInstance.SignerError.serviceNotRunning {
            // A credential edit disables one signer while the service remains available.
            try checkAccountAvailability(accountID, revision: accountRevision, spec: spec)
            throw UpstreamError.serviceNotRunning
        } catch AccountSignerInstance.SignerError.notLoggedIn {
            try checkAccountAvailability(accountID, revision: accountRevision, spec: spec)
            throw CandidateUnavailable.ineligible(.notSignedIn)
        } catch AccountSignerInstance.SignerError.authRequired(let message) {
            try checkAccountAvailability(accountID, revision: accountRevision, spec: spec)
            throw UpstreamError.httpError(MakerSuiteHTTPError(statusCode: 401, rawBody: message))
        } catch AccountSignerInstance.SignerError.verificationRequired(let message) {
            pool.markVerificationRequired(for: accountID, revision: accountRevision, message: message)
            throw CandidateUnavailable.ineligible(.accountsRequireVerification(message: message))
        } catch AccountSignerInstance.SignerError.regionUnsupported(let message) {
            pauseForRegion(message, currentCallID: callID)
            throw UpstreamError.regionPaused(message: message)
        } catch is CancellationError {
            try checkAccountAvailability(accountID, revision: accountRevision, spec: spec)
            throw AccountSignerInstance.SignerError.bootstrapping("页面签名准备已中断。")
        }
    }

    private static func extractPromptSample(from geminiBody: JSONValue) -> String {
        guard case .object(let root) = geminiBody,
              let contents = root["contents"]?.arrayValue else { return "" }
        for content in contents.reversed() {
            guard case .object(let turn) = content else { continue }
            let role = (turn["role"]?.stringValue ?? "user").lowercased()
            guard role == "user", let parts = turn["parts"]?.arrayValue else { continue }
            for part in parts.reversed() {
                if let text = part["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return String(text.prefix(256))
                }
            }
        }
        return ""
    }

    // MARK: - Headers & SAPISIDHASH

    private func buildHeaders(from session: StoredSession, for url: URL = MakerSuiteClient.generateURL) -> [String: String]? {
        let cookies = session.effectiveCookies(for: url, fallbackHost: "alkalimakersuite-pa.clients6.google.com")
        guard let sapisid = StoredSession.sapisidValues(in: cookies) else { return nil }
        let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        var headers: [String: String] = [:]
        for (k, v) in session.templateHeaders {
            let lk = k.lowercased()
            if lk == "host" || lk == "content-length" || lk == "authorization" || lk == "cookie" {
                continue
            }
            headers[lk] = v
        }

        headers["content-type"] = "application/json+protobuf"
        headers["accept"] = headers["accept"] ?? "*/*"
        headers["accept-language"] = headers["accept-language"] ?? Self.defaultAcceptLanguage
        headers["sec-fetch-dest"] = headers["sec-fetch-dest"] ?? "empty"
        headers["sec-fetch-mode"] = headers["sec-fetch-mode"] ?? "cors"
        headers["sec-fetch-site"] = headers["sec-fetch-site"] ?? "same-site"
        headers["x-user-agent"] = headers["x-user-agent"] ?? "grpc-web-javascript/0.1"
        headers["x-goog-api-key"] = !session.apiKey.isEmpty
            ? session.apiKey
            : (headers["x-goog-api-key"] ?? PlaygroundHookScript.defaultAPIKey)
        headers["x-goog-authuser"] = !session.authUserIndex.isEmpty
            ? session.authUserIndex
            : (headers["x-goog-authuser"] ?? "0")
        if headers["x-aistudio-g1-tier"]?.uppercased() == "TIER0" {
            headers.removeValue(forKey: "x-aistudio-g1-tier")
        }
        if let tierHeader = session.accountTier.headerValue, headers["x-aistudio-g1-tier"] == nil {
            headers["x-aistudio-g1-tier"] = tierHeader
        }
        headers["authorization"] = Self.computeSAPISIDAuthorization(sapisid)
        headers["cookie"] = cookieHeader
        headers["origin"] = Self.origin
        headers["referer"] = "\(Self.origin)/"
        headers["user-agent"] = AccountSignerInstance.safariUserAgent
        return headers
    }

    nonisolated static var defaultAcceptLanguage: String {
        let primary = Locale.preferredLanguages.first ?? "en-US"
        let lang = primary.split(separator: "-").first.map(String.init) ?? "en"
        if primary.lowercased() == lang.lowercased() {
            return primary
        }
        return "\(primary),\(lang);q=0.9"
    }

    nonisolated static func computeSAPISIDAuthorization(_ values: (sapisid: String, sapisid1p: String, sapisid3p: String)) -> String {
        let ts = Int64(Date().timeIntervalSince1970)
        func hash(_ val: String) -> String {
            let input = "\(ts) \(val) \(Self.origin)"
            let digest = Insecure.SHA1.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        return [
            "SAPISIDHASH \(ts)_\(hash(values.sapisid))",
            "SAPISID1PHASH \(ts)_\(hash(values.sapisid1p))",
            "SAPISID3PHASH \(ts)_\(hash(values.sapisid3p))"
        ].joined(separator: " ")
    }

    static func extractStringHeaders(from http: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                out[ks] = vs
            }
        }
        return out
    }

    // MARK: - Per-Account Multiplexed Ephemeral URLSession Bridge

    @MainActor
    private func accountSession(for accountID: UUID, revision: UUID?) -> AccountURLSessionEntry {
        if let existing = accountSessions[accountID] {
            if existing.revision == revision {
                return existing
            }
            existing.session.finishTasksAndInvalidate()
            accountSessions.removeValue(forKey: accountID)
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 1_800
        config.timeoutIntervalForResource = 1_800
        let multiplexer = AccountSessionMultiplexer(accountID: accountID)
        let session = URLSession(configuration: config, delegate: multiplexer, delegateQueue: nil)
        let created = AccountURLSessionEntry(revision: revision, session: session, multiplexer: multiplexer)
        accountSessions[accountID] = created
        return created
    }

    @MainActor
    private func invalidateAccountSession(for accountID: UUID?, cancelInFlight: Bool) {
        h2Transport.invalidate(accountID: accountID, cancelInFlight: cancelInFlight)
        if let accountID {
            guard let removed = accountSessions.removeValue(forKey: accountID) else { return }
            if cancelInFlight {
                removed.session.invalidateAndCancel()
            } else {
                removed.session.finishTasksAndInvalidate()
            }
            return
        }
        let all = accountSessions.values
        accountSessions.removeAll()
        for entry in all {
            if cancelInFlight {
                entry.session.invalidateAndCancel()
            } else {
                entry.session.finishTasksAndInvalidate()
            }
        }
    }

    @MainActor
    private func openRawStreamingRequest(
        _ request: URLRequest,
        for accountID: UUID,
        revision: UUID?,
        spec: PlaygroundModelSpec,
        requestID: String,
        onResponseHeaders: @escaping @Sendable (Int, [String: String]) -> Void
    ) throws -> AsyncThrowingStream<Data, Error> {
        try checkAccountAvailability(accountID, revision: revision, spec: spec)
        let entry = accountSession(for: accountID, revision: revision)
        let session = entry.session
        let multiplexer = entry.multiplexer
        if let h2Stream = h2Transport.openStreamIfEligible(
            request,
            for: accountID,
            revision: revision,
            requestID: requestID,
            onResponseHeaders: onResponseHeaders,
            fallback: { multiplexer.openStream(request, on: session, requestID: requestID, onResponseHeaders: onResponseHeaders) }
        ) {
            return h2Stream
        }
        return multiplexer.openStream(request, on: session, requestID: requestID, onResponseHeaders: onResponseHeaders)
    }
}

private final class AccountSessionMultiplexer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private enum TaskMode {
        case stream(
            continuation: AsyncThrowingStream<Data, Error>.Continuation,
            onResponseHeaders: @Sendable (Int, [String: String]) -> Void
        )
        case oneShot(continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>)
    }

    private struct TaskState {
        let mode: TaskMode
        let endpoint: UpstreamDiagnostics.Endpoint
        let diagnostics: UpstreamDiagnostics
        let started = ContinuousClock.now
        var statusCode = 200
        var response: HTTPURLResponse?
        var buffer = Data()
        var metrics: UpstreamTimings?
    }

    private let accountID: UUID

    init(accountID: UUID) {
        self.accountID = accountID
        super.init()
    }

    private let lock = NSLock()
    private var tasks: [Int: TaskState] = [:]

    func openStream(
        _ request: URLRequest,
        on session: URLSession,
        requestID: String,
        onResponseHeaders: @escaping @Sendable (Int, [String: String]) -> Void
    ) -> AsyncThrowingStream<Data, Error> {
        return AsyncThrowingStream { continuation in
            let task = session.dataTask(with: request)
            let taskID = task.taskIdentifier
            lock.lock()
            tasks[taskID] = TaskState(
                mode: .stream(continuation: continuation, onResponseHeaders: onResponseHeaders),
                endpoint: .generate,
                diagnostics: UpstreamDiagnostics(accountID: accountID, requestID: requestID)
            )
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.cancelStreamTask(taskID)
                task.cancel()
            }
            task.resume()
        }
    }

    func performOneShot(
        _ request: URLRequest, on session: URLSession, endpoint: UpstreamDiagnostics.Endpoint
    ) async throws -> (Data, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                tasks[taskID] = TaskState(
                    mode: .oneShot(continuation: continuation), endpoint: endpoint,
                    diagnostics: UpstreamDiagnostics(accountID: accountID)
                )
                lock.unlock()
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func cancelStreamTask(_ taskID: Int) {
        lock.lock()
        let removed = tasks.removeValue(forKey: taskID)
        lock.unlock()
        if case .stream(let continuation, _) = removed?.mode {
            continuation.finish()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        var headerCallback: (@Sendable (Int, [String: String]) -> Void)?
        let code = http?.statusCode ?? 200
        lock.lock()
        if var state = tasks[dataTask.taskIdentifier] {
            state.statusCode = code
            state.response = http
            tasks[dataTask.taskIdentifier] = state
            if case .stream(_, let onHeaders) = state.mode, http != nil {
                headerCallback = onHeaders
            }
        }
        lock.unlock()
        if let http, let headerCallback {
            headerCallback(code, MakerSuiteClient.extractStringHeaders(from: http))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var streamYield: AsyncThrowingStream<Data, Error>.Continuation?
        lock.lock()
        if var state = tasks[dataTask.taskIdentifier] {
            switch state.mode {
            case .stream(let continuation, _):
                if state.statusCode >= 200 && state.statusCode < 300 {
                    streamYield = continuation
                } else if state.buffer.count < 256 * 1024 {
                    state.buffer.append(data)
                    tasks[dataTask.taskIdentifier] = state
                }
            case .oneShot:
                if state.buffer.count < 16 * 1024 * 1024 {
                    state.buffer.append(data)
                    tasks[dataTask.taskIdentifier] = state
                }
            }
        }
        lock.unlock()
        streamYield?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let timings = UpstreamTimings(metrics)
        lock.lock()
        if var state = tasks[task.taskIdentifier] {
            state.metrics = timings
            tasks[task.taskIdentifier] = state
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let state = tasks.removeValue(forKey: task.taskIdentifier) else {
            lock.unlock()
            return
        }
        lock.unlock()

        if let error {
            state.diagnostics.logFailure(error, endpoint: state.endpoint, metrics: state.metrics, started: state.started)
        }

        switch state.mode {
        case .stream(let continuation, _):
            if let error {
                continuation.finish(throwing: error)
                return
            }
            if state.statusCode < 200 || state.statusCode >= 300 {
                let rawText = String(data: state.buffer, encoding: .utf8) ?? ""
                let failure = MakerSuiteHTTPError(statusCode: state.statusCode, rawBody: rawText)
                continuation.finish(throwing: MakerSuiteClient.UpstreamError.httpError(failure))
                return
            }
            continuation.finish()
        case .oneShot(let continuation):
            if let error {
                continuation.resume(throwing: error)
                return
            }
            guard let http = state.response else {
                continuation.resume(throwing: URLError(.badServerResponse))
                return
            }
            continuation.resume(returning: (state.buffer, http))
        }
    }
}
