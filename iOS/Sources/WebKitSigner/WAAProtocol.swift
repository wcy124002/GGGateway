import CryptoKit
import Foundation

struct WAASessionChallenge: Equatable, Sendable {
    let challengeID: String
    let inlineScript: String
    let scriptURL: URL?
    let scriptDigest: String
    let bytecode: String
    let entryGlobal: String
    let bootstrapPayload: String
}

struct WAABootstrapFlags: Equatable, Sendable {
    let ids: [Double]
    let buckets: [Int]
    let persistedToken: String?
}

struct WAACookieBatch: Equatable, Sendable {
    let url: URL
    let headers: [String: String]
}

struct WAAPageMetadata: Equatable, Sendable {
    let apiKey: String
    let email: String
    let authUserIndex: String?
    let finalURL: URL
    let cookieBatches: [WAACookieBatch]
}

struct WAAPendingTermsAcceptance: Equatable, Sendable {
    let primaryVersion: Int64
    let secondaryVersion: Int64?
    let surface: Int64

    var signingPlaintext: String {
        "accept_terms \(primaryVersion) \(secondaryVersion ?? 0) 0 \(surface)"
    }

    var signingDigest: String {
        WAAProtocol.sha256Hex(signingPlaintext)
    }

    func payloadData(proof: String? = nil) -> Data? {
        WAAProtocol.encodeTermsAcceptancePayload(
            primaryVersion: primaryVersion,
            secondaryVersion: secondaryVersion,
            surface: surface,
            proof: proof
        )
    }
}

struct WAALoggingContextResult: Sendable {
    let extensionHeader: String
    let pendingTerms: WAAPendingTermsAcceptance?
    let responseHeaders: [String: String]
}

enum WAAError: LocalizedError, Equatable {
    case notSignedIn
    case authRequired(String)
    case verificationRequired(String)
    case unsupportedRegion(String)
    case invalidChallenge(String)
    case scriptDigestMismatch(expected: String, actual: String)
    case httpFailure(endpoint: String, statusCode: Int, message: String)
    case vmFailure(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "该账号尚未登录 Google AI Studio，请先网页登录或导入 Cookie。"
        case .authRequired(let message):
            return message
        case .verificationRequired(let message):
            return message
        case .unsupportedRegion(let message):
            return message
        case .invalidChallenge(let detail):
            return "WAA Challenge 解析失败：\(detail)"
        case .scriptDigestMismatch(let expected, let actual):
            return "WAA 解释器摘要校验失败（期望 \(expected.prefix(12))，实际 \(actual.prefix(12))）。"
        case .httpFailure(let endpoint, let code, let message):
            return "\(endpoint) 返回 HTTP \(code)：\(message)"
        case .vmFailure(let detail):
            return detail
        }
    }
}

enum WAAProtocol {
    static let createURL = URL(string: "https://waa-pa.clients6.google.com/$rpc/google.internal.waa.v1.Waa/Create")!
    static let loggingContextURL = URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/google.internal.alkali.applications.makersuite.v1.MakerSuiteService/GetLoggingContext")!
    static let acceptTermsURL = URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/google.internal.alkali.applications.makersuite.v1.MakerSuiteService/AcceptTerms")!

    static let requestKey = "lmnUSbltwc5ULv48iKLX"
    static let waaAPIKey = "AIzaSyBGb5fGAyC-pRcRU6MUHb__b_vKha71HRE"
    static let vmLifetime: TimeInterval = 12 * 3600

    private static let termsUserSlot = 0
    private static let termsPrimaryVersionSlot = 2
    private static let termsAcceptedSlot = 5
    private static let termsSecondaryVersionSlot = 6
    private static let termsSurfaceSlot = 8
    private static let termsProofSlot = 11

