import Foundation

enum AccountTier: String, Codable, CaseIterable, Sendable {
    case unknown
    case free
    case proTrial
    case pro
    case ultraTrial
    case ultra

    static let quotaTiers: [AccountTier] = [.free, .pro, .ultra]

    var isTrial: Bool {
        self == .proTrial || self == .ultraTrial
    }

    var quotaTier: AccountTier {
        switch self {
        case .pro, .proTrial: return .pro
        case .ultra, .ultraTrial: return .ultra
        case .free, .unknown: return .free
        }
    }

    var displayName: String {
        switch self {
        case .unknown: return "未知"
        case .free: return "Free"
        case .proTrial: return "ProTrial"
        case .pro: return "Pro"
        case .ultraTrial: return "UltraTrial"
        case .ultra: return "Ultra"
        }
    }

    init(rawOrLegacy value: String) {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "free", "plus": self = .free
        case "protrial", "pro_trial", "pro-trial": self = .proTrial
        case "pro": self = .pro
        case "ultratrial", "ultra_trial", "ultra-trial": self = .ultraTrial
        case "ultra": self = .ultra
        default: self = .unknown
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self.init(rawOrLegacy: raw)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    init(tierCode: Int, isPaid: Bool = true) {
        switch tierCode {
        case 0, 3: self = .free
        case 1: self = isPaid ? .pro : .proTrial
        case 2: self = isPaid ? .ultra : .ultraTrial
        default: self = .unknown
        }
    }

    func mergingHeaderTier(_ headerTier: AccountTier) -> AccountTier {
        guard headerTier != .unknown else { return self }
        if isTrial && quotaTier == headerTier.quotaTier { return self }
        return headerTier
    }

    static func parseBenefitTierResponse(_ raw: String) -> AccountTier? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.hasPrefix(")]}'")
            ? String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmed
        guard let parsed = try? JSONValue.parse(cleaned),
              let arr = parsed.arrayValue else {
            return nil
        }
        guard let first = arr.first, !first.isNull else {
            return .free
        }
        guard let code = first.intValue else {
            return nil
        }
        let isPaid: Bool
        if arr.count > 2, !arr[2].isNull {
            if let b = arr[2].boolValue {
                isPaid = b
            } else if let n = arr[2].intValue {
                isPaid = n != 0
            } else {
                isPaid = true
            }
        } else {
            isPaid = true
        }
        let tier = AccountTier(tierCode: code, isPaid: isPaid)
        return tier == .unknown ? nil : tier
    }

    init(headerValue: String) {
        switch headerValue.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "TIER0": self = .free
        case "TIER1": self = .pro
        case "TIER2": self = .ultra
        default: self = .unknown
        }
    }

    var headerValue: String? {
        switch self {
        case .pro, .proTrial: return "TIER1"
        case .ultra, .ultraTrial: return "TIER2"
        case .free, .unknown: return nil
        }
    }
}

enum SignerMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case waaBridge = "waa-bridge"
    case fullPage = "full-page"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .waaBridge: return "轻量 WAA 桥接"
        case .fullPage: return "完整网页兼容"
        }
    }
}

enum RoutingStrategy: String, Codable, CaseIterable, Identifiable, Sendable {
    case fillFirst = "fill-first"
    case roundRobin = "round-robin"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fillFirst: return "粘性调度"
        case .roundRobin: return "轮询调度"
        }
    }
}

enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

enum KeepAliveMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case silentAudio
    case pictureInPicture
    case location

    var id: Self { self }

    var displayName: String {
        switch self {
        case .silentAudio: return "无声音频"
        case .pictureInPicture: return "画中画"
        case .location: return "定位服务"
        }
    }
}

struct ProxyConfig: Codable, Equatable, Sendable {
    var port: UInt16 = 18080
    var bindIPv6Loopback: Bool = true
    var allowLANAccess: Bool = false
    var compatibleRoutes: Bool = true
    var sseKeepaliveEnabled: Bool = true
    var tunnelPreHeaderKeepaliveEnabled: Bool = true
    var cloudflareTunnelEnabled: Bool = false
    var cloudflareTunnelConnections: Int = 1
    var localAPIKey: String = ""
    var keepAliveEnabled: Bool = true
    var keepAliveMode: KeepAliveMode = .silentAudio
    var hasAcceptedLocationKeepAliveDisclosure = false
    var upstreamProxyHint: String = ""
    var retainInvocationHistory: Bool = true
    var invocationMaxStorageMB: Int = 100
    var invocationRetentionDays: Int = 30
    var retainRuntimeLogs: Bool = true
    var runtimeLogMaxStorageMB: Int = 100
    var runtimeLogRetentionDays: Int = 30
    var rawCaptureEnabled: Bool = false
    var rawCaptureMaxStorageMB: Int = 200
    var rawCaptureRetentionHours: Int = 168
    var routingStrategy: RoutingStrategy = .fillFirst
    var autoRetryEnabled: Bool = false
    var autoRetryCount: Int = 1
    var autoRetryIntervalMilliseconds: Int = 5_000
    var maxActiveWebViews: Int = 2
    var signerMode: SignerMode = .waaBridge
    var appearanceMode: AppAppearanceMode = .system

