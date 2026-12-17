import CFNetwork
import Foundation
import Network
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOTransportServices

enum HTTP2UpstreamError: LocalizedError, Sendable {
    case invalidURL
    case connectTimeout(host: String)
    case requestTimeout(seconds: Int)
    case nonHTTP2Negotiated(protocolName: String)
    case streamReset(HTTP2ErrorCode)
    case pingTimeout
    case connectionClosed(String)
    case responseHeadersMissing

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "上游请求地址无效"
        case .connectTimeout(let host):
            return "连接上游 \(host) 超时"
        case .requestTimeout(let seconds):
            return "上游请求超时（超过 \(seconds) 秒）"
        case .nonHTTP2Negotiated(let proto):
            return "上游未协商 HTTP/2（\(proto)）"
        case .streamReset(let code):
            return "HTTP/2 流被上游重置（\(code)）"
        case .pingTimeout:
            return "上游 HTTP/2 心跳无响应"
        case .connectionClosed(let detail):
            return detail.isEmpty ? "网络连接已中断。" : detail
        case .responseHeadersMissing:
            return "上游未返回有效 HTTP 响应头"
        }
    }
}

/// Pure-TCP HTTP/2 client transport for MakerSuite upstream calls:
/// - Forces ALPN `"h2"` over TCP (never upgrades to HTTP/3 / QUIC / UDP 443).
/// - Sends HTTP/2 PING frames every 30s (1:1 parity with Android OkHttp `.pingInterval(30, SECONDS)`)
///   so proxy nodes and carrier NAT never reap long silent thinking requests.
/// - Respects iOS VPN/TUN natively and bridges Wi-Fi HTTP/SOCKS5 system proxies via iOS 17 `ProxyConfiguration`,
///   falling back to `URLSession` only for PAC scripts or non-HTTP/2 proxies.
final class HTTP2UpstreamTransport: @unchecked Sendable {
    private enum SystemProxyChoice: Hashable, Sendable {
        case direct
        case httpConnect(host: String, port: UInt16)
        case socks5(host: String, port: UInt16)
        case fallbackToURLSession
    }

    private struct PoolKey: Hashable, Sendable {
        let accountID: UUID
        let revision: UUID?
        let host: String
        let port: UInt16
        let proxy: SystemProxyChoice
    }

    private final class PooledConnection: @unchecked Sendable {
        let key: PoolKey
        let channel: Channel
        let multiplexer: NIOHTTP2Handler.StreamMultiplexer
        let pingHandler: HTTP2PingKeepaliveHandler
        private let lock = NSLock()
        private var usable = true
        private var draining = false
        private var activeStreams = 0

        init(
            key: PoolKey,
            channel: Channel,
            multiplexer: NIOHTTP2Handler.StreamMultiplexer,
            pingHandler: HTTP2PingKeepaliveHandler
        ) {
            self.key = key
            self.channel = channel
            self.multiplexer = multiplexer
            self.pingHandler = pingHandler
        }

        var isUsable: Bool {
            lock.withLock { usable && !draining && channel.isActive }
        }

        func beginStream() -> Bool {
            lock.withLock {
                guard usable && !draining && channel.isActive else { return false }
                activeStreams += 1
                return true
            }
        }

        func endStream() {
            let shouldClose = lock.withLock { () -> Bool in
                if activeStreams > 0 { activeStreams -= 1 }
                return draining && activeStreams == 0
            }
            if shouldClose {
                channel.close(promise: nil)
            }
        }

        func retire(cancelInFlight: Bool) {
            let shouldClose = lock.withLock { () -> Bool in
                usable = false
                draining = true
                return cancelInFlight || activeStreams == 0
            }
            if shouldClose {
                channel.close(promise: nil)
            }
        }

        func close() {
            retire(cancelInFlight: true)
        }
    }

    private final class InFlightDial: @unchecked Sendable {
        let key: PoolKey
        // All mutable fields are guarded exclusively by HTTP2UpstreamTransport.lock.
        var task: Task<PooledConnection, Error>?
        var invalidated = false
        var cancelRequested = false

        init(key: PoolKey) {
            self.key = key
        }
    }

    private let group = NIOTSEventLoopGroup(loopCount: 2, defaultQoS: .userInitiated)
    private let lock = NSLock()
    private var connections: [PoolKey: PooledConnection] = [:]
    private var retiredConnections: [ObjectIdentifier: PooledConnection] = [:]
    private var inFlightConnects: [PoolKey: InFlightDial] = [:]
    private var retiredDials: [ObjectIdentifier: InFlightDial] = [:]
    private let pingInterval: TimeAmount
    private let pingAckTimeout: TimeAmount
    private let connectTimeout: TimeAmount
    private let logger = DiagnosticLogger.shared

