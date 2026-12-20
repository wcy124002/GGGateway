import Combine
import Foundation
import Network
import Security

enum AsyncChannelReceive<Element: Sendable>: Sendable {
    case element(Element)
    case closed
    case timedOut
}

/// Single-lock async queue where buffer, close state, and active waiter share one lock,
/// so concurrent push() and deadline timeout/cancellation can never drop an element.
final class AsyncBufferedChannel<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [Element] = []
    private var isClosed = false
    private var nextWaiterID: UInt64 = 0
    private var waiter: (id: UInt64, continuation: CheckedContinuation<AsyncChannelReceive<Element>, Error>)?

    func push(_ element: Element) {
        let cont: CheckedContinuation<AsyncChannelReceive<Element>, Error>? = lock.withLock {
            guard !isClosed else { return nil }
            if let current = waiter {
                waiter = nil
                return current.continuation
            }
            buffer.append(element)
            return nil
        }
        cont?.resume(returning: .element(element))
    }

    func close() {
        let cont: CheckedContinuation<AsyncChannelReceive<Element>, Error>? = lock.withLock {
            isClosed = true
            let current = waiter
            waiter = nil
            return current?.continuation
        }
        cont?.resume(returning: .closed)
    }

    private func finishWaiter(id: UInt64, result: Result<AsyncChannelReceive<Element>, Error>) {
        let cont: CheckedContinuation<AsyncChannelReceive<Element>, Error>? = lock.withLock {
            guard let current = waiter, current.id == id else { return nil }
            waiter = nil
            return current.continuation
        }
        cont?.resume(with: result)
    }

    func receive(deadline: ContinuousClock.Instant?) async throws -> AsyncChannelReceive<Element> {
        try Task.checkCancellation()
        let (immediate, waiterID) = lock.withLock { () -> (AsyncChannelReceive<Element>?, UInt64) in
            if !buffer.isEmpty {
                return (.element(buffer.removeFirst()), 0)
            }
            if isClosed {
                return (.closed, 0)
            }
            nextWaiterID &+= 1
            return (nil, nextWaiterID)
        }
        if let immediate { return immediate }

        let timer: Task<Void, Never>? = if let deadline {
            Task.detached { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                self?.finishWaiter(id: waiterID, result: .success(.timedOut))
            }
        } else {
            nil
        }
        defer { timer?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediateResult: Result<AsyncChannelReceive<Element>, Error>? = lock.withLock {
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    if !buffer.isEmpty {
                        return .success(.element(buffer.removeFirst()))
                    }
                    if isClosed {
                        return .success(.closed)
                    }
                    if let deadline, ContinuousClock.now >= deadline {
                        return .success(.timedOut)
                    }
                    waiter = (waiterID, continuation)
                    return nil
                }
                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            finishWaiter(id: waiterID, result: .failure(CancellationError()))
        }
    }
}

private final class ClientDisconnectWatch: @unchecked Sendable {
    @TaskLocal static var current: ClientDisconnectWatch?

    private let lock = NSLock()
    private var armed = false
    private var peerClosed = false

    func arm(cancelling connection: NWConnection) throws {
        let shouldCancel = lock.withLock { () -> Bool in
            armed = true
            return peerClosed
        }
        if shouldCancel {
            connection.cancel()
            throw CancellationError()
        }
    }

    func disarm() {
        lock.withLock { armed = false }
    }

    func markPeerClosed() -> Bool {
        lock.withLock {
            peerClosed = true
            return armed
        }
    }
}