    static let `default` = ProxyConfig()
    static let autoRetryCountRange = 1...5
    static let autoRetryIntervalMillisecondsRange = 0...60_000
    static let activeWebViewRange = 1...4
    static let cloudflareTunnelConnectionsRange = 1...4

    enum CodingKeys: String, CodingKey {
        case port, bindIPv6Loopback, allowLANAccess, compatibleRoutes, localAPIKey, keepAliveEnabled
        case sseKeepaliveEnabled, tunnelPreHeaderKeepaliveEnabled, cloudflareTunnelEnabled, cloudflareTunnelConnections
        case keepAliveMode, hasAcceptedLocationKeepAliveDisclosure
        case upstreamProxyHint, rawCaptureEnabled
        case retainInvocationHistory, invocationMaxStorageMB, invocationRetentionDays
        case retainRuntimeLogs, runtimeLogMaxStorageMB, runtimeLogRetentionDays
        case rawCaptureMaxStorageMB, rawCaptureRetentionHours
        case routingStrategy, maxActiveWebViews, signerMode
        case autoRetryEnabled, autoRetryCount, autoRetryIntervalMilliseconds
        case appearanceMode
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 18080
        bindIPv6Loopback = try c.decodeIfPresent(Bool.self, forKey: .bindIPv6Loopback) ?? true
        allowLANAccess = try c.decodeIfPresent(Bool.self, forKey: .allowLANAccess) ?? false
        compatibleRoutes = try c.decodeIfPresent(Bool.self, forKey: .compatibleRoutes) ?? Self.default.compatibleRoutes
        sseKeepaliveEnabled = try c.decodeIfPresent(Bool.self, forKey: .sseKeepaliveEnabled) ?? Self.default.sseKeepaliveEnabled
        tunnelPreHeaderKeepaliveEnabled = try c.decodeIfPresent(Bool.self, forKey: .tunnelPreHeaderKeepaliveEnabled) ?? Self.default.tunnelPreHeaderKeepaliveEnabled
        cloudflareTunnelEnabled = try c.decodeIfPresent(Bool.self, forKey: .cloudflareTunnelEnabled) ?? Self.default.cloudflareTunnelEnabled
        let rawConnections = try c.decodeIfPresent(Int.self, forKey: .cloudflareTunnelConnections) ?? Self.default.cloudflareTunnelConnections
        cloudflareTunnelConnections = min(Self.cloudflareTunnelConnectionsRange.upperBound, max(Self.cloudflareTunnelConnectionsRange.lowerBound, rawConnections))
        localAPIKey = LocalAPIKey.normalized(try c.decodeIfPresent(String.self, forKey: .localAPIKey) ?? "")
        keepAliveEnabled = try c.decodeIfPresent(Bool.self, forKey: .keepAliveEnabled) ?? Self.default.keepAliveEnabled
        keepAliveMode = (try? c.decode(String.self, forKey: .keepAliveMode))
            .flatMap(KeepAliveMode.init(rawValue:)) ?? Self.default.keepAliveMode
        hasAcceptedLocationKeepAliveDisclosure = try c.decodeIfPresent(Bool.self, forKey: .hasAcceptedLocationKeepAliveDisclosure) ?? false
        upstreamProxyHint = try c.decodeIfPresent(String.self, forKey: .upstreamProxyHint) ?? ""
        retainInvocationHistory = try c.decodeIfPresent(Bool.self, forKey: .retainInvocationHistory) ?? true
        let invocationStorage = try c.decodeIfPresent(Int.self, forKey: .invocationMaxStorageMB) ?? Self.default.invocationMaxStorageMB
        invocationMaxStorageMB = min(1_024, max(1, invocationStorage))
        invocationRetentionDays = min(180, max(1, try c.decodeIfPresent(Int.self, forKey: .invocationRetentionDays) ?? 30))
        retainRuntimeLogs = try c.decodeIfPresent(Bool.self, forKey: .retainRuntimeLogs) ?? Self.default.retainRuntimeLogs
        runtimeLogMaxStorageMB = try c.decodeIfPresent(Int.self, forKey: .runtimeLogMaxStorageMB) ?? Self.default.runtimeLogMaxStorageMB
        runtimeLogRetentionDays = try c.decodeIfPresent(Int.self, forKey: .runtimeLogRetentionDays) ?? Self.default.runtimeLogRetentionDays
        rawCaptureEnabled = try c.decodeIfPresent(Bool.self, forKey: .rawCaptureEnabled) ?? false
        rawCaptureMaxStorageMB = try c.decodeIfPresent(Int.self, forKey: .rawCaptureMaxStorageMB) ?? Self.default.rawCaptureMaxStorageMB
        rawCaptureRetentionHours = try c.decodeIfPresent(Int.self, forKey: .rawCaptureRetentionHours) ?? Self.default.rawCaptureRetentionHours
        routingStrategy = (try? c.decode(String.self, forKey: .routingStrategy))
            .flatMap(RoutingStrategy.init(rawValue:)) ?? Self.default.routingStrategy
        autoRetryEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoRetryEnabled) ?? Self.default.autoRetryEnabled
        let retries = try c.decodeIfPresent(Int.self, forKey: .autoRetryCount) ?? Self.default.autoRetryCount
        autoRetryCount = min(Self.autoRetryCountRange.upperBound, max(Self.autoRetryCountRange.lowerBound, retries))

