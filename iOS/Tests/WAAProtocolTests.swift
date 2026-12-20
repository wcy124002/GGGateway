import Foundation
import XCTest
@testable import GGGateway

final class WAAProtocolTests: XCTestCase {
    func testParsePackedChallengeDecodesByteShiftAndFields() throws {
        let fields: [JSONValue] = [
            .string("msg1"),
            .null,
            .array([.null, .string("//www.google.com/js/bg/abc123.js")]),
            .string("abc123"),
            .string("program-bytecode"),
            .string("botguard"),
            .null,
            .string("[null,null,null,null,\"saved-state\",[[10,20],[30,80]]]")
        ]
        let innerJSON = try JSONValue.array(fields).encodedData()
        // Inverse of (byte &+ 97) is (byte &- 97)
        let obfuscated = Data(innerJSON.map { $0 &- 97 })
        let outer = try JSONValue.array([.null, .string(obfuscated.base64EncodedString())]).encodedData()

        let challenge = try WAAProtocol.parseChallenge(outer)
        XCTAssertEqual(challenge.challengeID, "msg1")
        XCTAssertEqual(challenge.inlineScript, "")
        XCTAssertEqual(challenge.scriptURL?.absoluteString, "https://www.google.com/js/bg/abc123.js")
        XCTAssertEqual(challenge.scriptDigest, "abc123")
        XCTAssertEqual(challenge.bytecode, "program-bytecode")
        XCTAssertEqual(challenge.entryGlobal, "botguard")

        let flags = WAAProtocol.decodeBootstrapFlags(challenge.bootstrapPayload)
        XCTAssertEqual(flags.persistedToken, "saved-state")
        XCTAssertEqual(flags.ids, [10, 30])
        XCTAssertEqual(flags.buckets, [1, 2])
    }