    init(
        pingInterval: TimeAmount = .seconds(30),
        pingAckTimeout: TimeAmount = .seconds(15),
        connectTimeout: TimeAmount = .seconds(15)
    ) {
        self.pingInterval = pingInterval
        self.pingAckTimeout = pingAckTimeout
        self.connectTimeout = connectTimeout
    }

    deinit {
        let (conns, tasksToCancel) = lock.withLock { () -> ([PooledConnection], [Task<PooledConnection, Error>]) in
            let allConns = Array(connections.values) + Array(retiredConnections.values)
            let allDials = Array(inFlightConnects.values) + Array(retiredDials.values)
            connections.removeAll()
            retiredConnections.removeAll()
            inFlightConnects.removeAll()
            retiredDials.removeAll()
            var tasks: [Task<PooledConnection, Error>] = []
            for d in allDials {
                d.invalidated = true
                d.cancelRequested = true
                if let t = d.task { tasks.append(t) }
            }
            return (allConns, tasks)
        }
        for t in tasksToCancel { t.cancel() }
        for c in conns { c.close() }
        group.shutdownGracefully { _ in }
    }

    func invalidate(accountID: UUID?, cancelInFlight: Bool) {
        let (toRetire, tasksToCancel) = lock.withLock { () -> ([PooledConnection], [Task<PooledConnection, Error>]) in
            var matchedConns: [PooledConnection] = []
            var matchedDials: [InFlightDial] = []

            if let accountID {
                let connKeys = connections.keys.filter { $0.accountID == accountID }
                for k in connKeys {
                    if let c = connections.removeValue(forKey: k) {
                        matchedConns.append(c)
                        if !cancelInFlight {
                            retiredConnections[ObjectIdentifier(c)] = c
                        }
                    }
                }
                if cancelInFlight {
                    let retiredKeys = retiredConnections.filter { $0.value.key.accountID == accountID }.map(\.key)
                    for k in retiredKeys {
                        if let c = retiredConnections.removeValue(forKey: k) {
                            matchedConns.append(c)
                        }
                    }
                }

                let dialKeys = inFlightConnects.keys.filter { $0.accountID == accountID }
                for k in dialKeys {
                    if let d = inFlightConnects.removeValue(forKey: k) {
                        matchedDials.append(d)
                        if !cancelInFlight {
                            retiredDials[ObjectIdentifier(d)] = d
                        }
                    }
                }
                if cancelInFlight {
                    let retiredDialKeys = retiredDials.filter { $0.value.key.accountID == accountID }.map(\.key)
                    for k in retiredDialKeys {
                        if let d = retiredDials.removeValue(forKey: k) {
                            matchedDials.append(d)
                        }
                    }
                }
            } else {
                for c in connections.values {
                    matchedConns.append(c)
                    if !cancelInFlight {
                        retiredConnections[ObjectIdentifier(c)] = c
                    }
                }
                connections.removeAll()
                if cancelInFlight {
                    matchedConns.append(contentsOf: retiredConnections.values)
                    retiredConnections.removeAll()
                }

                for d in inFlightConnects.values {
                    matchedDials.append(d)
                    if !cancelInFlight {
                        retiredDials[ObjectIdentifier(d)] = d
                    }
                }
                inFlightConnects.removeAll()
                if cancelInFlight {
                    matchedDials.append(contentsOf: retiredDials.values)
                    retiredDials.removeAll()
                }
            }

            // Mark dial invalidation atomically under `lock` so no dial completing between lock release
            // and task cancellation can ever insert its connection back into `connections`.
            var tasks: [Task<PooledConnection, Error>] = []
            for d in matchedDials {
                d.invalidated = true
                if cancelInFlight {
                    d.cancelRequested = true
                    if let t = d.task { tasks.append(t) }
                }
            }
            return (matchedConns, tasks)
        }
        for t in tasksToCancel { t.cancel() }
        for c in toRetire { c.retire(cancelInFlight: cancelInFlight) }
    }