        let delay = try c.decodeIfPresent(Int.self, forKey: .autoRetryIntervalMilliseconds) ?? Self.default.autoRetryIntervalMilliseconds
        let delayRange = Self.autoRetryIntervalMillisecondsRange
        autoRetryIntervalMilliseconds = min(delayRange.upperBound, max(delayRange.lowerBound, delay))
        let savedWebViews = try c.decodeIfPresent(Int.self, forKey: .maxActiveWebViews) ?? 2
        maxActiveWebViews = min(Self.activeWebViewRange.upperBound, max(Self.activeWebViewRange.lowerBound, savedWebViews))
        signerMode = (try? c.decode(String.self, forKey: .signerMode))
            .flatMap(SignerMode.init(rawValue:)) ?? Self.default.signerMode
        appearanceMode = (try? c.decode(String.self, forKey: .appearanceMode))
            .flatMap(AppAppearanceMode.init(rawValue:)) ?? Self.default.appearanceMode
    }
}

struct AuthCookieRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(domain)|\(path)|\(name)" }
    let name: String
    let value: String
    let domain: String
    let path: String
    let expiresAt: TimeInterval?
    let isSecure: Bool
    let isHTTPOnly: Bool

    private func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return !expiresAt.isFinite || expiresAt <= now.timeIntervalSince1970
    }

    func isUsable(at now: Date) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isExpired(at: now)
    }

    func toHTTPCookie() -> HTTPCookie? {
        guard isUsable(at: Date()) else { return nil }
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path.isEmpty ? "/" : path
        ]
        if isSecure {
            props[.secure] = "TRUE"
        }
        if let expiresAt {
            props[.expires] = Date(timeIntervalSince1970: expiresAt)
        }
        return HTTPCookie(properties: props)
    }

    init(
        name: String,
        value: String,
        domain: String = ".google.com",
        path: String = "/",
        expiresAt: TimeInterval? = nil,
        isSecure: Bool = true,
        isHTTPOnly: Bool = false
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expiresAt = expiresAt
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
    }

    init(httpCookie: HTTPCookie) {
        self.name = httpCookie.name
        self.value = httpCookie.value
        self.domain = httpCookie.domain
        self.path = httpCookie.path
        self.expiresAt = httpCookie.expiresDate?.timeIntervalSince1970
        self.isSecure = httpCookie.isSecure
        self.isHTTPOnly = httpCookie.isHTTPOnly
    }
}

struct StoredSession: Codable, Equatable, Sendable {
    var cookies: [AuthCookieRecord] = []
    var apiKey: String = ""
    var authUserIndex: String = "0"
    var email: String = ""
    var templateHeaders: [String: String] = [:]
    var accountTier: AccountTier = .unknown
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case cookies, apiKey, authUserIndex, email, templateHeaders, accountTier, updatedAt
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cookies = try c.decodeIfPresent([AuthCookieRecord].self, forKey: .cookies) ?? []
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        authUserIndex = try c.decodeIfPresent(String.self, forKey: .authUserIndex) ?? "0"
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        templateHeaders = try c.decodeIfPresent([String: String].self, forKey: .templateHeaders) ?? [:]
        accountTier = (try? c.decode(String.self, forKey: .accountTier))
            .map(AccountTier.init(rawOrLegacy:)) ?? .unknown
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    var maskedEmail: String {
        Self.maskEmail(email)
    }

    static func maskEmail(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return String(trimmed.map { ($0 == "@" || $0 == ".") ? $0 : "*" })
    }

    var hasSAPISID: Bool { sapisidValues != nil }

    func invalidatesCredentialRevision(comparedTo previous: StoredSession) -> Bool {
        let changedEmail = !previous.email.isEmpty && !email.isEmpty
            && previous.email.caseInsensitiveCompare(email) != .orderedSame
        return changedEmail || (previous.hasSAPISID && !hasSAPISID)
    }

    mutating func replaceLoginCookies(_ records: [AuthCookieRecord], authUserIndex: UInt?, email: String? = nil) {
        let index = authUserIndex.map(String.init) ?? self.authUserIndex
        self = StoredSession()
        self.authUserIndex = index
        self.email = email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        cookies = records
        updatedAt = Date()
    }