@MainActor
final class LocalHTTPServer: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    @Published private(set) var boundPort: UInt16 = 18080
    @Published private(set) var lanAddress: String?
    @Published private(set) var lastError: String?
    @Published private(set) var liveInvocations: [RequestRecord] = []
    @Published private(set) var startedAt: Date?
    var activeRequestCount: Int { invocationTraces.count }

    let invocations: InvocationStore
    private var invocationTraces: [String: InvocationTrace] = [:]

    private var ipv4Listener: NWListener?
    private var ipv6Listener: NWListener?
    private var pathMonitor: NWPathMonitor?
    private var listenerID: UUID?
    private var connections: [UUID: (connection: NWConnection, task: Task<Void, Never>)] = [:]
    private let queue = DispatchQueue(label: "com.gggateway.app.localhttp", qos: .userInitiated)
    private let logger = DiagnosticLogger.shared
    private var config: ProxyConfig
    private let upstream: MakerSuiteClient
    private let pool: WebViewSignerPool
    private var catalogObserver: AnyCancellable?
    private var catalogTask: Task<Void, Never>?
    private var requestedCatalogs: Set<CatalogAccount> = []
    private var pendingCatalogs: Set<CatalogAccount> = []
    @Published private var cachedCatalogs: [UUID: CachedCatalog] = [:]
    private static let modelCacheKey = "GGGateway.accountModelCatalogs"

    nonisolated static let tunnelOriginHeader = "x-gg-tunnel-origin"
    nonisolated let tunnelOriginToken: String
    private nonisolated let sseKeepaliveInterval: Duration
    private nonisolated let ssePreHeaderKeepalive: Duration

    private struct CatalogAccount: Hashable, Sendable {
        let id: UUID
        let revision: UUID?
        let authUserIndex: String

        init(_ account: AccountProfile) {
            id = account.id
            revision = account.modelCatalogRevision
            authUserIndex = account.session.authUserIndex
        }
    }

    private struct CachedCatalog: Codable {
        let revision: UUID?
        let authUserIndex: String?
        let models: [PlaygroundCatalogModel]

        func matches(_ account: CatalogAccount) -> Bool {
            revision == account.revision && (authUserIndex ?? "0") == account.authUserIndex
        }
    }

    init(
        config: ProxyConfig,
        pool: WebViewSignerPool,
        upstream: MakerSuiteClient,
        invocations: InvocationStore,
        sseKeepaliveInterval: Duration = .seconds(25),
        ssePreHeaderKeepalive: Duration = .seconds(100)
    ) {
        var tokenBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes)
        self.tunnelOriginToken = tokenBytes.map { String(format: "%02x", $0) }.joined()
        self.sseKeepaliveInterval = sseKeepaliveInterval
        self.ssePreHeaderKeepalive = ssePreHeaderKeepalive
        self.invocations = invocations
        self.config = config
        self.pool = pool
        self.upstream = upstream
        self.boundPort = config.port
        if let data = UserDefaults.standard.data(forKey: Self.modelCacheKey) {
            cachedCatalogs = (try? JSONDecoder().decode([UUID: CachedCatalog].self, from: data)) ?? [:]
        }
        catalogObserver = pool.$poolState
            .map { state in
                guard state.regionPauseMessage == nil else { return Set<CatalogAccount>() }
                return Set(state.accounts.filter { $0.isEnabled && $0.hasUsableLogin }.map(CatalogAccount.init))
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleCatalogRefresh() }
        syncLANAddressMonitor()
    }

    func refreshLANAddress() {
        lanAddress = config.allowLANAccess ? LocalBrowserAccess.preferredLANIPv4() : nil
    }

    private func syncLANAddressMonitor() {
        guard config.allowLANAccess else {
            pathMonitor?.cancel()
            pathMonitor = nil
            lanAddress = nil
            return
        }
        lanAddress = LocalBrowserAccess.preferredLANIPv4()
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                self?.refreshLANAddress()
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    func updateConfig(_ newConfig: ProxyConfig, restartIfRunning: Bool = true) {
        let oldEffectiveLAN = effectiveAllowLANAccess
        let newEffectiveLAN = newConfig.allowLANAccess && !LocalAPIKey.normalized(newConfig.localAPIKey).isEmpty
        let needsRestart = newConfig.port != config.port
            || newConfig.bindIPv6Loopback != config.bindIPv6Loopback
            || newEffectiveLAN != oldEffectiveLAN
        self.config = newConfig
        syncLANAddressMonitor()
        if !isRunning, !isStarting, boundPort != newConfig.port {
            boundPort = newConfig.port
        }
        if restartIfRunning && (isRunning || isStarting) && needsRestart {
            start()
        }
    }

    func start() {
        stop()
        lastError = nil
        refreshLANAddress()
        let portValue = config.port
        guard let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            lastError = "无效端口号: \(portValue)"
            return
        }

        let effectiveAllowLAN = effectiveAllowLANAccess
        let bindLabel = effectiveAllowLAN ? "0.0.0.0" : "127.0.0.1"
        let id = UUID()
        do {
            let params4 = NWParameters.tcp
            params4.allowLocalEndpointReuse = true
            params4.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(effectiveAllowLAN ? .any : .loopback),
                port: nwPort
            )

            let listener4 = try NWListener(using: params4)
            listenerID = id
            listener4.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.listenerID == id else { return }
                    switch state {
                    case .ready:
                        self.boundPort = portValue
                        self.lastError = nil
                        self.pool.setNetworkingEnabled(true)
                        if self.pool.regionPauseMessage == nil {
                            self.logger.info("Models", "正在加载账号模型目录")
                        } else {
                            self.logger.warn("Models", "当前处于地区暂停状态，暂不预热账号或加载模型目录")
                        }
                        self.scheduleCatalogRefresh()
                    case .failed(let err):
                        self.stop()
                        self.lastError = "监听 \(bindLabel):\(portValue) 失败：\(err.localizedDescription)"
                        self.logger.error("HTTP", self.lastError ?? "监听失败")
                    case .cancelled:
                        self.stop()
                    default:
                        break
                    }
                }
            }
            listener4.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection, listenerID: id, port: portValue)
                }
            }
            self.ipv4Listener = listener4
            isStarting = true
            listener4.start(queue: queue)
        } catch {
            lastError = "无法启动 \(bindLabel):\(portValue)：\(error.localizedDescription)"
            logger.error("HTTP", lastError ?? "")
            return
        }

        if config.bindIPv6Loopback {
            do {
                let params6 = NWParameters.tcp
                params6.allowLocalEndpointReuse = true
                params6.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv6(.loopback), port: nwPort)
                let listener6 = try NWListener(using: params6)
                listener6.stateUpdateHandler = { [weak self] state in
                    if case .failed(let err) = state {
                        self?.logger.warn("HTTP", "IPv6 [::1]:\(portValue) 伴随监听失败（不影响 127.0.0.1）：\(err.localizedDescription)")
                    }
                }
                listener6.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection, listenerID: id, port: portValue)
                }
                }
                listener6.start(queue: queue)
                self.ipv6Listener = listener6
            } catch {
                logger.warn("HTTP", "IPv6 [::1] 监听未开启：\(error.localizedDescription)")
            }
        }
    }

    func stop() {
        let hadListener = listenerID != nil
        listenerID = nil
        isRunning = false
        isStarting = false
        for connection in connections.values {
            connection.task.cancel()
            connection.connection.cancel()
        }
        connections.removeAll()
        catalogTask?.cancel()
        catalogTask = nil
        pendingCatalogs.removeAll()
        requestedCatalogs.removeAll()
        upstream.cancelActiveCallsForServiceStop()
        pool.setNetworkingEnabled(false)
        ipv4Listener?.cancel()
        ipv4Listener = nil
        ipv6Listener?.cancel()
        ipv6Listener = nil
        startedAt = nil
        if boundPort != config.port { boundPort = config.port }
        if hadListener {
            logger.info("HTTP", "本地 HTTP 服务已停止")
        }
    }

    // MARK: - Model Catalog

    private var catalogAccounts: [AccountProfile] {
        pool.accounts.filter { $0.isEnabled && $0.hasUsableLogin && !pool.isEditingCredentials(for: $0.id) }
    }

    var modelCatalog: (entries: [PlaygroundCatalogEntry], usesDefaults: Bool) {
        guard isRunning else { return ([], false) }
        let entries = discoveredModels()
        if !entries.isEmpty { return (entries, false) }
        return (defaultCatalogEntries(for: catalogAccounts), true)
    }

    var quotaCatalogSnapshot: (entries: [PlaygroundCatalogEntry], usesDefaults: Bool, accountModels: [UUID: [PlaygroundCatalogModel]]) {
        var accountModels: [UUID: [PlaygroundCatalogModel]] = [:]
        var merged: [String: PlaygroundCatalogEntry] = [:]
        for account in pool.accounts where account.session.hasSAPISID {
            guard let cache = cachedCatalogs[account.id], cache.matches(CatalogAccount(account)) else { continue }
            let filtered = cache.models.filter { !PlaygroundModelCatalog.isExcludedAlias($0.upstreamModel) }
            accountModels[account.id] = filtered
            if account.isEnabled && account.hasUsableLogin && !pool.isEditingCredentials(for: account.id) {
                for model in filtered {
                    merged[model.id, default: PlaygroundCatalogEntry(model: model)]
                        .add(model, accountID: account.id, tier: account.session.accountTier)
                }
            }
        }
        if !merged.isEmpty {
            return (merged.values.sorted { $0.id < $1.id }, false, accountModels)
        }
        return (defaultCatalogEntries(for: catalogAccounts), true, accountModels)
    }

    private func defaultCatalogEntries(for accounts: [AccountProfile]) -> [PlaygroundCatalogEntry] {
        PlaygroundModelCatalog.listDisplayModels(for: .unknown).compactMap { name in
            PlaygroundModelCatalog.resolve(name).map { spec in
                let modes: Set<Int>
                let requiresPaidPlan: Bool
                if accounts.isEmpty {
                    modes = []
                    requiresPaidPlan = false
                } else {
                    switch spec.upstreamModel {
                    case "gemini-4-neon":
                        modes = [3]
                        requiresPaidPlan = true
                    case "gemini-3.1-pro-preview":
                        modes = [3]
                        requiresPaidPlan = false
                    case "gemini-4-carbon":
                        modes = [4]
                        requiresPaidPlan = true
                    default:
                        modes = []
                        requiresPaidPlan = false
                    }
                }
                let model = PlaygroundCatalogModel(
                    upstreamModel: spec.upstreamModel, displayName: name,
                    outputTokenLimit: spec.defaultOutputTokenLimit, continuedOutputTokenLimit: spec.continuedOutputTokenLimit,
                    accessModes: modes, thinkingLevels: spec.supportedThinkingLevels, requiresPaidPlan: requiresPaidPlan
                )
                var entry = PlaygroundCatalogEntry(model: model)
                for account in accounts {
                    entry.add(model, accountID: account.id, tier: account.session.accountTier)
                }
                return entry
            }
        }
    }

    func refreshModelCatalog(for id: UUID) async {
        guard let account = pool.profile(for: id), account.session.hasSAPISID, !pool.isEditingCredentials(for: id) else { return }
        if !account.isEnabled || account.loginRequired == true {
            _ = await upstream.fetchBenefitTier(for: id, confirmingLogin: account.loginRequired == true)
            guard let current = pool.profile(for: id), current.isEnabled, current.hasUsableLogin else { return }
        }
        requestedCatalogs.remove(CatalogAccount(account))
        scheduleCatalogRefresh()
        await catalogTask?.value
    }

    private func enqueueCatalogAccounts() {
        let current = pool.regionPauseMessage == nil ? Set(catalogAccounts.map(CatalogAccount.init)) : []
        requestedCatalogs.formIntersection(current)
        pendingCatalogs.formIntersection(current)
        pendingCatalogs.formUnion(current.subtracting(requestedCatalogs))
        requestedCatalogs.formUnion(current)

        let currentAccounts = Dictionary(uniqueKeysWithValues: pool.accounts.map { ($0.id, CatalogAccount($0)) })
        let validCatalogs = cachedCatalogs.filter { id, cache in
            currentAccounts[id].map { cache.matches($0) } ?? false
        }
        if validCatalogs.count != cachedCatalogs.count {
            cachedCatalogs = validCatalogs
            saveModelCatalogCache()
        }
    }

    private func scheduleCatalogRefresh() {
        guard let id = listenerID, pool.isNetworkingEnabled else { return }
        enqueueCatalogAccounts()
        guard catalogTask == nil, isStarting || !pendingCatalogs.isEmpty else { return }
        catalogTask = Task { [weak self] in
            guard let self else { return }
            await self.loadModelCatalogs(listener: id)
        }
    }

    private func loadModelCatalogs(listener id: UUID) async {
        while listenerID == id && !Task.isCancelled {
            enqueueCatalogAccounts()
            let batch = catalogAccounts.filter { pendingCatalogs.contains(CatalogAccount($0)) }.prefix(2)
            if batch.isEmpty { break }
            pendingCatalogs.subtract(batch.map(CatalogAccount.init))
            await withTaskGroup(of: Void.self) { group in
                for account in batch {
                    group.addTask { [weak self] in
                        guard let self else { return }
                        await self.loadModelCatalog(for: account, listener: id)
                    }
                }
            }
        }
        guard listenerID == id, !Task.isCancelled else { return }
        catalogTask = nil
        if isStarting {
            let models = discoveredModels()
            if models.isEmpty {
                logger.warn("Models", "没有可用的账号模型目录，使用内置模型列表")
            } else {
                let availableCount = models.filter { $0.requiredTier == nil }.count
                logger.info("Models", "账号模型目录已就绪，共 \(models.count) 个模型，\(availableCount) 个满足账号等级要求")
            }
            startedAt = Date()
            isRunning = true
            isStarting = false
            if effectiveAllowLANAccess {
                let lanHint = lanAddress.map { " · 局域网 http://\($0):\(boundPort)" } ?? "（已开启局域网访问）"
                logger.info("HTTP", "本地服务已启动：http://127.0.0.1:\(boundPort)\(lanHint)")
            } else {
                logger.info("HTTP", "本地服务已启动：http://127.0.0.1:\(boundPort)")
            }
        }
    }

    private func loadModelCatalog(for account: AccountProfile, listener id: UUID) async {
        let target = CatalogAccount(account)
        guard listenerID == id, !Task.isCancelled,
              let current = pool.profile(for: account.id), current.isEnabled, current.hasUsableLogin,
              CatalogAccount(current) == target else { return }
        _ = await upstream.fetchBenefitTier(for: account.id)
        do {
            let models = try await upstream.fetchModelCatalog(for: account)
            guard listenerID == id, !Task.isCancelled,
                  let current = pool.profile(for: account.id),
                  CatalogAccount(current) == target else { return }
            if models.isEmpty {
                logger.warn("Models", "[\(account.label)] ListModels 没有可接入的模型")
            } else {
                logger.info("Upstream", "[\(current.label)] 已载入 \(models.count) 个文本模型")
            }
            cachedCatalogs[account.id] = CachedCatalog(revision: target.revision, authUserIndex: target.authUserIndex, models: models)
            saveModelCatalogCache()
        } catch is CancellationError {
            return
        } catch {
            guard listenerID == id, !Task.isCancelled, pool.regionPauseMessage == nil else { return }
            logger.warn("Models", "[\(account.label)] 加载模型失败：\(error.localizedDescription)")
        }
    }

    private func saveModelCatalogCache() {
        if let data = try? JSONEncoder().encode(cachedCatalogs) {
            UserDefaults.standard.set(data, forKey: Self.modelCacheKey)
        }
    }

    private func discoveredModels() -> [PlaygroundCatalogEntry] {
        var models: [String: PlaygroundCatalogEntry] = [:]
        for account in catalogAccounts {
            guard let cache = cachedCatalogs[account.id], cache.matches(CatalogAccount(account)) else { continue }
            for model in cache.models where !PlaygroundModelCatalog.isExcludedAlias(model.upstreamModel) {
                models[model.id, default: PlaygroundCatalogEntry(model: model)]
                    .add(model, accountID: account.id, tier: account.session.accountTier)
            }
        }
        return models.values.sorted { $0.id < $1.id }
    }

    private func resolveModel(_ name: String) -> PlaygroundModelSpec? {
        PlaygroundModelCatalog.resolve(name, discoveredEntries: discoveredModels())
    }

    // MARK: - Connection Lifecycle

    private func accept(_ connection: NWConnection, listenerID: UUID, port: UInt16) {
        guard self.listenerID == listenerID else {
            connection.cancel()
            return
        }
        let id = UUID()
        let handlerTask = Task { [weak self] in
            defer {
                connection.stateUpdateHandler = nil
                connection.cancel()
                self?.connections.removeValue(forKey: id)
            }
            await self?.handleConnection(connection, port: port, listenerID: listenerID)
        }
        connections[id] = (connection, handlerTask)
        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed: handlerTask.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func handleConnection(_ connection: NWConnection, port: UInt16, listenerID: UUID) async {
        let deadline = ContinuousClock.now + .seconds(30)
        var parser = HTTPWireParser { try await Self.receivePacket(connection, deadline: deadline) }
        do {
            guard let head = try await parser.readHead() else { return }
            let origin = try LocalBrowserAccess.origin(
                for: head, port: port, hasAPIKey: hasLocalAPIKey, allowLANAccess: effectiveAllowLANAccess
            )
            let headRequest = head.request(body: Data())
            let effectivePath = GatewayRoutePath.canonical(headRequest.path, compatible: config.compatibleRoutes)
            if headRequest.method != "OPTIONS", !validateLocalAuth(headRequest) {
                await LocalBrowserAccess.$allowedOrigin.withValue(origin) {
                    await sendJSON(
                        connection, status: 401,
                        value: ClientAPIError.response(kind: ClientAPIError.inferredProtocolKind(path: effectivePath), status: 401, message: "Invalid API key")
                    )
                }
                return
            }
            if parser.needsContinue(head) {
                try await sendBytes(connection, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }
            let request = head.request(body: try await parser.readBody(head))
            try Task.checkCancellation()
            let isGeneration = request.method == "POST"
                && (effectivePath == "/v1/chat/completions" || GatewayRoutePath.parseGeminiAction(effectivePath) != nil)
            let disconnectWatch = isGeneration ? ClientDisconnectWatch() : nil
            Self.observePeerClosure(connection, watch: disconnectWatch)
            let routeOrigin = try LocalBrowserAccess.origin(
                for: head, port: port, hasAPIKey: hasLocalAPIKey, allowLANAccess: effectiveAllowLANAccess
            )
            await ClientDisconnectWatch.$current.withValue(disconnectWatch) {
                await LocalBrowserAccess.$allowedOrigin.withValue(routeOrigin) {
                    await route(request, effectivePath: effectivePath, connection: connection, listenerID: listenerID)
                }
            }
        } catch let error as HTTPRequestError where !Task.isCancelled {
            let payload = ClientAPIError.response(kind: .openAI, status: error.status, message: error.message)
            await sendJSON(connection, status: error.status, value: payload)
        } catch {
            connection.cancel()
        }
    }

    private nonisolated static func observePeerClosure(_ connection: NWConnection, watch: ClientDisconnectWatch?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, isComplete, error in
            if error != nil {
                if watch?.markPeerClosed() ?? true {
                    connection.cancel()
                }
            } else if isComplete {
                if watch?.markPeerClosed() == true {
                    connection.cancel()
                }
            } else {
                Self.observePeerClosure(connection, watch: watch)
            }
        }
    }

    private nonisolated static func receivePacket(
        _ connection: NWConnection, deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        let timeout = HTTPRequestError(status: 408, message: "Request read timed out")
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw timeout }
        let reply = PendingCallback<Data?>()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let error {
                reply.resolve(.failure(error))
            } else if let data, !data.isEmpty {
                reply.resolve(.success(data))
            } else {
                reply.resolve(.success(isComplete ? nil : Data()))
            }
        }
        return try await reply.value(deadline: deadline, timeoutError: timeout)
    }

    // MARK: - Routing

    private var hasLocalAPIKey: Bool {
        !LocalAPIKey.normalized(config.localAPIKey).isEmpty
    }

    private var effectiveAllowLANAccess: Bool {
        config.allowLANAccess && hasLocalAPIKey
    }

    private func route(_ req: ParsedHTTPRequest, effectivePath: String, connection: NWConnection, listenerID: UUID) async {
        if req.method == "OPTIONS" {
            let allowPrivateNetwork = LocalBrowserAccess.allowsPrivateNetwork(
                for: req.headers, origin: LocalBrowserAccess.allowedOrigin
            )
            let extra = allowPrivateNetwork ? ["Access-Control-Allow-Private-Network: true"] : []
            await sendRaw(
                connection, status: 204, statusText: "No Content", contentType: "text/plain", body: Data(), extraHeaders: extra
            )
            return
        }

        let kind = ClientAPIError.inferredProtocolKind(path: effectivePath)
        if !validateLocalAuth(req) {
            await rejectRequest(req, connection: connection, kind: kind, status: 401, message: "Invalid API key")
            return
        }

        if req.method == "GET" && (effectivePath == "/v1/models" || effectivePath == "/v1/models/") {
            await handleModelList(req, kind: .openAI, connection: connection)
            return
        }

        if req.method == "GET" && (effectivePath == "/v1beta/models" || effectivePath == "/v1beta/models/") {
            await handleModelList(req, kind: .gemini, connection: connection)
            return
        }

        guard isRunning else {
            await rejectRequest(req, connection: connection, kind: kind, status: 503, message: "本地服务正在启动，正在加载模型目录。")
            return
        }

        if req.method == "POST" && effectivePath == "/v1/chat/completions" {
            await handleOpenAIChat(req, connection: connection, listenerID: listenerID)
            return
        }

        if req.method == "POST", let geminiTarget = GatewayRoutePath.parseGeminiAction(effectivePath) {
            let sse = req.query["alt"]?.lowercased() == "sse"
            await handleGeminiNative(
                req, modelName: geminiTarget.model, isStream: geminiTarget.isStream, sseFormat: sse,
                connection: connection, listenerID: listenerID
            )
            return
        }

        let errMsg = "Unsupported route: \(req.method) \(req.path)"
        await rejectRequest(req, connection: connection, kind: kind, status: 404, message: errMsg)
    }

    private func handleModelList(_ req: ParsedHTTPRequest, kind: APIProtocolKind, connection: NWConnection) async {
        let status: Int
        let payload: JSONValue
        if isRunning {
            let models = modelCatalog.entries.filter { $0.requiredTier == nil }.map(\.model)
            do {
                payload = try PlaygroundCatalogModel.listResponse(models, kind: kind, query: req.query)
                status = 200
            } catch {
                status = 400
                payload = ClientAPIError.response(kind: kind, status: status, message: error.localizedDescription)
            }
        } else {
            status = 503
            let message = "本地服务正在启动，正在加载模型目录。"
            payload = ClientAPIError.response(kind: kind, status: status, message: message)
        }
        await sendJSON(connection, status: status, value: payload)
    }

    private nonisolated func rejectRequest(
        _ req: ParsedHTTPRequest, connection: NWConnection, kind: APIProtocolKind, status: Int, message: String,
        code: String? = nil, invocation: InvocationTrace? = nil
    ) async {
        let payload = ClientAPIError.response(kind: kind, status: status, message: message, code: code)
        await sendJSON(connection, status: status, value: payload)
        if kind != .debug {
            await saveControlCaptureIfNeeded(
                req: req, kind: kind, status: status, response: payload, errorMessage: message, invocation: invocation
            )
        }
    }

    private nonisolated func rejectInvocation(
        _ req: ParsedHTTPRequest, connection: NWConnection, kind: APIProtocolKind, status: Int, message: String,
        received: InvocationStart, model: String = "", delivery: RequestRecord.Delivery = .sync, code: String? = nil
    ) async {
        let (trace, _) = await recordStart(req, kind: kind, model: model, delivery: delivery, received: received)
        await rejectRequest(req, connection: connection, kind: kind, status: status, message: message, code: code, invocation: trace)
        await recordFinish(id: trace.id, status: .error, httpStatus: status, errorStatus: code, error: message)
    }

    // MARK: - OpenAI /v1/chat/completions

    private nonisolated func handleOpenAIChat(_ req: ParsedHTTPRequest, connection: NWConnection, listenerID: UUID) async {
        let received = InvocationStart()
        guard let body = try? JSONValue.parse(req.body) else {
            await rejectInvocation(req, connection: connection, kind: .openAI, status: 400, message: "Invalid JSON body", received: received)
            return
        }
        let stream = body["stream"]?.boolValue ?? false
        let requestedModel = body["model"]?.stringValue ?? "pg-gemini-3.8-flash"
        guard let spec = await resolveModel(requestedModel) else {
            let msg = "Unknown model: \(requestedModel)"
            await rejectInvocation(req, connection: connection, kind: .openAI, status: 404, message: msg, received: received, model: requestedModel, delivery: stream ? .sse : .sync, code: "model_not_found")
            return
        }
        let includeUsage = body["stream_options"]?["include_usage"]?.boolValue ?? true
        guard !Task.isCancelled else { return }
        let (trace, captureEnabled) = await recordStart(
            req, kind: .openAI, model: spec.displayModel, delivery: stream ? .sse : .sync, received: received, spec: spec
        )
        let recID = trace.id
        let capture = captureEnabled ? UpstreamCaptureCollector() : nil
        let reqHeadersText = captureEnabled ? formatSanitizedHeaders(req.headers) : ""
        var responseCapture = captureEnabled ? ResponseCaptureBuffer(coalesceSignedTail: true) : nil

        var sseHeadersSent = false
        do {
            let geminiBody = try APIConverters.openAIToGeminiRequest(body, spec: spec)
            try ClientDisconnectWatch.current?.arm(cancelling: connection)
            defer { ClientDisconnectWatch.current?.disarm() }
            try Task.checkCancellation()
            let upstreamStream = upstream.streamGenerateContent(
                geminiBody: geminiBody, spec: spec, trace: trace, capture: capture
            )
            if stream {
                let hasSearch = geminiBody["tools"]?.arrayValue?.contains { $0["googleSearch"] != nil } ?? false
                let converter = APIConverters.OpenAIStreamConverter(
                    requestedModel: spec.displayModel,
                    upstreamModel: spec.upstreamModel,
                    includeUsage: includeUsage,
                    includeGrounding: hasSearch
                )
                let (sseKeepaliveOn, tunnelPreHeaderOn) = await MainActor.run {
                    (config.sseKeepaliveEnabled, config.tunnelPreHeaderKeepaliveEnabled)
                }
                let fromTunnel = isFromLocalTunnel(req, connection: connection)
                let preHeaderDeadline: ContinuousClock.Instant? =
                    (fromTunnel && tunnelPreHeaderOn && ssePreHeaderKeepalive > .zero)
                    ? ContinuousClock.now + ssePreHeaderKeepalive
                    : nil

                let channel = AsyncBufferedChannel<Result<GeminiDecodedChunk, Error>>()
                let producer = Task {
                    do {
                        for try await chunk in upstreamStream {
                            try Task.checkCancellation()
                            channel.push(.success(chunk))
                        }
                    } catch is CancellationError {
                        // Cancelled by client disconnect or shutdown.
                    } catch {
                        channel.push(.failure(error))
                    }
                    channel.close()
                }
                defer {
                    producer.cancel()
                    channel.close()
                }

                var committedEarly = false
                var emittedAny = false
                while true {
                    let deadline: ContinuousClock.Instant?
                    if !sseHeadersSent {
                        deadline = preHeaderDeadline
                    } else if sseKeepaliveInterval > .zero && (sseKeepaliveOn || (committedEarly && !emittedAny)) {
                        deadline = ContinuousClock.now + sseKeepaliveInterval
                    } else {
                        deadline = nil
                    }
                    let next = try await channel.receive(deadline: deadline)
                    switch next {
                    case .timedOut:
                        if !sseHeadersSent {
                            committedEarly = true
                            try await sendStreamHeaders(connection)
                            sseHeadersSent = true
                        }
                        try await sendBytes(connection, data: Data(": keepalive\n\n".utf8))
                    case .closed:
                        break
                    case .element(.failure(let error)):
                        throw error
                    case .element(.success(let chunk)):
                        try Task.checkCancellation()
                        responseCapture?.appendUpstreamChunk(chunk, forMerge: true)
                        if let out = converter.convert(chunk) {
                            if !sseHeadersSent {
                                try await sendStreamHeaders(connection)
                                sseHeadersSent = true
                            }
                            try await sendGenerationFrame("data: \(out.encodedString())\n\n", to: connection, capture: &responseCapture) {
                                out.encodedString(pretty: true)
                            }
                            emittedAny = true
                        }
                    }
                    if case .closed = next { break }
                }
                ClientDisconnectWatch.current?.disarm()
                try Task.checkCancellation()
                var terminalDelivered = false
                if let stop = converter.finish() {
                    if !sseHeadersSent {
                        try await sendStreamHeaders(connection)
                        sseHeadersSent = true
                    }
                    try await sendGenerationFrame("data: \(stop.encodedString())\n\n", to: connection, capture: &responseCapture) {
                        stop.encodedString(pretty: true)
                    }
                    trace.setClientFinishReason(stop["choices"]?[0]?["finish_reason"]?.stringValue)
                    emittedAny = true
                    terminalDelivered = true
                }
                if committedEarly && !emittedAny {
                    throw HTTPRequestError(status: 502, message: "上游响应为空。")
                }
                if !sseHeadersSent {
                    try await sendStreamHeaders(connection)
                    sseHeadersSent = true
                }
                do {
                    if let trailingUsage = converter.trailingUsageChunkIfNeeded() {
                        try await sendGenerationFrame("data: \(trailingUsage.encodedString())\n\n", to: connection, capture: &responseCapture) {
                            trailingUsage.encodedString(pretty: true)
                        }
                    }
                    try await sendGenerationFrame("data: [DONE]\n\n", to: connection, capture: &responseCapture)
                    try await finishConnectionGracefully(connection, listenerID: listenerID)
                } catch is CancellationError where terminalDelivered {
                    guard !(await hasStopped(listenerID: listenerID)) else { throw CancellationError() }
                    connection.cancel()
                }
                await recordFinish(id: recID, status: .success, httpStatus: 200, error: nil)

                let merged = responseCapture?.mergedUpstream()
                let truncated = responseCapture?.mergeWasTruncated == true
                let clientMerged = merged.flatMap { value in
                    responseCapture?.describe(APIConverters.openAINonStreamResponse(
                        from: value,
                        requestedModel: spec.displayModel,
                        upstreamModel: spec.upstreamModel
                    ), truncated: truncated)
                }
                await saveChatCaptureIfNeeded(
                    invocationID: recID, capture: capture, kind: .openAI, model: spec.displayModel, accountLabel: trace.accountLabel, stream: true,
                    httpStatus: 200, startedAt: trace.startedAt, method: req.method, clientPath: req.path,
                    reqHeaders: reqHeadersText, clientReqBody: req.body,
                    response: responseCapture, upstreamMerged: responseCapture?.describe(merged, truncated: truncated) ?? "",
                    clientMerged: clientMerged,
                    errorMessage: nil
                )
            } else {
                var chunks: [GeminiDecodedChunk] = []
                for try await chunk in upstreamStream {
                    try Task.checkCancellation()
                    chunks.append(chunk)
                    responseCapture?.appendUpstreamChunk(chunk, forMerge: false)
                }
                ClientDisconnectWatch.current?.disarm()
                try Task.checkCancellation()
                let merged = MakerSuiteWireDecoder.mergeChunks(chunks, coalesceSignedTail: true)
                let openAIResp = APIConverters.openAINonStreamResponse(
                    from: merged,
                    requestedModel: spec.displayModel,
                    upstreamModel: spec.upstreamModel
                )
                try await writeJSON(connection, status: 200, value: openAIResp, listenerID: listenerID)
                trace.setClientFinishReason(openAIResp["choices"]?[0]?["finish_reason"]?.stringValue)
                await recordFinish(id: recID, status: .success, httpStatus: 200, error: nil)
                let clientMerged: String?
                if responseCapture != nil {
                    let prettyOpenAI = openAIResp.encodedString(pretty: true)
                    responseCapture?.replaceClientResponse(prettyOpenAI)
                    clientMerged = responseCapture?.describe(openAIResp, preencoded: prettyOpenAI)
                } else {
                    clientMerged = nil
                }
                await saveChatCaptureIfNeeded(
                    invocationID: recID, capture: capture, kind: .openAI, model: spec.displayModel, accountLabel: trace.accountLabel, stream: false,
                    httpStatus: 200, startedAt: trace.startedAt, method: req.method, clientPath: req.path,
                    reqHeaders: reqHeadersText, clientReqBody: req.body,
                    response: responseCapture, upstreamMerged: responseCapture?.describe(merged) ?? "",
                    clientMerged: clientMerged,
                    errorMessage: nil
                )
            }
        } catch {
            let outcome = await handleGenerationFailure(
                error, id: recID, kind: .openAI, model: spec.displayModel,
                connection: connection, listenerID: listenerID, capture: &responseCapture,
                streamFrames: sseHeadersSent ? { ["data: \($0)\n\n", "data: [DONE]\n\n"] } : nil
            )
            let upMerged = responseCapture?.describe(
                responseCapture?.mergedUpstream(), truncated: responseCapture?.mergeWasTruncated == true
            ) ?? ""
            await saveChatCaptureIfNeeded(
                invocationID: recID, capture: capture, kind: .openAI, model: spec.displayModel, accountLabel: trace.accountLabel, stream: stream,
                httpStatus: outcome.status, startedAt: trace.startedAt, method: req.method, clientPath: req.path,
                reqHeaders: reqHeadersText, clientReqBody: req.body,
                response: responseCapture, upstreamMerged: upMerged,
                errorMessage: outcome.message
            )
        }
    }

    // MARK: - Gemini Native /v1beta/models/{model}:generateContent

    private nonisolated func handleGeminiNative(
        _ req: ParsedHTTPRequest,
        modelName: String,
        isStream: Bool,
        sseFormat: Bool,
        connection: NWConnection,
        listenerID: UUID
    ) async {
        let received = InvocationStart()
        let delivery: RequestRecord.Delivery = isStream ? (sseFormat ? .sse : .jsonStream) : .sync
        guard let body = try? JSONValue.parse(req.body) else {
            await rejectInvocation(req, connection: connection, kind: .gemini, status: 400, message: "Invalid JSON body", received: received, model: modelName, delivery: delivery)
            return
        }
        guard let spec = await resolveModel(modelName) else {
            let msg = "Unknown model: \(modelName)"
            await rejectInvocation(req, connection: connection, kind: .gemini, status: 404, message: msg, received: received, model: modelName, delivery: delivery)
            return
        }
        guard !Task.isCancelled else { return }
        let (trace, captureEnabled) = await recordStart(
            req, kind: .gemini, model: spec.displayModel, delivery: delivery, received: received, spec: spec
        )
        let recID = trace.id
        let capture = captureEnabled ? UpstreamCaptureCollector() : nil
        let reqHeadersText = captureEnabled ? formatSanitizedHeaders(req.headers) : ""
        var responseCapture = captureEnabled ? ResponseCaptureBuffer(coalesceSignedTail: false) : nil

        var streamHeadersSent = false
        var beganJSONArray = false
        do {
            let geminiBody = try APIConverters.prepareNativeGeminiRequest(body, spec: spec)
            try ClientDisconnectWatch.current?.arm(cancelling: connection)
            defer { ClientDisconnectWatch.current?.disarm() }
            try Task.checkCancellation()
            let upstreamStream = upstream.streamGenerateContent(
                geminiBody: geminiBody, spec: spec, trace: trace, capture: capture
            )
            if isStream {
                var grounding = GeminiGroundingMetadata()
                var terminalDelivered = false
                var clientClosedAfterTerminal = false
                var committedEarly = false
                var emittedAny = false
                let (sseKeepaliveOn, tunnelPreHeaderOn) = await MainActor.run {
                    (config.sseKeepaliveEnabled, config.tunnelPreHeaderKeepaliveEnabled)
                }
                let fromTunnel = sseFormat && isFromLocalTunnel(req, connection: connection)
                let preHeaderDeadline: ContinuousClock.Instant? =
                    (sseFormat && fromTunnel && tunnelPreHeaderOn && ssePreHeaderKeepalive > .zero)
                    ? ContinuousClock.now + ssePreHeaderKeepalive
                    : nil

                let channel = AsyncBufferedChannel<Result<GeminiDecodedChunk, Error>>()
                let producer = Task {
                    do {
                        for try await chunk in upstreamStream {
                            try Task.checkCancellation()
                            channel.push(.success(chunk))
                        }
                    } catch is CancellationError {
                        // Cancelled by client disconnect or shutdown.
                    } catch {
                        channel.push(.failure(error))
                    }
                    channel.close()
                }
                defer {
                    producer.cancel()
                    channel.close()
                }

                do {
                    while true {
                        let deadline: ContinuousClock.Instant?
                        if !sseFormat {
                            deadline = nil
                        } else if !streamHeadersSent {
                            deadline = preHeaderDeadline
                        } else if sseKeepaliveInterval > .zero && (sseKeepaliveOn || (committedEarly && !emittedAny)) {
                            deadline = ContinuousClock.now + sseKeepaliveInterval
                        } else {
                            deadline = nil
                        }
                        let next = try await channel.receive(deadline: deadline)
                        switch next {
                        case .timedOut:
                            if !streamHeadersSent {
                                committedEarly = true
                                try await sendStreamHeaders(connection, asSSE: true)
                                streamHeadersSent = true
                            }
                            try await sendBytes(connection, data: Data(": keepalive\n\n".utf8))
                        case .closed:
                            break
                        case .element(.failure(let error)):
                            throw error
                        case .element(.success(let chunk)):
                            try Task.checkCancellation()
                            responseCapture?.appendUpstreamChunk(chunk, forMerge: true)
                            let groundingDelta = chunk.groundingMetadata.flatMap { grounding.streamDelta(merging: $0) }
                            let item = chunk.toGeminiJSONValue(grounding: groundingDelta)
                            guard item.objectValue?.isEmpty == false else { continue }
                            if !streamHeadersSent {
                                try await sendStreamHeaders(connection, asSSE: sseFormat)
                                streamHeadersSent = true
                            }
                            let encoded = item.encodedString()
                            let frame = sseFormat ? "data: \(encoded)\n\n" : (beganJSONArray ? "," : "[") + encoded
                            let isTerminalSSE = sseFormat
                                && (!(item["candidates"]?[0]?["finishReason"]?.stringValue?.isEmpty ?? true)
                                    || !(item["promptFeedback"]?["blockReason"]?.stringValue?.isEmpty ?? true))
                            if isTerminalSSE {
                                // Pause watch strictly across the terminal flush so a loopback close cannot race before terminalDelivered is set.
                                try Task.checkCancellation()
                                ClientDisconnectWatch.current?.disarm()
                            }
                            try await sendGenerationFrame(frame, to: connection, capture: &responseCapture) {
                                item.encodedString(pretty: true)
                            }
                            emittedAny = true
                            beganJSONArray = !sseFormat
                            if isTerminalSSE {
                                terminalDelivered = true
                                // Re-arm immediately so a hanging upstream still cancels on peer close while preserving 200.
                                try ClientDisconnectWatch.current?.arm(cancelling: connection)
                            }
                        }
                        if case .closed = next { break }
                    }
                    ClientDisconnectWatch.current?.disarm()
                    try Task.checkCancellation()
                } catch is CancellationError where terminalDelivered {
                    guard !(await hasStopped(listenerID: listenerID)) else { throw CancellationError() }
                    connection.cancel()
                    clientClosedAfterTerminal = true
                }
                if committedEarly && !emittedAny {
                    throw HTTPRequestError(status: 502, message: "上游响应为空。")
                }
                if !clientClosedAfterTerminal {
                    if !streamHeadersSent {
                        try await sendStreamHeaders(connection, asSSE: sseFormat)
                        streamHeadersSent = true
                    }
                    if !sseFormat {
                        let end = beganJSONArray ? "]" : "[]"
                        try await sendGenerationFrame(end, to: connection, capture: &responseCapture)
                    }
                    try await finishConnectionGracefully(connection, listenerID: listenerID)
                }
                await recordFinish(id: recID, status: .success, httpStatus: 200, error: nil)
                let merged = responseCapture?.describe(
                    responseCapture?.mergedUpstream(), truncated: responseCapture?.mergeWasTruncated == true
                )
                await saveChatCaptureIfNeeded(
                    invocationID: recID, capture: capture, kind: .gemini, model: spec.displayModel, accountLabel: trace.accountLabel, stream: true,
                    httpStatus: 200, startedAt: trace.startedAt, method: req.method, clientPath: req.path,
                    reqHeaders: reqHeadersText, clientReqBody: req.body,
                    response: responseCapture, upstreamMerged: merged ?? "", clientMerged: merged.flatMap { $0.isEmpty ? nil : $0 },
                    errorMessage: nil
                )
            } else {
                var chunks: [GeminiDecodedChunk] = []
                for try await chunk in upstreamStream {
                    try Task.checkCancellation()
                    chunks.append(chunk)
                    responseCapture?.appendUpstreamChunk(chunk, forMerge: false)
                }
                ClientDisconnectWatch.current?.disarm()
                try Task.checkCancellation()
                let merged = MakerSuiteWireDecoder.mergeChunks(chunks)
                try await writeJSON(connection, status: 200, value: merged, listenerID: listenerID)
                await recordFinish(id: recID, status: .success, httpStatus: 200, error: nil)
                let mergedText: String
                if responseCapture != nil {
                    let prettyMerged = merged.encodedString(pretty: true)
                    responseCapture?.replaceClientResponse(prettyMerged)
                    mergedText = responseCapture?.describe(merged, preencoded: prettyMerged) ?? ""
                } else {
                    mergedText = ""
                }
                await saveChatCaptureIfNeeded(
                    invocationID: recID, capture: capture, kind: .gemini, model: spec.displayModel, accountLabel: trace.accountLabel, stream: false,
                    httpStatus: 200, startedAt: trace.startedAt, method: req.method, clientPath: req.path,
                    reqHeaders: reqHeadersText, clientReqBody: req.body,
                    response: responseCapture, upstreamMerged: mergedText,
                    clientMerged: mergedText.isEmpty ? nil : mergedText,
                    errorMessage: nil
                )
            }
        } catch {
            let outcome = await handleGenerationFailure(
                error, id: recID, kind: .gemini, model: spec.displayModel,
                connection: connection, listenerID: listenerID, capture: &responseCapture,
                streamFrames: streamHeadersSent ? { message in
                    [sseFormat ? "data: \(message)\n\n" : (beganJSONArray ? "," : "[") + message + "]"]
                } : nil
            )
            let upMerged = responseCapture?.describe(
                responseCapture?.mergedUpstream(), truncated: responseCapture?.mergeWasTruncated == true
            ) ?? ""
            await saveChatCaptureIfNeeded(
                invocationID: recID, capture: capture, kind: .gemini, model: spec.displayModel, accountLabel: trace.accountLabel, stream: isStream,
                httpStatus: outcome.status, startedAt: trace.startedAt, method: req.method, clientPath: req.path,
                reqHeaders: reqHeadersText, clientReqBody: req.body,
                response: responseCapture, upstreamMerged: upMerged,
                errorMessage: outcome.message
            )
        }
    }

    // MARK: - Metrics & Helpers

    private func recordStart(
        _ req: ParsedHTTPRequest, kind: APIProtocolKind, model: String, delivery: RequestRecord.Delivery,
        received: InvocationStart, spec: PlaygroundModelSpec? = nil
    ) -> (InvocationTrace, Bool) {
        let id = UUID().uuidString.lowercased()
        let record = RequestRecord(
            id: id, startedAt: received.date, quotaDay: InvocationDay.key(at: received.date), protocolKind: kind,
            path: CaptureText.limited(DiagnosticRedaction.sanitize(req.path), to: 1_024),
            model: CaptureText.limited(DiagnosticRedaction.sanitize(model), to: 512),
            upstreamModel: spec?.upstreamModel ?? "", thinkingLevel: spec?.thinkingLevel,
            disableThinking: false, delivery: delivery,
            clientUserAgent: req.headers["user-agent"].map { CaptureText.limited(DiagnosticRedaction.sanitize($0), to: 512) }
        )
        let trace = InvocationTrace(record, started: received.instant) { [weak self] id in
            Task { @MainActor in self?.refreshActiveInvocation(id: id) }
        }
        invocationTraces[id] = trace
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
            self?.ensureActiveInvocationVisible(id: id)
        }
        logger.info(kind.rawValue, "收到请求 [\(id)] model=\(record.model) stream=\(record.stream)")
        return (trace, config.rawCaptureEnabled)
    }

    private nonisolated func saveControlCaptureIfNeeded(
        req: ParsedHTTPRequest,
        kind: APIProtocolKind,
        status: Int,
        response: JSONValue,
        errorMessage: String?,
        invocation: InvocationTrace? = nil
    ) async {
        guard await config.rawCaptureEnabled else { return }
        let responseBody = response.encodedString(pretty: true)
        let reqBody = String(decoding: req.body, as: UTF8.self)
        let reqHeaders = formatSanitizedHeaders(req.headers)
        let method = req.method
        let path = req.path
        let record = invocation?.snapshot
        let model = record?.model ?? ""
        RawTrafficStore.shared.saveCapture(
            invocationID: record?.id,
            category: record == nil ? .control : .chat,
            method: method,
            clientPath: path,
            protocolKind: kind,
            model: model.isEmpty ? "\(method) \(path)" : model,
            stream: record?.stream ?? false,
            httpStatus: status,
            durationMs: invocation?.elapsedMs ?? 0,
            clientRequestHeaders: reqHeaders,
            clientRequestBody: reqBody,
            clientRawResponse: responseBody,
            clientMergedResponse: responseBody,
            errorMessage: errorMessage
        )
    }

    private nonisolated func saveChatCaptureIfNeeded(
        invocationID: String,
        capture: UpstreamCaptureCollector?,
        kind: APIProtocolKind,
        model: String,
        accountLabel: String,
        stream: Bool,
        httpStatus: Int,
        startedAt: Date,
        method: String,
        clientPath: String,
        reqHeaders: String,
        clientReqBody: Data,
        response: ResponseCaptureBuffer?,
        upstreamMerged: String,
        clientMerged: String? = nil,
        errorMessage: String?
    ) async {
        guard let capture, let response, await config.rawCaptureEnabled else { return }
        let snap = capture.snapshot()
        let clientRaw = response.clientRawResponse
        let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        RawTrafficStore.shared.saveCapture(
            invocationID: invocationID,
            category: .chat,
            method: method,
            clientPath: clientPath,
            protocolKind: kind,
            model: model,
            accountLabel: accountLabel,
            stream: stream,
            httpStatus: httpStatus,
            durationMs: durationMs,
            clientRequestHeaders: reqHeaders,
            clientRequestBody: String(decoding: clientReqBody, as: UTF8.self),
            upstreamWireBody: snap.wireBody,
            upstreamRawResponse: snap.upstreamRawResponse,
            upstreamRounds: snap.upstreamRounds,
            upstreamChunks: response.upstreamChunks,
            upstreamMergedResponse: upstreamMerged,
            clientRawResponse: clientRaw,
            clientChunks: response.clientChunks,
            clientMergedResponse: clientMerged ?? (stream ? "" : clientRaw),
            errorMessage: errorMessage
        )
    }

    private nonisolated func sendGenerationFrame(
        _ frame: String, to connection: NWConnection, capture: inout ResponseCaptureBuffer?,
        captureChunk: (() -> String)? = nil
    ) async throws {
        try await sendBytes(connection, data: Data(frame.utf8))
        capture?.appendClientFrame(frame, chunk: captureChunk)
    }

    private nonisolated func handleGenerationFailure(
        _ error: Error, id: String, kind: APIProtocolKind, model: String, connection: NWConnection, listenerID: UUID,
        capture: inout ResponseCaptureBuffer?, streamFrames: ((String) -> [String])?
    ) async -> (status: Int, message: String) {
        if !(error is CancellationError), !Task.isCancelled {
            let (status, body, retryAfter) = generationErrorResponse(error, kind: kind)
            do {
                if let streamFrames {
                    let encoded = body.encodedString()
                    for (index, frame) in streamFrames(encoded).enumerated() {
                        try await sendGenerationFrame(frame, to: connection, capture: &capture, captureChunk: index == 0 ? { encoded } : nil)
                    }
                    try await finishConnectionGracefully(connection, listenerID: listenerID)
                } else {
                    try await writeJSON(connection, status: status, value: body, retryAfterSeconds: retryAfter, listenerID: listenerID)
                    capture?.replaceClientResponse(body.encodedString())
                }
                let message = error.localizedDescription
                logger.error(kind.rawValue, "[\(id)] 请求失败 (\(model)): \(message)")
                var errorStatus: String?
                if case .httpError(let upstream)? = error as? MakerSuiteClient.UpstreamError {
                    errorStatus = upstream.kind == .invalidArgument ? "INVALID_ARGUMENT" : upstream.rpcStatus
                }
                await recordFinish(id: id, status: .error, httpStatus: status, errorStatus: errorStatus, error: message)
                return (status, message)
            } catch {
                // A failed client write has already closed the connection.
            }
        }
        connection.cancel()
        let stopped: Bool
        if case .serviceNotRunning? = error as? MakerSuiteClient.UpstreamError {
            stopped = true
        } else {
            stopped = await hasStopped(listenerID: listenerID)
        }
        let status = stopped ? 503 : 499
        let message = stopped ? "本地服务已停止" : "Client disconnected"
        await recordFinish(id: id, status: stopped ? .error : .cancelled, httpStatus: status, error: message)
        return (status, message)
    }

    private func hasStopped(listenerID: UUID) -> Bool {
        !isRunning || self.listenerID != listenerID
    }

    private nonisolated func generationErrorResponse(_ error: Error, kind: APIProtocolKind) -> (Int, JSONValue, Int?) {
        let upstreamError = error as? MakerSuiteClient.UpstreamError
        let invalidRequest = error is APIConverters.ConversionError || error is MakerSuiteWireEncoder.EncodeError
        let status = upstreamError?.statusCode ?? (invalidRequest ? 400 : 502)
        var message = error.localizedDescription
        var upstreamStatus: String?
        if case .httpError(let failure)? = upstreamError {
            upstreamStatus = failure.kind == .invalidArgument ? "INVALID_ARGUMENT" : failure.rpcStatus
            if (status == 400 || status == 404) && failure.kind != .unsupportedRegion {
                message = failure.message
            }
        }
        let payload = ClientAPIError.response(kind: kind, status: status, message: message, upstreamStatus: upstreamStatus)
        return (status, payload, upstreamError?.retryAfterSeconds)
    }

    internal nonisolated func formatSanitizedHeaders(_ headers: [String: String]) -> String {
        let text = headers.keys
            .filter { $0.lowercased() != Self.tunnelOriginHeader }
            .sorted()
            .map { "\($0): \(headers[$0] ?? "")" }
            .joined(separator: "\n")
        return DiagnosticRedaction.sanitize(text)
    }

    private func ensureActiveInvocationVisible(id: String) {
        guard let trace = invocationTraces[id], !liveInvocations.contains(where: { $0.id == id }) else { return }
        liveInvocations.insert(trace.snapshot, at: 0)
    }

    private func refreshActiveInvocation(id: String) {
        guard let trace = invocationTraces[id] else { return }
        let snap = trace.snapshot
        if let index = liveInvocations.firstIndex(where: { $0.id == id }) {
            liveInvocations[index] = snap
        } else {
            liveInvocations.insert(snap, at: 0)
        }
    }

    private func recordFinish(
        id: String, status: RequestStatus, httpStatus: Int, errorStatus: String? = nil, error: String?
    ) {
        guard let trace = invocationTraces.removeValue(forKey: id) else { return }
        let finished = trace.complete(status: status, code: httpStatus, errorStatus: errorStatus, error: error)
        if let index = liveInvocations.firstIndex(where: { $0.id == id }) {
            liveInvocations[index] = finished
        } else {
            liveInvocations.insert(finished, at: 0)
        }
        invocations.append(finished) { [weak self] in
            self?.liveInvocations.removeAll { $0.id == id }
        }
        logger.info("HTTP", "[\(id)] 请求结束 HTTP \(httpStatus)")
    }

    func validateLocalAuth(_ req: ParsedHTTPRequest) -> Bool {
        let expected = LocalAPIKey.normalized(config.localAPIKey)
        if expected.isEmpty { return !config.allowLANAccess && !config.cloudflareTunnelEnabled }
        if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            let token = String(auth.dropFirst("bearer ".count))
            if LocalAPIKey.matches(expected, candidate: token) { return true }
        }
        if LocalAPIKey.matches(expected, candidate: req.headers["x-api-key"]) {
            return true
        }
        if LocalAPIKey.matches(expected, candidate: req.headers["x-goog-api-key"]) {
            return true
        }
        if LocalAPIKey.matches(expected, candidate: req.query["key"]) {
            return true
        }
        return false
    }

    private nonisolated func isFromLocalTunnel(_ req: ParsedHTTPRequest, connection: NWConnection) -> Bool {
        let isLoopback: Bool
        if case .hostPort(let host, _) = connection.endpoint {
            switch host {
            case .ipv4(let addr):
                let bytes = addr.rawValue
                isLoopback = bytes.count == 4 && bytes[0] == 127 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1
            case .ipv6(let addr):
                let bytes = addr.rawValue
                let isV6Loopback = bytes.count == 16 && bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
                let isV4MappedLoopback = bytes.count == 16
                    && bytes.prefix(10).allSatisfy { $0 == 0 }
                    && bytes[10] == 0xff && bytes[11] == 0xff
                    && bytes[12] == 127 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 1
                isLoopback = isV6Loopback || isV4MappedLoopback
            case .name(let name, _):
                let lower = name.lowercased()
                isLoopback = lower == "127.0.0.1" || lower == "::1" || lower == "localhost"
            @unknown default:
                isLoopback = false
            }
        } else {
            isLoopback = false
        }
        guard isLoopback else { return false }
        return LocalAPIKey.matches(tunnelOriginToken, candidate: req.headers[Self.tunnelOriginHeader])
    }

    // MARK: - Raw TCP HTTP/1.1 Writing

    private nonisolated func sendJSON(_ connection: NWConnection, status: Int, value: JSONValue, retryAfterSeconds: Int? = nil) async {
        do {
            try await writeJSON(connection, status: status, value: value, retryAfterSeconds: retryAfterSeconds)
        } catch {
            connection.cancel()
        }
    }

    private nonisolated func writeJSON(
        _ connection: NWConnection, status: Int, value: JSONValue, retryAfterSeconds: Int? = nil, listenerID: UUID? = nil
    ) async throws {
        let data = (try? value.encodedData()) ?? Data("{}".utf8)
        try await writeResponse(
            connection, status: status, statusText: HTTPStatusText.reason(for: status), contentType: "application/json; charset=utf-8",
            body: data, retryAfterSeconds: retryAfterSeconds, listenerID: listenerID
        )
    }

    private nonisolated func sendRaw(
        _ connection: NWConnection, status: Int, statusText: String, contentType: String,
        body: Data, retryAfterSeconds: Int? = nil, extraHeaders: [String] = []
    ) async {
        do {
            try await writeResponse(
                connection, status: status, statusText: statusText, contentType: contentType,
                body: body, retryAfterSeconds: retryAfterSeconds, extraHeaders: extraHeaders
            )
        } catch {
            connection.cancel()
        }
    }

    private nonisolated func writeResponse(
        _ connection: NWConnection, status: Int, statusText: String, contentType: String,
        body: Data, retryAfterSeconds: Int?, listenerID: UUID? = nil, extraHeaders: [String] = []
    ) async throws {
        let retryHeaders = retryAfterSeconds.map { "Retry-After: \($0)\r\n" } ?? ""
        let additionalHeaders = extraHeaders.map { "\($0)\r\n" }.joined()
        let length = status == 204 ? "" : "Content-Length: \(body.count)\r\n"
        let header =
            "HTTP/1.1 \(status) \(statusText)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            length + corsHeaders + additionalHeaders + retryHeaders +
            "Connection: close\r\n\r\n"
        try await sendBytes(connection, data: Data(header.utf8))
        if !body.isEmpty { try await sendBytes(connection, data: body) }
        try await finishConnectionGracefully(connection, listenerID: listenerID)
    }

    private nonisolated var corsHeaders: String {
        guard let origin = LocalBrowserAccess.allowedOrigin else { return "" }
        return "Access-Control-Allow-Origin: \(origin)\r\n" +
            "Access-Control-Allow-Headers: *, Authorization\r\n" +
            "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n" +
            "Access-Control-Expose-Headers: Retry-After\r\n" +
            "Vary: Origin\r\n"
    }

    private nonisolated func sendStreamHeaders(_ connection: NWConnection, asSSE: Bool = true) async throws {
        let contentType = asSSE ? "text/event-stream" : "application/json"
        let header =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: \(contentType); charset=utf-8\r\n" +
            "Cache-Control: no-cache\r\n" +
            "X-Accel-Buffering: no\r\n" +
            corsHeaders +
            "Connection: close\r\n\r\n"
        try await sendBytes(connection, data: Data(header.utf8))
    }

    private nonisolated func sendSSEData(_ connection: NWConnection, data: String) async throws {
        try await sendBytes(connection, data: Data("data: \(data)\n\n".utf8))
    }

    private nonisolated func sendBytes(
        _ connection: NWConnection, data: Data?, final: Bool = false
    ) async throws {
        try Task.checkCancellation()
        let reply = PendingCallback<Void>()
        connection.send(
            content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
            completion: .contentProcessed { error in
                if let error { reply.resolve(.failure(error)) }
                else { reply.resolve(.success(())) }
            }
        )
        do {
            try await reply.value(deadline: .now + .seconds(15), timeoutError: CancellationError())
        } catch {
            // This boundary only sees local connection failures. Upstream errors keep their own status.
            connection.cancel()
            throw CancellationError()
        }
    }

    private nonisolated func finishConnectionGracefully(_ connection: NWConnection, listenerID: UUID? = nil) async throws {
        if Task.isCancelled {
            if let listenerID, await hasStopped(listenerID: listenerID) { throw CancellationError() }
            if listenerID == nil { throw CancellationError() }
            connection.cancel()
            return
        }
        let reply = PendingCallback<Void>()
        connection.send(
            content: nil, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { error in
                if let error { reply.resolve(.failure(error)) }
                else { reply.resolve(.success(())) }
            }
        )
        do {
            try await reply.value(deadline: .now + .seconds(5), timeoutError: CancellationError())
        } catch {
            if let listenerID, await hasStopped(listenerID: listenerID) { throw CancellationError() }
            // All response bytes were already sent; tolerate peer-initiated close during FIN teardown.
            connection.cancel()
        }
    }
}
private enum HTTPStatusText {
    static func reason(for code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 413: return "Content Too Large"
        case 417: return "Expectation Failed"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        case 529: return "Overloaded"
        default: return "Error"
        }
    }
}