    /// Returns nil when the current system proxy setup requires URLSession fallback (e.g. PAC script).
    func openStreamIfEligible(
        _ request: URLRequest,
        for accountID: UUID,
        revision: UUID?,
        requestID: String,
        onResponseHeaders: @escaping @Sendable (Int, [String: String]) -> Void,
        fallback: (@Sendable () -> AsyncThrowingStream<Data, Error>)? = nil
    ) -> AsyncThrowingStream<Data, Error>? {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        let proxyChoice = Self.resolveSystemProxy(for: host)
        let port = UInt16(url.port ?? 443)
        let key = PoolKey(accountID: accountID, revision: revision, host: host, port: port, proxy: proxyChoice)
        retireMismatchedProxyConnections(for: key)
        if case .fallbackToURLSession = proxyChoice {
            return nil
        }
        let method = (request.httpMethod ?? "POST").uppercased()
        let pathWithQuery = Self.requestPath(from: url)
        let body = request.httpBody ?? Data()
        let headerPairs = Self.buildHPACKHeaders(
            method: method,
            authority: port == 443 ? host : "\(host):\(port)",
            path: pathWithQuery,
            requestHeaders: request.allHTTPHeaderFields ?? [:],
            bodyCount: body.count
        )
        let endpointName = UpstreamDiagnostics.Endpoint.generate.rawValue
        let diagnostics = UpstreamDiagnostics(accountID: accountID, requestID: requestID)
        let streamTimeoutSeconds: TimeInterval = request.timeoutInterval > 0 ? request.timeoutInterval : 1_800
        let timeoutSecondsInt = max(1, Int(ceil(streamTimeoutSeconds)))

        return AsyncThrowingStream { continuation in
            let stateBox = StreamCancelBox(diagnostics: diagnostics)
            let driver = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                let started = ContinuousClock.now
                var reused = false
                do {
                    let (streamChannel, wasReused) = try await self.openStreamChannel(
                        for: key,
                        endpointName: endpointName,
                        started: started,
                        stateBox: stateBox,
                        continuation: continuation,
                        onResponseHeaders: onResponseHeaders
                    )
                    reused = wasReused

                    if !stateBox.attach(channel: streamChannel) {
                        streamChannel.eventLoop.execute {
                            guard streamChannel.isActive else { return }
                            streamChannel.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.cancel), promise: nil)
                            streamChannel.close(promise: nil)
                        }
                        return
                    }

                    // Send HTTP/2 HEADERS + DATA frames on the stream channel.
                    try await Self.writeRequest(headers: headerPairs, body: body, on: streamChannel)
                    stateBox.didSend()
                } catch is CancellationError {
                    if !stateBox.isTerminated {
                        continuation.finish(throwing: CancellationError())
                    }
                } catch HTTP2UpstreamError.nonHTTP2Negotiated(let proto) {
                    if let fallback {
                        stateBox.progress = .fallback
                        self.logger.debug("UpstreamNet", "\(diagnostics.prefix) 代理未启用 HTTP/2（\(proto)），已切换兼容连接")
                        do {
                            for try await chunk in fallback() {
                                try Task.checkCancellation()
                                continuation.yield(chunk)
                            }
                            continuation.finish()
                        } catch {
                            if !stateBox.isTerminated {
                                continuation.finish(throwing: error)
                            }
                        }
                    } else if !stateBox.isTerminated {
                        continuation.finish(throwing: HTTP2UpstreamError.nonHTTP2Negotiated(protocolName: proto))
                    }
                } catch {
                    if !stateBox.isTerminated {
                        let elapsedMs = Int(started.duration(to: .now).wholeMilliseconds)
                        self.logger.debug(
                            "UpstreamNet",
                            "\(diagnostics.prefix) 上游连接中断（\(stateBox.progress.rawValue)） endpoint=\(endpointName) reused=\(reused) elapsedMs=\(elapsedMs) err=\(error.localizedDescription)"
                        )
                        continuation.finish(throwing: error)
                    }
                }
            }
            let deadlineTask = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(streamTimeoutSeconds))
                } catch {
                    return
                }
                let timeoutError = HTTP2UpstreamError.requestTimeout(seconds: timeoutSecondsInt)
                if stateBox.triggerTimeout(continuation: continuation, error: timeoutError) {
                    self?.logger.warn(
                        "UpstreamNet",
                        "\(diagnostics.prefix) 上游传输超时（\(stateBox.progress.rawValue)） endpoint=\(endpointName) timeoutSec=\(timeoutSecondsInt)"
                    )
                    driver.cancel()
                }
            }
            continuation.onTermination = { _ in
                deadlineTask.cancel()
                driver.cancel()
                stateBox.cancel()
            }
        }
    }

    // MARK: - Connection Pooling & Dialing

    private func openStreamChannel(
        for key: PoolKey,
        endpointName: String,
        started: ContinuousClock.Instant,
        stateBox: StreamCancelBox,
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onResponseHeaders: @escaping @Sendable (Int, [String: String]) -> Void
    ) async throws -> (Channel, Bool) {
        for attempt in 0..<2 {
            let (conn, wasReused) = try await acquireConnection(for: key)
            try Task.checkCancellation()
            guard conn.beginStream() else {
                evictIfSame(conn)
                if attempt == 0 { continue }
                throw HTTP2UpstreamError.connectionClosed("上游 HTTP/2 连接已失效")
            }
            let handler = UpstreamStreamHandler(
                endpointName: endpointName,
                started: started,
                reusedConnection: wasReused,
                stateBox: stateBox,
                continuation: continuation,
                onResponseHeaders: onResponseHeaders
            )
            do {
                let streamChannel = try await conn.multiplexer.createStreamChannel { child in
                    child.pipeline.addHandler(handler)
                }.get()
                streamChannel.closeFuture.whenComplete { _ in
                    conn.endStream()
                }
                return (streamChannel, wasReused)
            } catch {
                conn.endStream()
                // Connection may have died while idle in pool; close it and retry once on a fresh HTTP/2 connection.
                evictIfSame(conn)
                conn.close()
                if attempt == 0 {
                    try Task.checkCancellation()
                    continue
                }
                throw error
            }
        }
        throw HTTP2UpstreamError.connectionClosed("无法建立上游 HTTP/2 流")
    }

    private func retireMismatchedProxyConnections(for key: PoolKey) {
        let toRetire = lock.withLock { () -> [PooledConnection] in
            var conns: [PooledConnection] = []
            let staleConnKeys = connections.keys.filter {
                $0.accountID == key.accountID && $0.host == key.host && $0.port == key.port && $0.proxy != key.proxy
            }
            for k in staleConnKeys {
                if let c = connections.removeValue(forKey: k) {
                    retiredConnections[ObjectIdentifier(c)] = c
                    conns.append(c)
                }
            }
            let staleDialKeys = inFlightConnects.keys.filter {
                $0.accountID == key.accountID && $0.host == key.host && $0.port == key.port && $0.proxy != key.proxy
            }
            for k in staleDialKeys {
                if let d = inFlightConnects.removeValue(forKey: k) {
                    d.invalidated = true
                    retiredDials[ObjectIdentifier(d)] = d
                }
            }
            return conns
        }
        for c in toRetire { c.retire(cancelInFlight: false) }
    }

    private func retireConnection(_ conn: PooledConnection) {
        lock.withLock {
            if connections[conn.key] === conn {
                connections.removeValue(forKey: conn.key)
            }
            if conn.channel.isActive {
                retiredConnections[ObjectIdentifier(conn)] = conn
            }
        }
        conn.retire(cancelInFlight: false)
    }

    private func evictIfSame(_ conn: PooledConnection) {
        lock.withLock {
            if connections[conn.key] === conn {
                connections.removeValue(forKey: conn.key)
            }
        }
    }

    private func removeConnection(_ conn: PooledConnection) {
        lock.withLock {
            if connections[conn.key] === conn {
                connections.removeValue(forKey: conn.key)
            }
            retiredConnections.removeValue(forKey: ObjectIdentifier(conn))
        }
    }

    private func acquireConnection(for key: PoolKey) async throws -> (PooledConnection, Bool) {
        let (existing, taskToAwait, staleToClose) = lock.withLock {
            () -> (PooledConnection?, Task<PooledConnection, Error>?, PooledConnection?) in
            var stale: PooledConnection?
            if let cached = connections[key] {
                if cached.isUsable {
                    return (cached, nil, nil)
                }
                connections.removeValue(forKey: key)
                stale = cached
            }
            if let inFlight = inFlightConnects[key], let task = inFlight.task {
                return (nil, task, stale)
            }
            let dial = InFlightDial(key: key)
            inFlightConnects[key] = dial
            let task = Task.detached(priority: .userInitiated) { [weak self] () throws -> PooledConnection in
                guard let self else { throw CancellationError() }
                do {
                    let conn = try await self.dialOnce(for: key)
                    let (discardConn, replacedPrevious, errorToThrow): (Bool, PooledConnection?, Error?) = self.lock.withLock {
                        let stillCurrent = (self.inFlightConnects[key] === dial)
                        if stillCurrent {
                            self.inFlightConnects.removeValue(forKey: key)
                        }
                        self.retiredDials.removeValue(forKey: ObjectIdentifier(dial))
                        if !stillCurrent || dial.invalidated || dial.cancelRequested || Task.isCancelled {
                            let err: Error = (dial.cancelRequested || Task.isCancelled)
                                ? CancellationError()
                                : HTTP2UpstreamError.connectionClosed("连接配置已失效")
                            return (true, nil, err)
                        }
                        guard conn.isUsable else {
                            return (true, nil, HTTP2UpstreamError.connectionClosed("上游 HTTP/2 连接建立后已断开"))
                        }
                        var previous: PooledConnection?
                        if let old = self.connections.updateValue(conn, forKey: key), old !== conn {
                            self.retiredConnections[ObjectIdentifier(old)] = old
                            previous = old
                        }
                        return (false, previous, nil)
                    }
                    replacedPrevious?.retire(cancelInFlight: false)
                    if discardConn {
                        conn.close()
                        throw errorToThrow ?? CancellationError()
                    }
                    return conn
                } catch {
                    self.lock.withLock {
                        if self.inFlightConnects[key] === dial {
                            self.inFlightConnects.removeValue(forKey: key)
                        }
                        self.retiredDials.removeValue(forKey: ObjectIdentifier(dial))
                    }
                    throw error
                }
            }
            dial.task = task
            return (nil, task, stale)
        }

        staleToClose?.close()
        if let existing {
            return (existing, true)
        }
        guard let task = taskToAwait else {
            throw HTTP2UpstreamError.connectionClosed("无法建立上游 HTTP/2 连接")
        }
        let conn = try await task.value
        return (conn, false)
    }

    private func dialOnce(for key: PoolKey) async throws -> PooledConnection {
        let proxyChoice = key.proxy
        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(secOptions, key.host)
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        // Advertise "h2" first and "http/1.1" second (RFC 7301 §3.2) so HTTP/1.1-only ALPN peers
        // complete TLS cleanly and trigger our URLSession fallback instead of failing TLS with alert 120.
        sec_protocol_options_add_tls_application_protocol(secOptions, "h2")
        sec_protocol_options_add_tls_application_protocol(secOptions, "http/1.1")

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 30
        tcpOptions.keepaliveInterval = 15
        tcpOptions.keepaliveCount = 3

        var connConfig = NIOHTTP2Handler.ConnectionConfiguration()
        connConfig.initialSettings = [
            HTTP2Setting(parameter: .maxConcurrentStreams, value: 64),
            HTTP2Setting(parameter: .initialWindowSize, value: 524_288)
        ]
        connConfig.targetWindowSize = 1_048_576
        connConfig.contentLengthValidation = .disabled

        var streamConfig = NIOHTTP2Handler.StreamConfiguration()
        streamConfig.targetWindowSize = 524_288

        let capturedConnConfig = connConfig
        let capturedStreamConfig = streamConfig
        let diagnostics = UpstreamDiagnostics(accountID: key.accountID)
        let pingHandler = HTTP2PingKeepaliveHandler(
            host: key.host, diagnostics: diagnostics,
            pingInterval: pingInterval,
            pingAckTimeout: pingAckTimeout
        )

        var bootstrap = NIOTSConnectionBootstrap(group: group)
            .connectTimeout(connectTimeout)
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            // Keep reading paused until ALPN is verified and NIOHTTP2Handler is attached so no
            // HTTP/2 preface is sent to non-h2 peers and no server SETTINGS frame is dropped.
            .channelOption(ChannelOptions.autoRead, value: false)
            .tcpOptions(tcpOptions)
            .tlsOptions(tlsOptions)

        if #available(iOS 17.0, *),let proxyConfig = Self.makeProxyConfiguration(for: proxyChoice) {
            bootstrap = bootstrap.configureNWParameters { params in
                let privacyContext = NWParameters.PrivacyContext(description: "GGGatewayUpstreamProxy")
                privacyContext.proxyConfigurations = [proxyConfig]
                params.setPrivacyContext(privacyContext)
            }
        }

        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: key.host, port: Int(key.port)).get()
        } catch ChannelError.connectTimeout {
            throw HTTP2UpstreamError.connectTimeout(host: key.host)
        }

        if Task.isCancelled {
            channel.close(promise: nil)
            throw CancellationError()
        }

        // Require explicit ALPN "h2" negotiation BEFORE attaching NIOHTTP2Handler or sending any preface;
        // missing or non-"h2" ALPN closes cleanly and falls back to URLSession.
        guard let meta = try? await channel.getMetadata(definition: NWProtocolTLS.definition).get() as? NWProtocolTLS.Metadata,
              let rawProto = sec_protocol_metadata_get_negotiated_protocol(meta.securityProtocolMetadata) else {
            channel.close(promise: nil)
            throw HTTP2UpstreamError.nonHTTP2Negotiated(protocolName: "none")
        }
        let negotiated = String(cString: rawProto)
        guard negotiated == "h2" else {
            channel.close(promise: nil)
            throw HTTP2UpstreamError.nonHTTP2Negotiated(protocolName: negotiated)
        }

        let mux: NIOHTTP2Handler.StreamMultiplexer
        do {
            mux = try await channel.configureHTTP2Pipeline(
                mode: .client,
                connectionConfiguration: capturedConnConfig,
                streamConfiguration: capturedStreamConfig
            ) { inboundChild in
                // Server push is not used; close unexpected inbound server streams cleanly.
                inboundChild.close()
            }.flatMap { mux in
                channel.pipeline.addHandler(pingHandler).flatMap {
                    channel.setOption(ChannelOptions.autoRead, value: true)
                }.map { mux }
            }.get()
        } catch {
            channel.close(promise: nil)
            throw error
        }

        if Task.isCancelled {
            channel.close(promise: nil)
            throw CancellationError()
        }

        let pooled = PooledConnection(key: key, channel: channel, multiplexer: mux, pingHandler: pingHandler)
        pingHandler.onConnectionDead = { [weak self, weak pooled] in
            guard let self, let pooled else { return }
            self.retireConnection(pooled)
        }
        channel.closeFuture.whenComplete { [weak self, weak pooled] _ in
            guard let self, let pooled else { return }
            pooled.retire(cancelInFlight: false)
            self.removeConnection(pooled)
        }
        logger.debug("UpstreamNet", "\(diagnostics.prefix) 已建立上游纯 TCP HTTP/2 连接 host=\(key.host) ping=30s")
        return pooled
    }

    // MARK: - Helpers

    private static func writeRequest(headers: HPACKHeaders, body: Data, on streamChannel: Channel) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            streamChannel.eventLoop.execute {
                guard streamChannel.isActive else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let headPayload = HTTP2Frame.FramePayload.headers(.init(headers: headers, endStream: body.isEmpty))
                if body.isEmpty {
                    streamChannel.writeAndFlush(headPayload).whenComplete { continuation.resume(with: $0) }
                    return
                }
                streamChannel.write(headPayload, promise: nil)
                let chunkSize = 65_536
                var offset = 0
                while offset < body.count {
                    let end = min(body.count, offset + chunkSize)
                    let isLast = end >= body.count
                    var buf = streamChannel.allocator.buffer(capacity: end - offset)
                    buf.writeBytes(body[offset..<end])
                    let dataPayload = HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(buf), endStream: isLast))
                    if isLast {
                        streamChannel.writeAndFlush(dataPayload).whenComplete { continuation.resume(with: $0) }
                    } else {
                        streamChannel.write(dataPayload, promise: nil)
                    }
                    offset = end
                }
            }
        }
    }

    private static func requestPath(from url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = components?.percentEncodedPath.isEmpty == false ? components!.percentEncodedPath : "/"
        if let query = components?.percentEncodedQuery, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return path
    }

    private static func buildHPACKHeaders(
        method: String,
        authority: String,
        path: String,
        requestHeaders: [String: String],
        bodyCount: Int
    ) -> HPACKHeaders {
        var headers = HPACKHeaders([
            (":method", method),
            (":scheme", "https"),
            (":authority", authority),
            (":path", path)
        ])
        for (rawName, value) in requestHeaders {
            let lower = rawName.lowercased()
            // Strip hop-by-hop headers, pseudo-headers, host, content-length, and accept-encoding
            // (omitting accept-encoding requests uncompressed streaming frames with zero gzip block buffering).
            if lower.hasPrefix(":")
                || lower == "host"
                || lower == "content-length"
                || lower == "accept-encoding"
                || lower == "connection"
                || lower == "keep-alive"
                || lower == "transfer-encoding"
                || lower == "proxy-connection"
                || lower == "upgrade" {
                continue
            }
            headers.add(name: lower, value: value)
        }
        if bodyCount > 0 || method == "POST" {
            headers.add(name: "content-length", value: String(bodyCount))
        }
        return headers
    }

    private static func resolveSystemProxy(for host: String) -> SystemProxyChoice {
        guard let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return .direct
        }
        if let exceptions = raw["ExceptionsList"] as? [String], hostMatchesExceptions(host, exceptions: exceptions) {
            return .direct
        }
        if (raw["ProxyAutoConfigEnable"] as? NSNumber)?.intValue == 1 {
            return .fallbackToURLSession
        }
        if (raw["HTTPSEnable"] as? NSNumber)?.intValue == 1,
           let pHost = raw["HTTPSProxy"] as? String, !pHost.isEmpty,
           let pPortNum = (raw["HTTPSPort"] as? NSNumber)?.intValue,
           let pPort = UInt16(exactly: pPortNum), pPort > 0 {
            if #available(iOS 17.0, *) {
                return .httpConnect(host: pHost, port: pPort)
            }
            return .fallbackToURLSession
        }
        if (raw["HTTPEnable"] as? NSNumber)?.intValue == 1,
           let pHost = raw["HTTPProxy"] as? String, !pHost.isEmpty,
           let pPortNum = (raw["HTTPPort"] as? NSNumber)?.intValue,
           let pPort = UInt16(exactly: pPortNum), pPort > 0 {
            if #available(iOS 17.0, *) {
                return .httpConnect(host: pHost, port: pPort)
            }
            return .fallbackToURLSession
        }
        if (raw["SOCKSEnable"] as? NSNumber)?.intValue == 1,
           let pHost = raw["SOCKSProxy"] as? String, !pHost.isEmpty,
           let pPortNum = (raw["SOCKSPort"] as? NSNumber)?.intValue,
           let pPort = UInt16(exactly: pPortNum), pPort > 0 {
            if #available(iOS 17.0, *) {
                return .socks5(host: pHost, port: pPort)
            }
            return .fallbackToURLSession
        }
        return .direct
    }
    @available(iOS 17.0, *)
    private static func makeProxyConfiguration(for choice: SystemProxyChoice) -> ProxyConfiguration? {
        switch choice {
        case .direct, .fallbackToURLSession:
            return nil
        case .httpConnect(let host, let port):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
            return ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        case .socks5(let host, let port):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
            return ProxyConfiguration(socksv5Proxy: endpoint)
        }
    }

    private static func hostMatchesExceptions(_ host: String, exceptions: [String]) -> Bool {
        let lowerHost = host.lowercased()
        for pattern in exceptions {
            let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if p.isEmpty { continue }
            if p == lowerHost { return true }
            if p.hasPrefix("*.") {
                let suffix = String(p.dropFirst())
                if lowerHost.hasSuffix(suffix) { return true }
            }
        }
        return false
    }

    // MARK: - Internal Supporting Boxes & Handlers

    private final class StreamCancelBox: @unchecked Sendable {
        enum Progress: String {
            case opening = "建立 HTTP/2 连接或打开流"
            case sending = "发送请求"
            case waiting = "等待上游首字节"
            case receiving = "接收上游响应"
            case fallback = "已切换 URLSession"
        }

        let diagnostics: UpstreamDiagnostics
        private var currentProgress = Progress.opening

        init(diagnostics: UpstreamDiagnostics) { self.diagnostics = diagnostics }

        var progress: Progress {
            get { lock.withLock { currentProgress } }
            set { lock.withLock { currentProgress = newValue } }
        }

        func didSend() {
            lock.withLock {
                // A server can send an early response while the request is still being written.
                if currentProgress == .sending { currentProgress = .waiting }
            }
        }

        private let lock = NSLock()
        private var terminated = false
        private var channel: Channel?

        var isTerminated: Bool {
            lock.withLock { terminated }
        }

        func attach(channel: Channel) -> Bool {
            lock.withLock {
                if terminated { return false }
                self.channel = channel
                if currentProgress == .opening { currentProgress = .sending }
                return true
            }
        }

        func cancel() {
            let ch = lock.withLock { () -> Channel? in
                terminated = true
                let c = channel
                channel = nil
                return c
            }
            Self.resetAndClose(ch)
        }

        func triggerTimeout(
            continuation: AsyncThrowingStream<Data, Error>.Continuation,
            error: HTTP2UpstreamError
        ) -> Bool {
            let (didTrigger, ch) = lock.withLock { () -> (Bool, Channel?) in
                if terminated { return (false, nil) }
                terminated = true
                let c = channel
                channel = nil
                return (true, c)
            }
            guard didTrigger else { return false }
            continuation.finish(throwing: error)
            Self.resetAndClose(ch)
            return true
        }

        private static func resetAndClose(_ ch: Channel?) {
            guard let ch else { return }
            ch.eventLoop.execute {
                guard ch.isActive else { return }
                ch.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.cancel), promise: nil)
                ch.close(promise: nil)
            }
        }
    }

    private final class HTTP2PingKeepaliveHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTP2Frame
        typealias OutboundOut = HTTP2Frame

        private let host: String
        private let diagnostics: UpstreamDiagnostics
        private let pingInterval: TimeAmount
        private let pingAckTimeout: TimeAmount
        private var pingCounter: UInt64 = 0
        private var pendingPingPayload: HTTP2PingData?
        private var pingTimer: RepeatedTask?
        private var ackTimeoutTask: Scheduled<Void>?
        var onConnectionDead: (@Sendable () -> Void)?

        init(host: String, diagnostics: UpstreamDiagnostics, pingInterval: TimeAmount, pingAckTimeout: TimeAmount) {
            self.diagnostics = diagnostics
            self.host = host
            self.pingInterval = pingInterval
            self.pingAckTimeout = pingAckTimeout
        }

        func channelActive(context: ChannelHandlerContext) {
            startPingLoop(context: context)
            context.fireChannelActive()
        }

        func handlerAdded(context: ChannelHandlerContext) {
            if context.channel.isActive {
                startPingLoop(context: context)
            }
        }

        private func startPingLoop(context: ChannelHandlerContext) {
            guard pingTimer == nil else { return }
            let channel = context.channel
            let ackTimeout = self.pingAckTimeout
            pingTimer = context.eventLoop.scheduleRepeatedTask(initialDelay: pingInterval, delay: pingInterval) { [weak self] _ in
                guard let self, channel.isActive else { return }
                self.pingCounter &+= 1
                let payload = HTTP2PingData(withInteger: self.pingCounter)
                self.pendingPingPayload = payload
                let frame = HTTP2Frame(streamID: .rootStream, payload: .ping(payload, ack: false))
                channel.writeAndFlush(frame, promise: nil)

                self.ackTimeoutTask?.cancel()
                self.ackTimeoutTask = channel.eventLoop.scheduleTask(in: ackTimeout) { [weak self] in
                    guard let self, self.pendingPingPayload == payload else { return }
                    DiagnosticLogger.shared.warn("UpstreamNet", "\(self.diagnostics.prefix) 上游 HTTP/2 PING 超时，正在关闭并重建连接 host=\(self.host)")
                    self.onConnectionDead?()
                    channel.close(promise: nil)
                }
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            switch frame.payload {
            case .ping(let pingData, let ack) where ack:
                if pendingPingPayload == pingData {
                    pendingPingPayload = nil
                    ackTimeoutTask?.cancel()
                    ackTimeoutTask = nil
                }
            case .goAway:
                onConnectionDead?()
            default:
                break
            }
            context.fireChannelRead(data)
        }

        func channelInactive(context: ChannelHandlerContext) {
            stopTimers()
            onConnectionDead?()
            context.fireChannelInactive()
        }

        func handlerRemoved(context: ChannelHandlerContext) {
            stopTimers()
        }

        private func stopTimers() {
            pingTimer?.cancel()
            pingTimer = nil
            ackTimeoutTask?.cancel()
            ackTimeoutTask = nil
            pendingPingPayload = nil
        }
    }

    private final class UpstreamStreamHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTP2Frame.FramePayload
        typealias OutboundOut = HTTP2Frame.FramePayload

        private let endpointName: String
        private let started: ContinuousClock.Instant
        private let reusedConnection: Bool
        private let stateBox: StreamCancelBox
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private let onResponseHeaders: @Sendable (Int, [String: String]) -> Void
        private var receivedHeaders = false
        private var statusCode = 200
        private var errorBody = Data()
        private var finished = false

        init(
            endpointName: String,
            started: ContinuousClock.Instant,
            reusedConnection: Bool,
            stateBox: StreamCancelBox,
            continuation: AsyncThrowingStream<Data, Error>.Continuation,
            onResponseHeaders: @escaping @Sendable (Int, [String: String]) -> Void
        ) {
            self.endpointName = endpointName
            self.started = started
            self.reusedConnection = reusedConnection
            self.stateBox = stateBox
            self.continuation = continuation
            self.onResponseHeaders = onResponseHeaders
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !finished else { return }
            let payload = unwrapInboundIn(data)
            switch payload {
            case .headers(let headerPayload):
                if !receivedHeaders {
                    receivedHeaders = true
                    statusCode = Int(headerPayload.headers.first(name: ":status") ?? "200") ?? 200
                    var headerMap: [String: String] = [:]
                    var setCookies: [String] = []
                    for (name, value, _) in headerPayload.headers {
                        if name.hasPrefix(":") { continue }
                        let lower = name.lowercased()
                        if lower == "set-cookie" {
                            setCookies.append(value)
                        } else if headerMap[name] == nil {
                            headerMap[name] = value
                        }
                    }
                    if !setCookies.isEmpty {
                        headerMap["Set-Cookie"] = setCookies.joined(separator: ", ")
                    }
                    stateBox.progress = .receiving
                    onResponseHeaders(statusCode, headerMap)
                }
                if headerPayload.endStream {
                    completeCleanly()
                }
            case .data(let dataPayload):
                if case .byteBuffer(var buf) = dataPayload.data, buf.readableBytes > 0,
                   let bytes = buf.readBytes(length: buf.readableBytes) {
                    if statusCode >= 200 && statusCode < 300 {
                        continuation.yield(Data(bytes))
                    } else if errorBody.count < 256 * 1024 {
                        errorBody.append(contentsOf: bytes)
                    }
                }
                if dataPayload.endStream {
                    completeCleanly()
                }
            case .rstStream(let code):
                fail(with: HTTP2UpstreamError.streamReset(code))
            default:
                break
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            fail(with: error)
            context.close(promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            if !finished {
                fail(with: HTTP2UpstreamError.connectionClosed("网络连接已中断。"))
            }
            context.fireChannelInactive()
        }

        private func completeCleanly() {
            guard !finished else { return }
            finished = true
            guard receivedHeaders else {
                continuation.finish(throwing: HTTP2UpstreamError.responseHeadersMissing)
                return
            }
            if statusCode < 200 || statusCode >= 300 {
                let rawText = String(data: errorBody, encoding: .utf8) ?? ""
                let failure = MakerSuiteHTTPError(statusCode: statusCode, rawBody: rawText)
                continuation.finish(throwing: MakerSuiteClient.UpstreamError.httpError(failure))
                return
            }
            continuation.finish()
        }

        private func fail(with error: Error) {
            guard !finished else { return }
            finished = true
            if !stateBox.isTerminated {
                let elapsedMs = Int(started.duration(to: .now).wholeMilliseconds)
                DiagnosticLogger.shared.debug(
                    "UpstreamNet",
                    "\(stateBox.diagnostics.prefix) 上游连接流中断（\(stateBox.progress.rawValue)） endpoint=\(endpointName) reused=\(reusedConnection) elapsedMs=\(elapsedMs) err=\(error.localizedDescription)"
                )
            }
            continuation.finish(throwing: error)
        }
    }
}