    func effectiveCookies(
        for url: URL,
        fallbackHost: String = "alkalimakersuite-pa.clients6.google.com",
        now: Date = Date()
    ) -> [AuthCookieRecord] {
        let host = url.host ?? fallbackHost
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        return effectiveCookies(forHost: host, forPath: path, now: now)
    }

    func effectiveCookies(
        forHost targetHost: String = "alkalimakersuite-pa.clients6.google.com",
        forPath targetPath: String = "/",
        now: Date = Date()
    ) -> [AuthCookieRecord] {
        let host = targetHost.lowercased()
        let requestPath = Self.normalizedCookiePath(targetPath)

        let matching = cookies.filter { cookie in
            guard cookie.isUsable(at: now) else { return false }
            let dom = cookie.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !dom.isEmpty else { return false }
            let base = dom.hasPrefix(".") ? String(dom.dropFirst()) : dom
            guard host == base || host.hasSuffix("." + base) else { return false }
            let cookiePath = Self.normalizedCookiePath(cookie.path)
            return Self.pathMatches(cookiePath: cookiePath, requestPath: requestPath)
        }

        // 路径越精确优先；同路径下域名越精确优先；同域名下过期时间更晚优先（Session cookie 次之）
        let sorted = matching.sorted { a, b in
            let pa = Self.normalizedCookiePath(a.path).count
            let pb = Self.normalizedCookiePath(b.path).count
            if pa != pb { return pa > pb }
            let da = a.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let db = b.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let la = (da.hasPrefix(".") ? da.dropFirst() : da[...]).count
            let lb = (db.hasPrefix(".") ? db.dropFirst() : db[...]).count
            if la != lb { return la > lb }
            let ea = a.expiresAt.flatMap { $0 > 0 ? $0 : nil } ?? -.infinity
            let eb = b.expiresAt.flatMap { $0 > 0 ? $0 : nil } ?? -.infinity
            return ea > eb
        }

        var seen = Set<String>()
        var result: [AuthCookieRecord] = []
        for c in sorted where seen.insert(c.name).inserted {
            result.append(c)
        }
        return result
    }

    private static func normalizedCookiePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "/" }
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }

    private static func pathMatches(cookiePath: String, requestPath: String) -> Bool {
        if cookiePath == requestPath { return true }
        if cookiePath.hasSuffix("/") {
            return requestPath.hasPrefix(cookiePath)
        }
        return requestPath.hasPrefix(cookiePath + "/")
    }

    var sapisidValues: (sapisid: String, sapisid1p: String, sapisid3p: String)? {
        Self.sapisidValues(in: effectiveCookies())
    }

    struct ResponseCookieUpdate: Equatable, Sendable {
        let merged: [AuthCookieRecord]
        let applied: [HTTPCookie]
    }

    private static let sapisidCookieNames: Set<String> = [
        "SAPISID", "__Secure-1PAPISID", "__Secure-3PAPISID"
    ]

    static func isGoogleCookieDomain(_ domain: String) -> Bool {
        var d = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while d.hasPrefix(".") { d.removeFirst() }
        while d.hasSuffix(".") { d.removeLast() }
        guard !d.isEmpty else { return false }
        return d == "google.com" || d.hasSuffix(".google.com")
            || d == "gstatic.com" || d.hasSuffix(".gstatic.com")
            || d == "googleusercontent.com" || d.hasSuffix(".googleusercontent.com")
    }

    func hasUsableSAPISID(in candidateCookies: [AuthCookieRecord], now: Date = Date()) -> Bool {
        var candidate = self
        candidate.cookies = candidateCookies
        return Self.sapisidValues(in: candidate.effectiveCookies(now: now)) != nil
    }

    func mergingResponseCookies(_ incoming: [HTTPCookie], now: Date = Date()) -> ResponseCookieUpdate? {
        let googleCookies = incoming.filter { Self.isGoogleCookieDomain($0.domain) }
        guard !googleCookies.isEmpty else { return nil }
        let merged = WAAProtocol.mergeCookies(googleCookies, into: cookies, now: now)
        if !hasUsableSAPISID(in: cookies, now: now) || hasUsableSAPISID(in: merged, now: now) {
            return ResponseCookieUpdate(merged: merged, applied: googleCookies)
        }
        // Keep persisted session and WKHTTPCookieStore strictly consistent: drop only
        // SAPISID-wiping entries while still applying sibling rotated cookies from the response.
        let nonDestructive = googleCookies.filter { cookie in
            !(Self.sapisidCookieNames.contains(cookie.name) && !AuthCookieRecord(httpCookie: cookie).isUsable(at: now))
        }
        guard !nonDestructive.isEmpty else { return nil }
        let safeMerged = WAAProtocol.mergeCookies(nonDestructive, into: cookies, now: now)
        guard hasUsableSAPISID(in: safeMerged, now: now) else { return nil }
        return ResponseCookieUpdate(merged: safeMerged, applied: nonDestructive)
    }

    func acceptingSyncedCookies(_ records: [AuthCookieRecord], now: Date = Date()) -> [AuthCookieRecord]? {
        guard !records.isEmpty, records != cookies else { return nil }
        if hasUsableSAPISID(in: cookies, now: now) && !hasUsableSAPISID(in: records, now: now) {
            return nil
        }
        return records
    }

    static func sapisidValues(in cookies: [AuthCookieRecord]) -> (sapisid: String, sapisid1p: String, sapisid3p: String)? {
        let baseCookie = cookies.first { $0.name == "SAPISID" }?.value
        let firstParty = cookies.first { $0.name == "__Secure-1PAPISID" }?.value
        let thirdParty = cookies.first { $0.name == "__Secure-3PAPISID" }?.value
        guard let base = baseCookie ?? firstParty ?? thirdParty else { return nil }
        return (base, firstParty ?? base, thirdParty ?? base)
    }
}