    func testSerializeLoggingContextExtensionMatchesOfficialWireHeader() throws {
        let sample = Data(#"[0,"B",null,null,null,1,4,0,null,4,3,"JP",null,0,1,null,null,0,1]"#.utf8)
        let encoded = try WAAProtocol.serializeLoggingContextExtension(sample)
        XCTAssertEqual(encoded.base64EncodedString(), "CAASAUIwATgEQABQBFgDYgJKUHAAeAGQAQCYAQE=")
    }

    func testTermsAcceptancePayloadOnlyGeneratedWhenNotAccepted() throws {
        let alreadyAccepted = Data(#"[0,"B",null,null,null,1,4,0,null,4,3,"JP",null,0,1]"#.utf8)
        XCTAssertNil(WAAProtocol.parsePendingTerms(from: alreadyAccepted))
        XCTAssertNil(WAAProtocol.buildTermsAcceptancePayload(from: alreadyAccepted))

        let needsOnboarding = Data(#"[0,"B",null,null,null,false,4,0,null,0,3,"JP",null,0,9]"#.utf8)
        let pending = try XCTUnwrap(WAAProtocol.parsePendingTerms(from: needsOnboarding))
        XCTAssertEqual(pending.signingPlaintext, "accept_terms 4 9 0 5")
        XCTAssertEqual(pending.signingDigest, WAAProtocol.sha256Hex("accept_terms 4 9 0 5"))

        let body = try XCTUnwrap(pending.payloadData(proof: "!terms-proof"))
        let parsed = try JSONValue.parse(body)
        XCTAssertEqual(parsed[0]?.stringValue, "users/me")
        XCTAssertEqual(parsed[2]?.intValue, 4)
        XCTAssertEqual(parsed[5]?.intValue, 1)
        XCTAssertEqual(parsed[6]?.intValue, 9)
        XCTAssertEqual(parsed[8]?.intValue, 5)
        XCTAssertEqual(parsed[11]?.stringValue, "!terms-proof")

        let defaultDialog = Data(#"[0,"B",null,null,null,0,0,0,null,2]"#.utf8)
        let dialogPending = try XCTUnwrap(WAAProtocol.parsePendingTerms(from: defaultDialog))
        XCTAssertEqual(dialogPending.signingPlaintext, "accept_terms 0 0 0 1")
        let dialogBody = try XCTUnwrap(dialogPending.payloadData(proof: "!dialog-proof"))
        let dialogParsed = try JSONValue.parse(dialogBody)
        XCTAssertEqual(dialogParsed[2], .null)
        XCTAssertEqual(dialogParsed[6], .null)
        XCTAssertEqual(dialogParsed[8]?.intValue, 1)
        XCTAssertEqual(dialogParsed[11]?.stringValue, "!dialog-proof")
    }

    func testExtractPageMetadataAndScriptDigest() {
        let html = Data(#"<script>{"WIu0Nc":"AIzaSyTestKey123456","oPEP7c":"tester@example.com","QrtxK":2}</script>"#.utf8)
        let meta = WAAProtocol.extractPageMetadata(fromHTML: html)
        XCTAssertEqual(meta.apiKey, "AIzaSyTestKey123456")
        XCTAssertEqual(meta.email, "tester@example.com")
        XCTAssertEqual(meta.authUserIndex, "2")

        let hash = WAAProtocol.sha256Base64URL(Data("hello".utf8))
        XCTAssertEqual(hash, "LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ")
        XCTAssertFalse(hash.contains("="))
        XCTAssertFalse(hash.contains("+"))
        XCTAssertFalse(hash.contains("/"))

        XCTAssertTrue(WAAProtocol.isGoogleAccountsHost("accounts.google.com"))
        XCTAssertTrue(WAAProtocol.isGoogleAccountsHost("accounts.google.co.jp"))
        XCTAssertFalse(WAAProtocol.isGoogleAccountsHost("accounts.google.evil.com"))
    }

    func testProxyConfigDefaultsSignerModeToWAABridgeForLegacyJSON() throws {
        let legacy = Data(#"{"port":18080,"maxActiveWebViews":2}"#.utf8)
        let decoded = try JSONDecoder().decode(ProxyConfig.self, from: legacy)
        XCTAssertEqual(decoded.signerMode, .waaBridge)

        let fullPage = Data(#"{"port":18080,"signerMode":"full-page"}"#.utf8)
        let decodedFull = try JSONDecoder().decode(ProxyConfig.self, from: fullPage)
        XCTAssertEqual(decodedFull.signerMode, .fullPage)
    }

    func testExtractPageMetadataFallsBackToRedirectedAuthUserIndexAndMergesRedirectCookies() throws {
        let html = Data(#"<script>{"WIu0Nc":"AIzaSyTestKey123456","oPEP7c":"second@example.com"}</script>"#.utf8)
        let redirectedURL = try XCTUnwrap(URL(string: "https://aistudio.google.com/u/2/prompts/new_chat?temporary=true"))
        let meta = WAAProtocol.extractPageMetadata(fromHTML: html, finalURL: redirectedURL)
        XCTAssertEqual(meta.authUserIndex, "2")
        XCTAssertEqual(meta.email, "second@example.com")

        let initial = [AuthCookieRecord(name: "SID", value: "old", domain: ".google.com", path: "/")]
        let incoming = HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": "SID=new; Domain=.google.com; Path=/; Secure, __Secure-1PSID=abc; Domain=.google.com; Path=/; Secure"],
            for: redirectedURL
        )
        let merged = WAAProtocol.mergeCookies(incoming, into: initial)
        XCTAssertEqual(merged.first(where: { $0.name == "SID" })?.value, "new")
        XCTAssertEqual(merged.first(where: { $0.name == "__Secure-1PSID" })?.value, "abc")
    }

    func testEffectiveCookiesFiltersByPathAndPrefersMoreSpecificPath() throws {
        var session = StoredSession()
        session.cookies = [
            AuthCookieRecord(name: "ROOT", value: "r", domain: ".google.com", path: "/"),
            AuthCookieRecord(name: "SHARED", value: "root-val", domain: ".google.com", path: "/"),
            AuthCookieRecord(name: "SHARED", value: "u1-val", domain: "aistudio.google.com", path: "/u/1/"),
            AuthCookieRecord(name: "U0_SCOPED", value: "u0", domain: "aistudio.google.com", path: "/u/0/"),
            AuthCookieRecord(name: "U1_PREFIX", value: "u1p", domain: "aistudio.google.com", path: "/u/1")
        ]

        let u1ChatURL = try XCTUnwrap(URL(string: "https://aistudio.google.com/u/1/prompts/new_chat?temporary=true"))
        let u1Chat = Dictionary(uniqueKeysWithValues: session.effectiveCookies(for: u1ChatURL).map { ($0.name, $0.value) })
        XCTAssertEqual(u1Chat["ROOT"], "r")
        XCTAssertEqual(u1Chat["SHARED"], "u1-val")
        XCTAssertEqual(u1Chat["U1_PREFIX"], "u1p")
        XCTAssertNil(u1Chat["U0_SCOPED"])

        let u1DirURL = try XCTUnwrap(URL(string: "https://aistudio.google.com/u/1/"))
        let u1Dir = Dictionary(uniqueKeysWithValues: session.effectiveCookies(for: u1DirURL).map { ($0.name, $0.value) })
        XCTAssertEqual(u1Dir["SHARED"], "u1-val")
        XCTAssertEqual(u1Dir["U1_PREFIX"], "u1p")
        XCTAssertNil(u1Dir["U0_SCOPED"])

        // /u/1 must not match /u/10/...
        let u10URL = try XCTUnwrap(URL(string: "https://aistudio.google.com/u/10/prompts/new_chat"))
        let u10 = Dictionary(uniqueKeysWithValues: session.effectiveCookies(for: u10URL).map { ($0.name, $0.value) })
        XCTAssertEqual(u10["ROOT"], "r")
        XCTAssertEqual(u10["SHARED"], "root-val")
        XCTAssertNil(u10["U1_PREFIX"])
        XCTAssertNil(u10["U0_SCOPED"])

        let rpcURL = WAAProtocol.loggingContextURL
        let rpc = Dictionary(uniqueKeysWithValues: session.effectiveCookies(for: rpcURL).map { ($0.name, $0.value) })
        XCTAssertEqual(rpc["ROOT"], "r")
        XCTAssertEqual(rpc["SHARED"], "root-val")
        XCTAssertNil(rpc["U1_PREFIX"])
        XCTAssertNil(rpc["U0_SCOPED"])
    }

    func testFetchPageMetadataIsolatesRedirectCookiePathsAndPersistsCookiesBeforeFailure() async throws {
        actor Recorder {
            var requestCookieHeaders: [(url: String, cookie: String)] = []
            var persistedBatches: [WAACookieBatch] = []

            func recordRequest(url: String, cookie: String) {
                requestCookieHeaders.append((url, cookie))
            }

            func recordBatch(_ batch: WAACookieBatch) {
                persistedBatches.append(batch)
            }
        }

        let recorder = Recorder()
        let client = WAANetworkClient { request in
            let url = try XCTUnwrap(request.url)
            let cookieHeader = request.value(forHTTPHeaderField: "Cookie") ?? ""
            await recorder.recordRequest(url: url.absoluteString, cookie: cookieHeader)

            if url.path.hasPrefix("/u/1/") {
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Location": "/u/2/prompts/new_chat?temporary=true",
                        "Set-Cookie": "SID=hop1; Domain=.google.com; Path=/; Secure, U1_HOP=secret1; Domain=aistudio.google.com; Path=/u/1/; Secure"
                    ]
                ))
                return (Data(), response)
            }

            let response = try XCTUnwrap(HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Location": "https://accounts.google.com/ServiceLogin",
                    "Set-Cookie": "SIDCC=hop2; Domain=.google.com; Path=/; Secure"
                ]
            ))
            return (Data(), response)
        }

        var session = StoredSession()
        session.authUserIndex = "1"
        session.cookies = [
            AuthCookieRecord(name: "SID", value: "initial", domain: ".google.com", path: "/"),
            AuthCookieRecord(name: "U1_ONLY", value: "one", domain: "aistudio.google.com", path: "/u/1/"),
            AuthCookieRecord(name: "U2_ONLY", value: "two", domain: "aistudio.google.com", path: "/u/2/")
        ]

        do {
            _ = try await client.fetchPageMetadata(
                session: session,
                userAgent: "TestAgent",
                onResponseCookies: { batch in
                    await recorder.recordBatch(batch)
                }
            )
            XCTFail("Expected authRequired error")
        } catch WAAError.authRequired {
            // expected
        }

        let requests = await recorder.requestCookieHeaders
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests[0].cookie.contains("U1_ONLY=one"))
        XCTAssertFalse(requests[0].cookie.contains("U2_ONLY=two"))

        XCTAssertTrue(requests[1].cookie.contains("SID=hop1"))
        XCTAssertTrue(requests[1].cookie.contains("U2_ONLY=two"))
        XCTAssertFalse(requests[1].cookie.contains("U1_ONLY=one"))
        XCTAssertFalse(requests[1].cookie.contains("U1_HOP=secret1"))

        let batches = await recorder.persistedBatches
        XCTAssertEqual(batches.count, 2)
        XCTAssertTrue(batches[0].url.path.hasPrefix("/u/1/"))
        XCTAssertTrue(batches[1].url.path.hasPrefix("/u/2/"))
    }

    func testSharedBundledResourcesLoadInAppHost() {
        XCTAssertTrue(PlaygroundHookScript.source.contains("window.__ggSignerBridge"))
        XCTAssertEqual(PlaygroundHookScript.scriptMessageHandlerName, "ggSignerBridge")
        XCTAssertFalse(PlaygroundHookScript.defaultAPIKey.isEmpty)
    }

    func testWAAShellSnapshotScriptFallsBackWhenPromptSampleIsEmpty() {
        XCTAssertFalse(WAAShellBridge.initVMScript.contains("sampleText"))
        XCTAssertTrue(WAAShellBridge.snapshotScript.contains("if (field && (digestText.length > 0 || nextSample.length > 0))"))
        XCTAssertTrue(WAAShellBridge.snapshotScript.contains(#"const sampleText = nextSample.length > 0 ? nextSample : "hi";"#))
    }

    func testIncrementalRefreshChallengeWithoutInterpreterFieldsUsesCachedInterpreter() async throws {
        let jsSource = "window.botguard = { a: function() {} };"
        let jsHash = WAAProtocol.sha256Base64URL(Data(jsSource.utf8))
        let fields: [JSONValue] = [
            .string("bfkj"),
            .null,
            .null,
            .string(jsHash),
            .string("refreshed-program"),
            .string("botguard"),
            .null,
            .string("[null,null,null,null,null,null,null,[],[]]")
        ]
        let innerJSON = try JSONValue.array(fields).encodedData()
        let obfuscated = Data(innerJSON.map { $0 &- 97 })
        let outer = try JSONValue.array([.null, .string(obfuscated.base64EncodedString())]).encodedData()

        let challenge = try WAAProtocol.parseChallenge(outer)
        XCTAssertEqual(challenge.challengeID, "bfkj")
        XCTAssertEqual(challenge.inlineScript, "")
        XCTAssertNil(challenge.scriptURL)
        XCTAssertEqual(challenge.scriptDigest, jsHash)
        XCTAssertEqual(challenge.bytecode, "refreshed-program")
        XCTAssertEqual(challenge.entryGlobal, "botguard")

        let uncachedChallenge = WAASessionChallenge(
            challengeID: "bfkj",
            inlineScript: "",
            scriptURL: nil,
            scriptDigest: "missing-hash-\(UUID().uuidString)",
            bytecode: "refreshed-program",
            entryGlobal: "botguard",
            bootstrapPayload: ""
        )
        do {
            _ = try await WAANetworkClient.shared.loadInterpreter(
                for: uncachedChallenge, session: StoredSession(), userAgent: "TestAgent"
            )
            XCTFail("Expected invalidChallenge when interpreter is neither cached nor provided via URL")
        } catch WAAError.invalidChallenge {
            // expected
        }

        await WAAInterpreterCache.shared.store(jsSource, hash: jsHash)
        let loaded = try await WAANetworkClient.shared.loadInterpreter(
            for: challenge, session: StoredSession(), userAgent: "TestAgent"
        )
        XCTAssertEqual(loaded, jsSource)
    }

    func testMergingResponseCookiesPreservesSAPISIDAndUpdatesRotatedCookies() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let future = now.addingTimeInterval(3600)
        var session = StoredSession()
        session.cookies = [
            AuthCookieRecord(name: "SAPISID", value: "sapisid-val", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970),
            AuthCookieRecord(name: "SID", value: "sid-val", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970),
            AuthCookieRecord(name: "__Secure-1PSIDCC", value: "old-sidcc", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970)
        ]

        let rpcURL = try XCTUnwrap(URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/google.internal.alkali.applications.makersuite.v1.MakerSuiteService/GetAiStudioBenefitTier"))
        let incoming = HTTPCookie.cookies(
            withResponseHeaderFields: [
                "Set-Cookie": "__Secure-1PSIDCC=new-sidcc; Domain=.google.com; Path=/; Secure, NID=nid-123; Domain=.google.com; Path=/; Secure, OTHER=ignored; Domain=.example.com; Path=/"
            ],
            for: rpcURL
        )

        let update = try XCTUnwrap(session.mergingResponseCookies(incoming, now: now))
        XCTAssertEqual(update.merged.first(where: { $0.name == "SAPISID" })?.value, "sapisid-val")
        XCTAssertEqual(update.merged.first(where: { $0.name == "SID" })?.value, "sid-val")
        XCTAssertEqual(update.merged.first(where: { $0.name == "__Secure-1PSIDCC" })?.value, "new-sidcc")
        XCTAssertEqual(update.merged.first(where: { $0.name == "NID" })?.value, "nid-123")
        XCTAssertNil(update.merged.first(where: { $0.name == "OTHER" }))
        XCTAssertEqual(Set(update.applied.map(\.name)), ["__Secure-1PSIDCC", "NID"])

        // Pure SAPISID-wiping batch returns nil so neither persisted session nor WKHTTPCookieStore is mutated.
        let expiringSAPISID = HTTPCookie.cookies(
            withResponseHeaderFields: [
                "Set-Cookie": "SAPISID=deleted; Domain=.google.com; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT"
            ],
            for: rpcURL
        )
        XCTAssertEqual(expiringSAPISID.count, 1)
        XCTAssertNil(session.mergingResponseCookies(expiringSAPISID, now: now))

        // Mixed batch containing a SAPISID deletion + a valid rotated cookie preserves SAPISID AND keeps
        // merged + applied strictly consistent so sibling cookies still rotate without split-brain.
        let mixedDestructive = HTTPCookie.cookies(
            withResponseHeaderFields: [
                "Set-Cookie": "SAPISID=deleted; Domain=.google.com; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT, __Secure-1PSIDCC=rotated-again; Domain=.google.com; Path=/; Secure"
            ],
            for: rpcURL
        )
        let safeUpdate = try XCTUnwrap(session.mergingResponseCookies(mixedDestructive, now: now))
        XCTAssertEqual(safeUpdate.merged.first(where: { $0.name == "SAPISID" })?.value, "sapisid-val")
        XCTAssertEqual(safeUpdate.merged.first(where: { $0.name == "__Secure-1PSIDCC" })?.value, "rotated-again")
        XCTAssertEqual(safeUpdate.applied.map(\.name), ["__Secure-1PSIDCC"])
    }

    func testMergeCookiesNormalizesLeadingDotAndPreservesSubdomainScope() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let farFuture = now.addingTimeInterval(86_400 * 30)
        let nearerFuture = now.addingTimeInterval(3600)
        var session = StoredSession()
        session.cookies = [
            AuthCookieRecord(name: "SAPISID", value: "sapisid-val", domain: ".google.com", path: "/", expiresAt: farFuture.timeIntervalSince1970),
            // Manually imported without leading dot and with a later expiry.
            AuthCookieRecord(name: "SIDCC", value: "old-imported", domain: "google.com", path: "/", expiresAt: farFuture.timeIntervalSince1970),
            AuthCookieRecord(name: "HOST_ONLY", value: "ai-studio-val", domain: "aistudio.google.com", path: "/", expiresAt: farFuture.timeIntervalSince1970)
        ]

        let rpcURL = try XCTUnwrap(URL(string: "https://alkalimakersuite-pa.clients6.google.com/$rpc/test"))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let nearerExpiresHeader = formatter.string(from: nearerFuture)
        let incoming = HTTPCookie.cookies(
            withResponseHeaderFields: [
                "Set-Cookie": "SIDCC=fresh-rotated; Domain=.google.com; Path=/; Expires=\(nearerExpiresHeader); Secure, HOST_ONLY=root-val; Domain=.google.com; Path=/; Expires=\(nearerExpiresHeader); Secure"
            ],
            for: rpcURL
        )
        let update = try XCTUnwrap(session.mergingResponseCookies(incoming, now: now))
        session.cookies = update.merged

        // Leading-dot .google.com must replace google.com so effectiveCookies() returns the fresh value.
        let sidccRecords = session.cookies.filter { $0.name == "SIDCC" }
        XCTAssertEqual(sidccRecords.count, 1)
        XCTAssertEqual(sidccRecords.first?.value, "fresh-rotated")
        XCTAssertEqual(session.effectiveCookies(now: now).first(where: { $0.name == "SIDCC" })?.value, "fresh-rotated")

        // Distinct subdomain (aistudio.google.com) vs parent domain (.google.com) must remain separate.
        let hostOnlyRecords = session.cookies.filter { $0.name == "HOST_ONLY" }
        XCTAssertEqual(hostOnlyRecords.count, 2)
        XCTAssertEqual(
            session.effectiveCookies(forHost: "aistudio.google.com", now: now).first(where: { $0.name == "HOST_ONLY" })?.value,
            "ai-studio-val"
        )
        XCTAssertEqual(
            session.effectiveCookies(forHost: "alkalimakersuite-pa.clients6.google.com", now: now).first(where: { $0.name == "HOST_ONLY" })?.value,
            "root-val"
        )

        // Deleting then re-setting the same cookie in a single batch must not duplicate entries in order.
        let deleteThenReset = HTTPCookie.cookies(
            withResponseHeaderFields: [
                "Set-Cookie": "SIDCC=deleted; Domain=.google.com; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT, SIDCC=recreated; Domain=.google.com; Path=/; Expires=\(nearerExpiresHeader); Secure"
            ],
            for: rpcURL
        )
        let mergedAfterReset = WAAProtocol.mergeCookies(deleteThenReset, into: session.cookies, now: now)
        let resetSIDCC = mergedAfterReset.filter { $0.name == "SIDCC" }
        XCTAssertEqual(resetSIDCC.count, 1)
        XCTAssertEqual(resetSIDCC.first?.value, "recreated")
    }

    func testIsGoogleCookieDomainRejectsLookalikeAndSuffixDomains() {
        XCTAssertTrue(StoredSession.isGoogleCookieDomain("google.com"))
        XCTAssertTrue(StoredSession.isGoogleCookieDomain(".google.com"))
        XCTAssertTrue(StoredSession.isGoogleCookieDomain("aistudio.google.com"))
        XCTAssertTrue(StoredSession.isGoogleCookieDomain(".gstatic.com"))
        XCTAssertTrue(StoredSession.isGoogleCookieDomain("lh3.googleusercontent.com"))

        XCTAssertFalse(StoredSession.isGoogleCookieDomain("notgoogle.com"))
        XCTAssertFalse(StoredSession.isGoogleCookieDomain("google.com.example.org"))
        XCTAssertFalse(StoredSession.isGoogleCookieDomain("evilgstatic.com"))
        XCTAssertFalse(StoredSession.isGoogleCookieDomain(""))
    }

    func testAcceptingSyncedCookiesRejectsSAPISIDLessWebKitSnapshot() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let future = now.addingTimeInterval(3600)
        var session = StoredSession()
        session.cookies = [
            AuthCookieRecord(name: "SAPISID", value: "sapisid-val", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970),
            AuthCookieRecord(name: "SID", value: "sid-val", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970)
        ]

        let partialWithoutSAPISID = [
            AuthCookieRecord(name: "__Secure-1PSIDCC", value: "only-sidcc", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970),
            AuthCookieRecord(name: "NID", value: "only-nid", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970)
        ]
        XCTAssertNil(session.acceptingSyncedCookies(partialWithoutSAPISID, now: now))

        let validRotated = [
            AuthCookieRecord(name: "SAPISID", value: "sapisid-val", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970),
            AuthCookieRecord(name: "SID", value: "sid-val", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970),
            AuthCookieRecord(name: "__Secure-1PSIDCC", value: "rotated", domain: ".google.com", path: "/", expiresAt: future.timeIntervalSince1970)
        ]
        XCTAssertEqual(session.acceptingSyncedCookies(validRotated, now: now), validRotated)
    }
}