    static func makeVisitToken() -> String {
        let raw = Data(UUID().uuidString.lowercased().utf8)
        return "v1_\(raw.base64EncodedString())"
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Base64URL(_ data: Data) -> String {
        Data(SHA256.hash(data: data))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func stripXSSIPrefix(_ data: Data) -> Data {
        guard var text = String(data: data, encoding: .utf8) else { return data }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(")]}'") {
            text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Data(text.utf8)
    }

    static func decodedChallengeText(_ raw: Data) -> String {
        let cleaned = stripXSSIPrefix(raw)
        if let root = try? JSONValue.parse(cleaned),
           let outer = root.arrayValue,
           outer.count > 1,
           let encoded = outer[1].stringValue, !encoded.isEmpty,
           let decoded = Data(base64Encoded: encoded) {
            let shifted = Data(decoded.map { $0 &+ 97 })
            if let text = String(data: shifted, encoding: .utf8), !text.isEmpty {
                return text
            }
        }
        return String(decoding: cleaned, as: UTF8.self)
    }

    static func parseChallenge(_ raw: Data) throws -> WAASessionChallenge {
        let cleaned = stripXSSIPrefix(raw)
        guard let root = try? JSONValue.parse(cleaned), let outer = root.arrayValue else {
            throw WAAError.invalidChallenge("响应不是 JSON 数组")
        }

        let fields: [JSONValue]
        if outer.count > 1, let encoded = outer[1].stringValue, !encoded.isEmpty {
            guard let decoded = Data(base64Encoded: encoded) else {
                throw WAAError.invalidChallenge("Challenge Base64 无效")
            }
            let shifted = Data(decoded.map { $0 &+ 97 })
            guard let inner = try? JSONValue.parse(shifted), let arr = inner.arrayValue else {
                throw WAAError.invalidChallenge("解码后的 Challenge 不是 JSON 数组")
            }
            fields = arr
        } else if let plain = outer.first?.arrayValue, !plain.isEmpty {
            fields = plain
        } else {
            throw WAAError.invalidChallenge("响应缺少 Challenge 载荷")
        }

        guard fields.count >= 6 else {
            throw WAAError.invalidChallenge("Challenge 字段数量不足（\(fields.count)）")
        }

        let challengeID = fields[0].stringValue ?? ""
        let inlineScript = firstNonEmptyString(in: fields[1])
        let rawPath = firstNonEmptyString(in: fields[2])
        let scriptURL: URL?
        if !rawPath.isEmpty {
            let normalized = rawPath.hasPrefix("https:") ? rawPath : "https:" + rawPath
            scriptURL = URL(string: normalized)
        } else {
            scriptURL = nil
        }
        let scriptDigest = fields[3].stringValue ?? ""
        let bytecode = fields[4].stringValue ?? ""
        let entryGlobal = fields[5].stringValue ?? ""
        let bootstrapPayload = fields.count > 7 ? (fields[7].stringValue ?? "") : ""

        guard !scriptDigest.isEmpty, !bytecode.isEmpty, !entryGlobal.isEmpty else {
            throw WAAError.invalidChallenge("Challenge 缺少解释器摘要、程序或全局入口名")
        }

        return WAASessionChallenge(
            challengeID: challengeID,
            inlineScript: inlineScript,
            scriptURL: scriptURL,
            scriptDigest: scriptDigest,
            bytecode: bytecode,
            entryGlobal: entryGlobal,
            bootstrapPayload: bootstrapPayload
        )
    }

    static func decodeBootstrapFlags(_ rawPayload: String) -> WAABootstrapFlags {
        let trimmed = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = try? JSONValue.parse(trimmed),
              let root = parsed.arrayValue else {
            return WAABootstrapFlags(ids: [], buckets: [], persistedToken: nil)
        }

        let persistedToken = root.count > 4 ? root[4].stringValue.flatMap { $0.isEmpty ? nil : $0 } : nil
        let rawPairs = root.count > 5 ? (root[5].arrayValue ?? []) : []
        let pairs: [(id: Double, bucket: Int)] = rawPairs.compactMap { entry in
            guard let tuple = entry.arrayValue, tuple.count >= 2,
                  let id = tuple[0].doubleValue,
                  let rank = tuple[1].doubleValue else {
                return nil
            }
            return (id, rank <= 53 ? 1 : 2)
        }
        let ordered = pairs.filter { $0.bucket == 1 } + pairs.filter { $0.bucket == 2 }
        return WAABootstrapFlags(
            ids: ordered.map(\.id),
            buckets: ordered.map(\.bucket),
            persistedToken: persistedToken
        )
    }

    static func serializeLoggingContextExtension(_ raw: Data) throws -> Data {
        let cleaned = stripXSSIPrefix(raw)
        guard let parsed = try? JSONValue.parse(cleaned), let fields = parsed.arrayValue else {
            throw WAAError.invalidChallenge("GetLoggingContext 响应不是 JSON 数组")
        }
        var out = Data()
        for (index, item) in fields.enumerated() {
            let fieldNumber = UInt64(index + 1)
            switch item {
            case .null:
                continue
            case .string(let text):
                writeBytesField(fieldNumber, Data(text.utf8), to: &out)
            case .bool(let flag):
                writeVarintField(fieldNumber, flag ? 1 : 0, to: &out)
            case .int(let value):
                writeVarintField(fieldNumber, UInt64(bitPattern: value), to: &out)
            case .double(let number):
                guard let integer = Int64(exactly: number) else {
                    throw WAAError.invalidChallenge("GetLoggingContext 包含非整型数值字段（位置 \(fieldNumber)）")
                }
                writeVarintField(fieldNumber, UInt64(bitPattern: integer), to: &out)
            default:
                continue
            }
        }
        return out
    }

    static func parsePendingTerms(from raw: Data) -> WAAPendingTermsAcceptance? {
        guard let parsed = try? JSONValue.parse(stripXSSIPrefix(raw)),
              let fields = parsed.arrayValue,
              fields.count > 6, !fields[5].isNull, !fields[6].isNull else {
            return nil
        }
        let accepted: Bool
        if let flag = fields[5].boolValue {
            accepted = flag
        } else if let num = fields[5].int64Value {
            accepted = num != 0
        } else {
            return nil
        }
        guard !accepted, let primaryVersion = fields[6].int64Value, primaryVersion >= 0 else {
            return nil
        }
        let secondaryVersion = fields.count > 14 ? fields[14].int64Value.flatMap { $0 > 0 ? $0 : nil } : nil
        let onboardingCode = (fields.count > 9 && !fields[9].isNull) ? fields[9].int64Value : nil
        let surface: Int64 = (onboardingCode == nil || onboardingCode == 0) ? 5 : 1
        return WAAPendingTermsAcceptance(
            primaryVersion: primaryVersion,
            secondaryVersion: secondaryVersion,
            surface: surface
        )
    }

    static func encodeTermsAcceptancePayload(
        primaryVersion: Int64,
        secondaryVersion: Int64?,
        surface: Int64,
        proof: String? = nil
    ) -> Data? {
        let trimmedProof = proof?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries: [(Int, JSONValue?)] = [
            (termsUserSlot, .string("users/me")),
            (termsPrimaryVersionSlot, primaryVersion > 0 ? .int(primaryVersion) : nil),
            (termsAcceptedSlot, .int(1)),
            (termsSecondaryVersionSlot, secondaryVersion.flatMap { $0 > 0 ? .int($0) : nil }),
            (termsSurfaceSlot, .int(surface)),
            (termsProofSlot, trimmedProof.flatMap { !$0.isEmpty ? .string($0) : nil })
        ]
        return try? positionalPayload(entries).encodedData()
    }

    static func buildTermsAcceptancePayload(from raw: Data, proof: String? = nil) -> Data? {
        parsePendingTerms(from: raw)?.payloadData(proof: proof)
    }

    private static func positionalPayload(_ entries: [(Int, JSONValue?)]) -> JSONValue {
        let maxIndex = entries.compactMap { $0.1 == nil ? nil : $0.0 }.max() ?? -1
        guard maxIndex >= 0 else { return .array([]) }
        var slots = Array(repeating: JSONValue.null, count: maxIndex + 1)
        for (index, value) in entries {
            if let value, index <= maxIndex {
                slots[index] = value
            }
        }
        return .array(slots)
    }

    static func extractPageMetadata(
        fromHTML data: Data,
        finalURL: URL = URL(string: "https://aistudio.google.com/prompts/new_chat")!,
        cookieBatches: [WAACookieBatch] = []
    ) -> WAAPageMetadata {
        let html = String(decoding: data, as: UTF8.self)
        let apiKey = firstRegexCapture(pattern: #""WIu0Nc":"([^"]{10,256})""#, in: html) ?? ""
        let rawEmail = firstRegexCapture(pattern: #""oPEP7c":"([^"@\s]+@[^"\s]+)""#, in: html) ?? ""
        let email = (!rawEmail.isEmpty && rawEmail.count <= 160 && !rawEmail.hasSuffix(".gserviceaccount.com")) ? rawEmail : ""
        let urlIndex = PlaygroundHookScript.authUserIndex(in: finalURL).map(String.init)
        let htmlIndex = firstRegexCapture(pattern: #""QrtxK":(?:"(\d+)"|(\d+))"#, in: html)
        let authUserIndex = htmlIndex ?? urlIndex
        return WAAPageMetadata(
            apiKey: apiKey,
            email: email,
            authUserIndex: authUserIndex,
            finalURL: finalURL,
            cookieBatches: cookieBatches
        )
    }

    static func normalizedCookieDomainKey(_ raw: String) -> String {
        var domain = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while domain.hasPrefix(".") { domain.removeFirst() }
        while domain.hasSuffix(".") { domain.removeLast() }
        return domain
    }

    static func mergeCookies(_ incoming: [HTTPCookie], into existing: [AuthCookieRecord], now: Date = Date()) -> [AuthCookieRecord] {
        guard !incoming.isEmpty else { return existing }
        func key(for record: AuthCookieRecord) -> String {
            let domain = normalizedCookieDomainKey(record.domain)
            let trimmedPath = record.path.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = trimmedPath.isEmpty ? "/" : (trimmedPath.hasPrefix("/") ? trimmedPath : "/" + trimmedPath)
            return "\(domain)|\(path)|\(record.name)"
        }
        var byKey: [String: AuthCookieRecord] = [:]
        var order: [String] = []
        var seenInOrder: Set<String> = []
        for record in existing {
            let k = key(for: record)
            if let prev = byKey[k] {
                let prevUsable = prev.isUsable(at: now)
                let curUsable = record.isUsable(at: now)
                if curUsable && (!prevUsable || (record.expiresAt ?? -.infinity) >= (prev.expiresAt ?? -.infinity)) {
                    byKey[k] = record
                }
            } else {
                if seenInOrder.insert(k).inserted { order.append(k) }
                byKey[k] = record
            }
        }
        for cookie in incoming {
            let record = AuthCookieRecord(httpCookie: cookie)
            let k = key(for: record)
            if record.isUsable(at: now) {
                if seenInOrder.insert(k).inserted { order.append(k) }
                byKey[k] = record
            } else {
                byKey.removeValue(forKey: k)
            }
        }
        return order.compactMap { byKey[$0] }
    }

    static func isGoogleAccountsHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "accounts.google.com" { return true }
        guard lower.hasPrefix("accounts.google.") else { return false }
        let suffix = String(lower.dropFirst("accounts.google.".count))
        let parts = suffix.split(separator: ".")
        guard (1...2).contains(parts.count) else { return false }
        return parts.allSatisfy { (2...3).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isLowercase } }
    }

    private static func firstNonEmptyString(in value: JSONValue) -> String {
        if let direct = value.stringValue, !direct.isEmpty { return direct }
        guard let arr = value.arrayValue else { return "" }
        for item in arr {
            if let s = item.stringValue, !s.isEmpty { return s }
        }
        return ""
    }

    private static func writeVarintField(_ fieldNumber: UInt64, _ value: UInt64, to output: inout Data) {
        writeVarint(fieldNumber << 3, to: &output)
        writeVarint(value, to: &output)
    }

    private static func writeBytesField(_ fieldNumber: UInt64, _ bytes: Data, to output: inout Data) {
        writeVarint((fieldNumber << 3) | 2, to: &output)
        writeVarint(UInt64(bytes.count), to: &output)
        output.append(bytes)
    }

    private static func writeVarint(_ initial: UInt64, to output: inout Data) {
        var value = initial
        while value >= 0x80 {
            output.append(UInt8((value & 0x7F) | 0x80))
            value >>= 7
        }
        output.append(UInt8(value))
    }

    private static func firstRegexCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        for idx in 1..<match.numberOfRanges {
            let group = match.range(at: idx)
            if group.location != NSNotFound, let swiftRange = Range(group, in: text) {
                return String(text[swiftRange])
            }
        }
        return nil
    }
}

enum WAAShellBridge {
    static let shellHTML = """
    <!doctype html>
    <html lang="en">
    <head><meta charset="utf-8"><title>Google AI Studio</title></head>
    <body><ms-prompt-box><textarea id="gg-prompt-input"></textarea></ms-prompt-box></body>
    </html>
    """

    // A rejected promise can reach Swift as a generic WKError. Return a fixed
    // reason instead. Never pass the error message, stack, script or input back.
    private static func reportingFailures(_ body: String) -> String {
        #"""
        const localFailure = {};
        let failureCode;
        const failBridge = code => { failureCode = code; return localFailure; };
        try {
            \#(body)
        } catch (error) {
            if (error === localFailure) return { ggWAAError: failureCode };
            const info = { ggWAAError: "exception" };
            try {
                const name = error && error.name;
                if (["Error", "TypeError", "RangeError", "ReferenceError", "SyntaxError", "EvalError",
                     "URIError", "SecurityError", "InvalidStateError", "NotSupportedError"].includes(name)) {
                    info.name = name;
                }
                for (const key of ["line", "column"]) {
                    const value = error && error[key];
                    if (Number.isSafeInteger(value) && value > 0) info[key] = value;
                }
            } catch (_) {}
            return info;
        }
        """#
    }

    static let initVMScript = reportingFailures(#"""
    if (window.__waaVM && typeof window.__waaVM.shutdown === "function") {
        try { window.__waaVM.shutdown(); } catch (_) {}
    }
    window.__waaVM = null;

    const digest = String(scriptDigest || "");
    const entry = String(entryGlobal || "");
    if (!entry) throw failBridge("missingEntry");

    if (window.__waaScriptDigest !== digest || !window[entry] || typeof window[entry].a !== "function") {
        const source = String(interpreterSource || "");
        if (!source) throw failBridge("emptySource");
        const script = document.createElement("script");
        script.textContent = source;
        (document.head || document.documentElement).appendChild(script);
        script.remove();
        window.__waaScriptDigest = digest;
    }

    const holder = window[entry];
    if (!holder || typeof holder.a !== "function") {
        throw failBridge("missingInitializer");
    }

    const bootstrapFlags = [
        Array.isArray(flagIDs) ? flagIDs : [],
        Array.isArray(flagBuckets) ? flagBuckets : []
    ];
    const initialState = (typeof persistedToken === "string" && persistedToken.length > 0) ? persistedToken : undefined;
    const noop = function () {};
    const loggers = [noop, noop, noop, noop];

    await new Promise((resolve, reject) => {
        let settled = false;
        const timer = setTimeout(() => {
            if (!settled) {
                settled = true;
                reject(failBridge("timeout"));
            }
        }, 15000);
        try {
            holder.a(
                String(bytecode || ""),
                function (snapshotFn, shutdownFn) {
                    if (settled) return;
                    settled = true;
                    clearTimeout(timer);
                    if (typeof snapshotFn !== "function") {
                        reject(failBridge("missingSnapshot"));
                        return;
                    }
                    window.__waaVM = {
                        snapshot: snapshotFn,
                        shutdown: typeof shutdownFn === "function" ? shutdownFn : null
                    };
                    resolve(true);
                },
                true,
                undefined,
                noop,
                bootstrapFlags,
                initialState,
                false,
                loggers
            );
        } catch (err) {
            if (!settled) {
                settled = true;
                clearTimeout(timer);
                reject(err);
            }
        }
    });
    return { ok: true };
    """#)

    static let snapshotScript = reportingFailures(#"""
    const vm = window.__waaVM;
    if (!vm || typeof vm.snapshot !== "function") {
        throw failBridge("notReady");
    }
    const field = document.getElementById("gg-prompt-input") || document.querySelector("ms-prompt-box textarea");
    const digestText = (typeof digest === "string" && digest.length > 0) ? digest : "";
    const nextSample = (typeof promptSample === "string") ? promptSample : "";
    if (field && (digestText.length > 0 || nextSample.length > 0)) {
        const sampleText = nextSample.length > 0 ? nextSample : "hi";
        field.value = sampleText;
        try {
            field.dispatchEvent(new window.InputEvent("input", { bubbles: true, inputType: "insertText", data: sampleText }));
        } catch (_) {
            field.dispatchEvent(new window.Event("input", { bubbles: true }));
        }
        field.dispatchEvent(new window.Event("change", { bubbles: true }));
    }
    const binding = digestText ? { content: digestText } : undefined;
    try {
        const proof = await new Promise((resolve, reject) => {
            let settled = false;
            const timer = setTimeout(() => {
                if (!settled) {
                    settled = true;
                    reject(failBridge("timeout"));
                }
            }, 15000);
            try {
                vm.snapshot(
                    function (value) {
                        if (settled) return;
                        settled = true;
                        clearTimeout(timer);
                        resolve(String(value || ""));
                    },
                    [binding, undefined, undefined, undefined]
                );
            } catch (err) {
                if (!settled) {
                    settled = true;
                    clearTimeout(timer);
                    reject(err);
                }
            }
        });
        return proof;
    } finally {
        if (field && field.value !== "") {
            field.value = "";
        }
    }
    """#)

    static let shutdownScript = #"""
    if (window.__waaVM && typeof window.__waaVM.shutdown === "function") {
        try { window.__waaVM.shutdown(); } catch (_) {}
    }
    window.__waaVM = null;
    return true;
    """#
}

actor WAAInterpreterCache {
    static let shared = WAAInterpreterCache()

    private var memory: [String: String] = [:]
    private let cacheDirectory: URL?

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("GGGateway/WAAInterpreters", isDirectory: true)) {
        self.cacheDirectory = directory
    }

    func load(hash: String) -> String? {
        if let cached = memory[hash] { return cached }
        guard let url = fileURL(for: hash),
              let data = try? Data(contentsOf: url),
              WAAProtocol.sha256Base64URL(data) == hash,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        memory[hash] = text
        return text
    }

    func store(_ source: String, hash: String) {
        let data = Data(source.utf8)
        guard WAAProtocol.sha256Base64URL(data) == hash else { return }
        memory[hash] = source
        guard let url = fileURL(for: hash), let dir = cacheDirectory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func fileURL(for hash: String) -> URL? {
        guard let cacheDirectory else { return nil }
        let safe = hash.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        guard !safe.isEmpty else { return nil }
        return cacheDirectory.appendingPathComponent("\(safe).js")
    }
}

final class WAANetworkClient: Sendable {
    typealias RequestTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let shared = WAANetworkClient()

    private let transport: RequestTransport?
    private let diagnostics: UpstreamDiagnostics?

    init(diagnostics: UpstreamDiagnostics? = nil, transport: RequestTransport? = nil) {
        self.diagnostics = diagnostics
        self.transport = transport
    }

    // One observer per request (including each manually followed redirect).
    // No headers or credentials are kept in the timing snapshot.
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var captured: UpstreamTimings?
        var timings: UpstreamTimings? { lock.withLock { captured } }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let timings = UpstreamTimings(metrics)
            lock.withLock { captured = timings }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private func makeSession(timeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        return URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    private func send(
        _ request: URLRequest, endpoint: UpstreamDiagnostics.Endpoint, timeout: TimeInterval,
        reusing session: URLSession? = nil
    ) async throws -> (Data, URLResponse) {
        var timedRequest = request
        timedRequest.timeoutInterval = timeout
        if let transport {
            return try await transport(timedRequest)
        }
        let client = session ?? makeSession(timeout: timeout)
        defer { if session == nil { client.finishTasksAndInvalidate() } }
        let observer = NoRedirectDelegate()
        let started = ContinuousClock.now
        do {
            return try await client.data(for: timedRequest, delegate: observer)
        } catch {
            diagnostics?.logFailure(error, endpoint: endpoint, metrics: observer.timings, started: started)
            throw error
        }
    }

    func fetchPageMetadata(
        session: StoredSession,
        userAgent: String,
        onResponseCookies: (@Sendable (WAACookieBatch) async -> Void)? = nil
    ) async throws -> WAAPageMetadata {
        let authIdx = session.authUserIndex.isEmpty ? "0" : session.authUserIndex
        guard var targetURL = PlaygroundHookScript.temporaryChatURL(authUserIndex: authIdx) else {
            throw WAAError.invalidChallenge("无法构建 AI Studio 页面地址")
        }
        let urlSession = transport == nil ? makeSession(timeout: 15) : nil
        defer { urlSession?.finishTasksAndInvalidate() }

        var workingSession = session
        var cookieBatches: [WAACookieBatch] = []

        for _ in 0..<5 {
            try Task.checkCancellation()
            let cookies = workingSession.effectiveCookies(for: targetURL, fallbackHost: "aistudio.google.com")
            let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

            var req = URLRequest(url: targetURL)
            req.httpMethod = "GET"
            req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            req.setValue(MakerSuiteClient.defaultAcceptLanguage, forHTTPHeaderField: "Accept-Language")
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("document", forHTTPHeaderField: "Sec-Fetch-Dest")
            req.setValue("navigate", forHTTPHeaderField: "Sec-Fetch-Mode")
            req.setValue("none", forHTTPHeaderField: "Sec-Fetch-Site")
            if !cookieHeader.isEmpty {
                req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }

            let (data, response) = try await send(req, endpoint: .page, timeout: 15, reusing: urlSession)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            let respHeaders = MakerSuiteClient.extractStringHeaders(from: http)
            if respHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }) {
                let batch = WAACookieBatch(url: targetURL, headers: respHeaders)
                cookieBatches.append(batch)
                let parsedCookies = HTTPCookie.cookies(withResponseHeaderFields: respHeaders, for: targetURL)
                if let update = workingSession.mergingResponseCookies(parsedCookies) {
                    workingSession.cookies = update.merged
                }
                await onResponseCookies?(batch)
            }

            if (300..<400).contains(http.statusCode),
               let locationValue = http.value(forHTTPHeaderField: "Location"),
               let nextURL = URL(string: locationValue, relativeTo: targetURL)?.absoluteURL {
                let host = (nextURL.host ?? "").lowercased()
                if WAAProtocol.isGoogleAccountsHost(host) {
                    throw WAAError.authRequired("当前账号登录已失效，请重新登录 Google 账号。")
                }
                if host == "aistudio.google.com", nextURL.path.contains("/available-regions") {
                    throw WAAError.unsupportedRegion(MakerSuiteClient.regionPauseNotice)
                }
                guard host == "aistudio.google.com" else {
                    throw WAAError.httpFailure(endpoint: "AI Studio 页面", statusCode: http.statusCode, message: "跳转到未支持域名：\(host)")
                }
                targetURL = nextURL
                continue
            }

            guard http.statusCode == 200 else {
                throw WAAError.httpFailure(endpoint: "AI Studio 页面", statusCode: http.statusCode, message: "无法加载页面元数据")
            }
            return WAAProtocol.extractPageMetadata(fromHTML: data, finalURL: targetURL, cookieBatches: cookieBatches)
        }
        throw WAAError.httpFailure(endpoint: "AI Studio 页面", statusCode: 310, message: "重定向次数过多")
    }

    func fetchLoggingContext(
        session: StoredSession,
        apiKey: String,
        visitID: String,
        userAgent: String,
        onResponseCookies: (@Sendable (WAACookieBatch) async -> Void)? = nil
    ) async throws -> WAALoggingContextResult {
        guard let headers = buildRPCHeaders(
            session: session,
            targetURL: WAAProtocol.loggingContextURL,
            apiKey: apiKey,
            visitID: visitID,
            userAgent: userAgent
        ) else {
            throw WAAError.notSignedIn
        }
        let (data, http) = try await postRPC(url: WAAProtocol.loggingContextURL, endpoint: .logging, body: Data("[]".utf8), headers: headers, timeout: 12)
        let respHeaders = MakerSuiteClient.extractStringHeaders(from: http)
        if respHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }) {
            await onResponseCookies?(WAACookieBatch(url: WAAProtocol.loggingContextURL, headers: respHeaders))
        }
        if http.statusCode != 200 {
            throw classifyRPCError(endpoint: "GetLoggingContext", statusCode: http.statusCode, data: data)
        }
        let encoded = try WAAProtocol.serializeLoggingContextExtension(data)
        let pendingTerms = WAAProtocol.parsePendingTerms(from: data)
        return WAALoggingContextResult(
            extensionHeader: encoded.base64EncodedString(),
            pendingTerms: pendingTerms,
            responseHeaders: respHeaders
        )
    }

    func submitAcceptTerms(
        session: StoredSession,
        apiKey: String,
        visitID: String,
        loggingExtensionHeader: String? = nil,
        body: Data,
        userAgent: String,
        onResponseCookies: (@Sendable (WAACookieBatch) async -> Void)? = nil
    ) async throws -> [String: String] {
        guard let headers = buildRPCHeaders(
            session: session,
            targetURL: WAAProtocol.acceptTermsURL,
            apiKey: apiKey,
            visitID: visitID,
            loggingExtensionHeader: loggingExtensionHeader,
            userAgent: userAgent
        ) else {
            throw WAAError.notSignedIn
        }
        let (data, http) = try await postRPC(url: WAAProtocol.acceptTermsURL, endpoint: .terms, body: body, headers: headers, timeout: 12)
        let respHeaders = MakerSuiteClient.extractStringHeaders(from: http)
        if respHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }) {
            await onResponseCookies?(WAACookieBatch(url: WAAProtocol.acceptTermsURL, headers: respHeaders))
        }
        guard http.statusCode == 200 else {
            throw classifyRPCError(endpoint: "AcceptTerms", statusCode: http.statusCode, data: data)
        }
        return respHeaders
    }

    struct WAARawExchange: Sendable {
        let statusCode: Int
        let elapsedMs: Int
        let requestBody: String
        let rawResponseBody: String
        let decodedResponseBody: String
        let errorMessage: String?
    }

    func createChallenge(
        session: StoredSession,
        refresh: (hash: String, previousSnapshot: String)?,
        userAgent: String,
        onResponseCookies: (@Sendable (WAACookieBatch) async -> Void)? = nil,
        onRawExchange: (@Sendable (WAARawExchange) async -> Void)? = nil
    ) async throws -> (challenge: WAASessionChallenge, responseHeaders: [String: String]) {
        guard let headers = buildRPCHeaders(
            session: session,
            targetURL: WAAProtocol.createURL,
            apiKey: WAAProtocol.waaAPIKey,
            visitID: nil,
            userAgent: userAgent
        ) else {
            throw WAAError.notSignedIn
        }
        var payload: [JSONValue] = [.string(WAAProtocol.requestKey)]
        if let refresh {
            payload.append(.string(refresh.hash))
            payload.append(.string(refresh.previousSnapshot))
        }
        let body = try JSONValue.array(payload).encodedData()
        let requestBodyText = String(decoding: body, as: UTF8.self)
        let startedAt = ContinuousClock.now
        let (data, http) = try await postRPC(url: WAAProtocol.createURL, endpoint: .challenge, body: body, headers: headers, timeout: 15)
        let elapsedMs = max(0, startedAt.duration(to: .now).wholeMilliseconds)
        let rawResponseText = String(decoding: data, as: UTF8.self)
        let decodedResponseText = WAAProtocol.decodedChallengeText(data)
        let respHeaders = MakerSuiteClient.extractStringHeaders(from: http)
        if respHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }) {
            await onResponseCookies?(WAACookieBatch(url: WAAProtocol.createURL, headers: respHeaders))
        }
        guard http.statusCode == 200 else {
            let error = classifyRPCError(endpoint: "Waa/Create", statusCode: http.statusCode, data: data)
            await onRawExchange?(WAARawExchange(
                statusCode: http.statusCode,
                elapsedMs: elapsedMs,
                requestBody: requestBodyText,
                rawResponseBody: rawResponseText,
                decodedResponseBody: decodedResponseText,
                errorMessage: error.localizedDescription
            ))
            throw error
        }
        do {
            let challenge = try WAAProtocol.parseChallenge(data)
            await onRawExchange?(WAARawExchange(
                statusCode: http.statusCode,
                elapsedMs: elapsedMs,
                requestBody: requestBodyText,
                rawResponseBody: rawResponseText,
                decodedResponseBody: decodedResponseText,
                errorMessage: nil
            ))
            return (challenge, respHeaders)
        } catch {
            await onRawExchange?(WAARawExchange(
                statusCode: http.statusCode,
                elapsedMs: elapsedMs,
                requestBody: requestBodyText,
                rawResponseBody: rawResponseText,
                decodedResponseBody: decodedResponseText,
                errorMessage: error.localizedDescription
            ))
            throw error
        }
    }

    private func classifyRPCError(endpoint: String, statusCode: Int, data: Data) -> WAAError {
        let rawText = String(decoding: data, as: UTF8.self)
        let failure = MakerSuiteHTTPError(statusCode: statusCode, rawBody: rawText)
        switch failure.kind {
        case .unsupportedRegion:
            return .unsupportedRegion(failure.message)
        case .verificationRequired:
            return .verificationRequired(failure.message)
        case .authentication:
            return .authRequired(failure.message)
        default:
            return .httpFailure(endpoint: endpoint, statusCode: statusCode, message: failure.message)
        }
    }

    func loadInterpreter(for challenge: WAASessionChallenge, session: StoredSession, userAgent: String) async throws -> String {
        if !challenge.inlineScript.isEmpty {
            let actual = WAAProtocol.sha256Base64URL(Data(challenge.inlineScript.utf8))
            guard actual == challenge.scriptDigest else {
                throw WAAError.scriptDigestMismatch(expected: challenge.scriptDigest, actual: actual)
            }
            await WAAInterpreterCache.shared.store(challenge.inlineScript, hash: challenge.scriptDigest)
            return challenge.inlineScript
        }
        if let cached = await WAAInterpreterCache.shared.load(hash: challenge.scriptDigest) {
            return cached
        }
        guard let url = challenge.scriptURL else {
            throw WAAError.invalidChallenge("缺少 WAA 解释器下载地址")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("\(MakerSuiteClient.origin)/", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(MakerSuiteClient.defaultAcceptLanguage, forHTTPHeaderField: "Accept-Language")
        req.setValue("script", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("no-cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("same-site", forHTTPHeaderField: "Sec-Fetch-Site")
        let cookies = session.effectiveCookies(for: url, fallbackHost: "www.google.com")
        if !cookies.isEmpty {
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }

        let (data, response) = try await send(req, endpoint: .interpreter, timeout: 20)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            throw WAAError.httpFailure(endpoint: "WAA 解释器", statusCode: http.statusCode, message: "下载失败")
        }
        let actual = WAAProtocol.sha256Base64URL(data)
        guard actual == challenge.scriptDigest else {
            throw WAAError.scriptDigestMismatch(expected: challenge.scriptDigest, actual: actual)
        }
        guard let source = String(data: data, encoding: .utf8) else {
            throw WAAError.invalidChallenge("WAA 解释器不是有效 UTF-8 文本")
        }
        await WAAInterpreterCache.shared.store(source, hash: challenge.scriptDigest)
        return source
    }

    private func buildRPCHeaders(
        session: StoredSession,
        targetURL: URL,
        apiKey: String,
        visitID: String?,
        loggingExtensionHeader: String? = nil,
        userAgent: String
    ) -> [String: String]? {
        let cookies = session.effectiveCookies(for: targetURL, fallbackHost: "alkalimakersuite-pa.clients6.google.com")
        guard let sapisid = StoredSession.sapisidValues(in: cookies) else { return nil }
        let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        var headers: [String: String] = [
            "content-type": "application/json+protobuf",
            "accept": "*/*",
            "accept-language": MakerSuiteClient.defaultAcceptLanguage,
            "sec-fetch-dest": "empty",
            "sec-fetch-mode": "cors",
            "sec-fetch-site": "same-site",
            "x-user-agent": "grpc-web-javascript/0.1",
            "x-goog-api-key": apiKey.isEmpty ? PlaygroundHookScript.defaultAPIKey : apiKey,
            "x-goog-authuser": session.authUserIndex.isEmpty ? "0" : session.authUserIndex,
            "authorization": MakerSuiteClient.computeSAPISIDAuthorization(sapisid),
            "cookie": cookieHeader,
            "origin": MakerSuiteClient.origin,
            "referer": "\(MakerSuiteClient.origin)/",
            "user-agent": userAgent
        ]
        if let visitID, !visitID.isEmpty {
            headers["x-aistudio-visit-id"] = visitID
        }
        if let loggingExtensionHeader, !loggingExtensionHeader.isEmpty {
            headers["x-goog-ext-519733851-bin"] = loggingExtensionHeader
        }
        return headers
    }

    private func postRPC(
        url: URL, endpoint: UpstreamDiagnostics.Endpoint, body: Data, headers: [String: String], timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await send(req, endpoint: endpoint, timeout: timeout)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}