struct CooldownEntry: Codable, Equatable, Sendable {
    let until: Date
    let reason: String
}

struct AccountProfile: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var label: String
    var isEnabled: Bool = true
    var session: StoredSession = StoredSession()
    var modelCatalogRevision: UUID?
    var cooldowns: [String: CooldownEntry] = [:]
    var cooldownClearedAt: Date?
    var lastUsedAt: Date?
    var successCount: Int = 0
    var failureCount: Int = 0
    var verificationRequiredMessage: String?
    var loginRequired: Bool?

    var hasUsableLogin: Bool { session.hasSAPISID && loginRequired != true }

    mutating func resetLoginRestrictions() {
        loginRequired = nil
        verificationRequiredMessage = nil
        cooldowns.removeAll()
        cooldownClearedAt = Date()
    }

    func activeCooldown(for upstreamModel: String, now: Date = Date()) -> CooldownEntry? {
        if let global = cooldowns["*"], global.until > now {
            return global
        }
        if !upstreamModel.isEmpty, let scoped = cooldowns[upstreamModel], scoped.until > now {
            return scoped
        }
        return nil
    }

    func activeModelCooldowns(now: Date = Date()) -> [(model: String, entry: CooldownEntry)] {
        cooldowns
            .filter { $0.key != "*" && $0.value.until > now }
            .map { (model: $0.key, entry: $0.value) }
            .sorted { $0.model < $1.model }
    }

    func isAccountAvailable(now: Date = Date()) -> Bool {
        isEnabled && hasUsableLogin && verificationRequiredMessage == nil
            && activeCooldown(for: "", now: now) == nil
    }

    mutating func pruneExpiredCooldowns(now: Date = Date()) {
        cooldowns = cooldowns.filter { $0.value.until > now }
    }

    func supportsTierPriority(for upstreamModel: String) -> Bool {
        let tier = session.accountTier
        if tier == .unknown { return true }
        switch upstreamModel {
        case "gemini-4-neon":
            return tier == .pro || tier == .ultra
        case "gemini-3.1-pro-preview":
            return tier == .pro || tier == .proTrial || tier == .ultra || tier == .ultraTrial
        case "gemini-4-carbon":
            return tier == .ultra
        default:
            return true
        }
    }
}

extension AccountProfile {
    private enum CodingKeys: String, CodingKey {
        case id, label, isEnabled, session, modelCatalogRevision
        case cooldowns, cooldownClearedAt, lastUsedAt, successCount, failureCount, verificationRequiredMessage, loginRequired
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? "账号"
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        session = try c.decodeIfPresent(StoredSession.self, forKey: .session) ?? StoredSession()
        modelCatalogRevision = try c.decodeIfPresent(UUID.self, forKey: .modelCatalogRevision)
        cooldowns = try c.decodeIfPresent([String: CooldownEntry].self, forKey: .cooldowns) ?? [:]
        cooldownClearedAt = try c.decodeIfPresent(Date.self, forKey: .cooldownClearedAt)
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        successCount = try c.decodeIfPresent(Int.self, forKey: .successCount) ?? 0
        failureCount = try c.decodeIfPresent(Int.self, forKey: .failureCount) ?? 0
        verificationRequiredMessage = try c.decodeIfPresent(String.self, forKey: .verificationRequiredMessage)
        loginRequired = try c.decodeIfPresent(Bool.self, forKey: .loginRequired)
    }
}

struct AccountPoolState: Codable, Equatable, Sendable {
    var accounts: [AccountProfile] = []
    var regionPauseMessage: String?

    @discardableResult
    mutating func moveAccounts(from indices: IndexSet, to destination: Int) -> Bool {
        guard !indices.isEmpty, indices.allSatisfy(accounts.indices.contains),
              (0...accounts.count).contains(destination) else { return false }
        let moved = indices.map { accounts[$0] }
        var updated = accounts.enumerated().compactMap { indices.contains($0.offset) ? nil : $0.element }
        let index = destination - indices.prefix { $0 < destination }.count
        updated.insert(contentsOf: moved, at: index)
        guard updated.map(\.id) != accounts.map(\.id) else { return false }
        accounts = updated
        return true
    }
}

extension AccountPoolState {
    private enum CodingKeys: String, CodingKey {
        case accounts, regionPauseMessage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decodeIfPresent([AccountProfile].self, forKey: .accounts) ?? []
        regionPauseMessage = try c.decodeIfPresent(String.self, forKey: .regionPauseMessage)
    }
}

struct ModelTierPolicy: Hashable, Sendable {
    let minimumTier: AccountTier?
    let requiresPaidPlan: Bool

    func allows(tier: AccountTier) -> Bool {
        guard tier != .unknown else { return true }
        if requiresPaidPlan && tier.isTrial { return false }
        guard let minimumTier else { return true }
        switch minimumTier.quotaTier {
        case .ultra:
            return tier == .ultra || tier == .ultraTrial
        case .pro:
            return tier == .pro || tier == .proTrial || tier == .ultra || tier == .ultraTrial
        default:
            return true
        }
    }

    var requiredDisplayLabel: String? {
        guard let minimumTier else { return nil }
        return requiresPaidPlan ? "需付费 \(minimumTier.displayName)" : "需 \(minimumTier.displayName)"
    }
}

struct PlaygroundModelSpec: Identifiable, Hashable, Sendable {
    var id: String { displayModel }
    let displayModel: String
    let upstreamModel: String
    let thinkingLevel: String?
    var catalogAccountIDs: Set<UUID> = []
    var minimumTier: AccountTier? = nil
    var requiresPaidPlan: Bool = false
    var accountPolicies: [UUID: ModelTierPolicy] = [:]
    var defaultOutputTokenLimit: Int64?
    var continuedOutputTokenLimit: Int64?
    var supportedThinkingLevels: [String]?

    var defaultPolicy: ModelTierPolicy {
        ModelTierPolicy(minimumTier: minimumTier, requiresPaidPlan: requiresPaidPlan)
    }

    func policy(for accountID: UUID) -> ModelTierPolicy {
        accountPolicies[accountID] ?? defaultPolicy
    }

    func allows(_ account: AccountProfile) -> Bool {
        policy(for: account.id).allows(tier: account.session.accountTier)
    }

    func allows(tier: AccountTier) -> Bool {
        defaultPolicy.allows(tier: tier)
    }

    var requiredTierDisplayLabel: String? {
        defaultPolicy.requiredDisplayLabel
    }

    func requiredTierDisplayLabel(for accountID: UUID) -> String? {
        policy(for: accountID).requiredDisplayLabel ?? requiredTierDisplayLabel
    }

    var effectiveThinkingLevels: [String] {
        let raw = supportedThinkingLevels ?? PlaygroundModelCatalog.fallbackThinkingLevels(for: upstreamModel)
        let allowed = Set(raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() })
        return PlaygroundCatalogModel.canonicalThinkingLevels.filter { allowed.contains($0) }
    }

    var supportsThinkingLevelControl: Bool {
        !effectiveThinkingLevels.isEmpty
    }

    func supportsThinkingLevel(_ level: String) -> Bool {
        effectiveThinkingLevels.contains(level.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    func clampThinkingLevel(_ level: String) -> String? {
        let supported = effectiveThinkingLevels
        guard !supported.isEmpty else { return nil }
        let normalized = level.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if supported.contains(normalized) { return normalized }
        guard let rank = PlaygroundModelCatalog.thinkingLevelRank(normalized) else { return nil }
        let ranked = supported.compactMap { candidate in
            PlaygroundModelCatalog.thinkingLevelRank(candidate).map { (candidate, $0) }
        }
        guard let lowest = ranked.first, let highest = ranked.last else { return nil }
        if rank < lowest.1 { return lowest.0 }
        if rank > highest.1 { return highest.0 }
        return ranked.min { abs($0.1 - rank) < abs($1.1 - rank) }?.0
    }
}

enum PlaygroundModelCatalog {
    struct BaseSpec: Identifiable, Hashable, Sendable {
        var id: String { displayModel }
        let displayModel: String
        let upstreamModel: String
        let baseModelID: Int
        var thinkingLevels: [String] { PlaygroundModelCatalog.fallbackThinkingLevels(for: upstreamModel) }
    }

    static let baseModels: [BaseSpec] = [
        BaseSpec(displayModel: "pg-gemini-3-flash-preview", upstreamModel: "gemini-3-flash-preview", baseModelID: 3001),
        BaseSpec(displayModel: "pg-gemini-3.1-flash-lite", upstreamModel: "gemini-3.1-flash-lite", baseModelID: 3002),
        BaseSpec(displayModel: "pg-gemini-3.1-pro-preview", upstreamModel: "gemini-3.1-pro-preview", baseModelID: 3003),
        BaseSpec(displayModel: "pg-gemini-3.5-flash-lite", upstreamModel: "gemini-3.5-flash-lite", baseModelID: 3005),
        BaseSpec(displayModel: "pg-gemini-3.6-flash", upstreamModel: "gemini-3.6-flash", baseModelID: 3006),
        BaseSpec(displayModel: "pg-gemini-3.8-flash", upstreamModel: "gemini-3.8-flash", baseModelID: 3008),
        BaseSpec(displayModel: "pg-gemini-4-carbon", upstreamModel: "gemini-4-carbon", baseModelID: 3010),
        BaseSpec(displayModel: "pg-gemini-4-hydrogen", upstreamModel: "gemini-4-hydrogen", baseModelID: 3011),
        BaseSpec(displayModel: "pg-gemini-4-neon", upstreamModel: "gemini-4-neon", baseModelID: 3012),
        BaseSpec(displayModel: "pg-gemini-helium", upstreamModel: "gemini-helium", baseModelID: 3013)
    ]

    static let thinkingSuffixes: [(suffix: String, level: String)] = [
        ("-minimal", "MINIMAL"),
        ("-low", "LOW"),
        ("-medium", "MEDIUM"),
        ("-high", "HIGH"),
        ("-xhigh", "XHIGH")
    ]

    static func thinkingLevelRank(_ level: String) -> Int? {
        switch level.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "MINIMAL": return 0
        case "LOW": return 1
        case "MEDIUM": return 2
        case "HIGH": return 3
        case "XHIGH": return 4
        case "MAX": return 5
        default: return nil
        }
    }

    static func fallbackThinkingLevels(for upstreamModel: String) -> [String] {
        let lower = upstreamModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "gemini-helium":
            return ["MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"]
        case "gemini-4-hydrogen", "gemini-4-neon":
            return ["LOW", "MEDIUM", "HIGH", "XHIGH"]
        case "gemini-3-flash-preview", "gemini-3.1-flash-lite", "gemini-3.5-flash-lite", "gemini-3.6-flash":
            return ["MINIMAL", "LOW", "MEDIUM", "HIGH"]
        default:
            if lower.hasPrefix("gemini-3") || lower.hasPrefix("gemini-4") {
                return ["LOW", "MEDIUM", "HIGH"]
            }
            return []
        }
    }

    static func supportsXHighThinking(_ upstreamModel: String) -> Bool {
        fallbackThinkingLevels(for: upstreamModel).contains("XHIGH")
    }

    static func supportsThinkingLevelControl(_ upstreamModel: String) -> Bool {
        !fallbackThinkingLevels(for: upstreamModel).isEmpty
    }

    static func supportsThinkingVariant(_ level: String, for upstreamModel: String) -> Bool {
        let normalized = level.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return fallbackThinkingLevels(for: upstreamModel).contains(normalized)
    }

    private struct ParsedModelName {
        let displayModel: String
        let baseName: String
        let upstreamModel: String
        let thinkingLevel: String?
    }

    static func isExcludedAlias(_ upstreamModel: String) -> Bool {
        upstreamModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("-latest")
    }

    static func canonicalUpstreamModel(_ rawName: String) -> String {
        parseModelName(rawName)?.upstreamModel ?? rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canonicalDisplayModel(_ rawName: String) -> String {
        let upstream = canonicalUpstreamModel(rawName)
        guard !upstream.isEmpty else { return "" }
        return upstream.hasPrefix("pg-") ? upstream : "pg-\(upstream)"
    }

    private static func parseModelName(_ rawName: String) -> ParsedModelName? {
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("models/") {
            name = String(name.dropFirst("models/".count))
        }
        guard !name.isEmpty else { return nil }

        let originalDisplay = name
        var thinkingLevel: String?
        for item in thinkingSuffixes where name.hasSuffix(item.suffix) {
            thinkingLevel = item.level
            name = String(name.dropLast(item.suffix.count))
            break
        }

        let upstreamModel = name.hasPrefix("pg-") ? String(name.dropFirst(3)) : name
        guard !upstreamModel.isEmpty else { return nil }
        return ParsedModelName(
            displayModel: originalDisplay,
            baseName: name,
            upstreamModel: upstreamModel,
            thinkingLevel: thinkingLevel
        )
    }

    private static func isBuiltInModelName(_ baseName: String) -> Bool {
        baseModels.contains(where: {
            $0.displayModel == baseName || $0.upstreamModel == baseName
        })
    }

    static func builtInMinimumTier(for upstreamModel: String) -> AccountTier? {
        switch canonicalUpstreamModel(upstreamModel) {
        case "gemini-4-neon", "gemini-3.1-pro-preview": return .pro
        case "gemini-4-carbon": return .ultra
        default: return nil
        }
    }

    static func builtInRequiresPaidPlan(for upstreamModel: String) -> Bool {
        switch canonicalUpstreamModel(upstreamModel) {
        case "gemini-4-neon", "gemini-4-carbon": return true
        default: return false
        }
    }

    static func resolve(_ rawName: String, catalogModels: [PlaygroundCatalogModel]) -> PlaygroundModelSpec? {
        guard let parsed = parseModelName(rawName),
              !isExcludedAlias(parsed.upstreamModel),
              let model = catalogModels.first(where: { $0.upstreamModel == parsed.upstreamModel }) else {
            return nil
        }
        if let level = parsed.thinkingLevel, !model.supportsThinkingVariant(level) {
            return nil
        }
        return PlaygroundModelSpec(
            displayModel: parsed.displayModel,
            upstreamModel: parsed.upstreamModel,
            thinkingLevel: parsed.thinkingLevel,
            minimumTier: model.minimumTier,
            requiresPaidPlan: model.requiresPaidPlan,
            defaultOutputTokenLimit: model.outputTokenLimit,
            continuedOutputTokenLimit: model.continuedOutputTokenLimit,
            supportedThinkingLevels: model.effectiveThinkingLevels
        )
    }

    static func resolve(_ rawName: String, discoveredEntries: [PlaygroundCatalogEntry]) -> PlaygroundModelSpec? {
        guard let parsed = parseModelName(rawName), !isExcludedAlias(parsed.upstreamModel) else { return nil }
        if let entry = discoveredEntries.first(where: { $0.model.upstreamModel == parsed.upstreamModel }) {
            if entry.requiredTier != nil, !isBuiltInModelName(parsed.baseName) {
                return nil
            }
            if let level = parsed.thinkingLevel, !entry.model.supportsThinkingVariant(level) {
                return nil
            }
            return PlaygroundModelSpec(
                displayModel: parsed.displayModel,
                upstreamModel: parsed.upstreamModel,
                thinkingLevel: parsed.thinkingLevel,
                catalogAccountIDs: entry.requiredTier == nil ? entry.accountIDs : [],
                minimumTier: entry.requiredTier ?? entry.model.minimumTier,
                requiresPaidPlan: entry.model.requiresPaidPlan,
                accountPolicies: entry.accountPolicies,
                defaultOutputTokenLimit: entry.model.outputTokenLimit,
                continuedOutputTokenLimit: entry.model.continuedOutputTokenLimit,
                supportedThinkingLevels: entry.model.effectiveThinkingLevels
            )
        }
        return resolve(rawName)
    }

    static func resolve(_ rawName: String, availableModels: Set<String>? = nil) -> PlaygroundModelSpec? {
        guard let parsed = parseModelName(rawName), !isExcludedAlias(parsed.upstreamModel) else { return nil }
        if let availableModels {
            guard availableModels.contains(parsed.upstreamModel) else { return nil }
        } else {
            guard isBuiltInModelName(parsed.baseName) else { return nil }
        }
        if let level = parsed.thinkingLevel, !supportsThinkingVariant(level, for: parsed.upstreamModel) {
            return nil
        }

        let fallbackLimits = fallbackContinuationLimits(for: parsed.upstreamModel)
        return PlaygroundModelSpec(
            displayModel: parsed.displayModel,
            upstreamModel: parsed.upstreamModel,
            thinkingLevel: parsed.thinkingLevel,
            minimumTier: builtInMinimumTier(for: parsed.upstreamModel),
            requiresPaidPlan: builtInRequiresPaidPlan(for: parsed.upstreamModel),
            defaultOutputTokenLimit: fallbackLimits?.defaultLimit,
            continuedOutputTokenLimit: fallbackLimits?.totalLimit,
            supportedThinkingLevels: fallbackThinkingLevels(for: parsed.upstreamModel)
        )
    }

    private static func fallbackContinuationLimits(for model: String) -> (defaultLimit: Int64, totalLimit: Int64)? {
        switch model {
        case "gemini-4-carbon": return (32_768, 1_048_576)
        case "gemini-4-neon", "gemini-4-hydrogen", "gemini-helium": return (65_536, 1_048_576)
        default: return nil
        }
    }

    static func listDisplayModels(for tier: AccountTier) -> [String] {
        var out: [String] = []
        for spec in baseModels {
            switch spec.upstreamModel {
            case "gemini-4-neon":
                if tier != .unknown && tier != .pro && tier != .ultra { continue }
            case "gemini-3.1-pro-preview":
                if tier != .unknown && tier != .pro && tier != .proTrial && tier != .ultra && tier != .ultraTrial { continue }
            case "gemini-4-carbon":
                if tier != .unknown && tier != .ultra { continue }
            default:
                break
            }
            out.append(spec.displayModel)
        }
        return out
    }
}

enum APIProtocolKind: String, Codable, Sendable {
    case openAI = "OpenAI"
    case gemini = "Gemini"
    case debug = "Debug"
}

enum RequestStatus: String, Codable, Sendable {
    case active
    case success
    case error
    case cancelled
}
