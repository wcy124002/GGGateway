import Foundation
import XCTest
@testable import GGGateway

final class RequestSchedulingTests: XCTestCase {
    func testUnknownConfigOptionsPreserveTheSavedKeyAndSettings() throws {
        let data = Data(#"""
        {
          "localAPIKey": "gemini-test-key", "port": 20880,
          "routingStrategy": "future-strategy", "appearanceMode": "future-mode", "accentPalette": "future-palette",
          "keepAliveMode": "systemBackgroundTask", "keepAliveEnabled": true,
          "autoRetryEnabled": true, "autoRetryCount": 3, "autoRetryIntervalMilliseconds": 175
        }
        """#.utf8)
        let config = try JSONDecoder().decode(ProxyConfig.self, from: data)
        XCTAssertEqual(config.localAPIKey, "gemini-test-key")
        XCTAssertEqual(config.port, 20880)
        XCTAssertEqual(config.routingStrategy, ProxyConfig.default.routingStrategy)
        XCTAssertEqual(config.appearanceMode, ProxyConfig.default.appearanceMode)
        XCTAssertEqual(config.keepAliveMode, .silentAudio)
        XCTAssertTrue(config.keepAliveEnabled)
        XCTAssertTrue(config.autoRetryEnabled)
        XCTAssertEqual(config.autoRetryCount, 3)
        XCTAssertEqual(config.autoRetryIntervalMilliseconds, 175)
    }

    func testLegacyAPIKeyDecodesToTheSameValueUsedByClientConnections() throws {
        let data = Data(#"{"localAPIKey":" \tgemini-abc\r\n\u0000123 ","port":20880}"#.utf8)
        let config = try JSONDecoder().decode(ProxyConfig.self, from: data)
        let connection = ClientConnection(port: config.port, key: config.localAPIKey)
        XCTAssertEqual(config.port, 20880)
        XCTAssertEqual(config.localAPIKey, "gemini-abc123")
        XCTAssertEqual(connection.key, config.localAPIKey)
    }

    func testAccountPoolPreservesCredentialsWithMissingFieldsAndUnknownTier() throws {
        let id = UUID()
        let data = Data(#"""
        {"accounts":[{"id":"\#(id.uuidString)","label":"旧账号","session":{
          "email":"test@example.invalid","accountTier":"future-tier",
          "cookies":[{"name":"SAPISID","value":"fixture","domain":".google.com","path":"/","isSecure":true,"isHTTPOnly":false}]
        }}]}
        """#.utf8)
        let decoder = JSONDecoder()
        let pool = try decoder.decode(AccountPoolState.self, from: data)
        let account = try XCTUnwrap(pool.accounts.first)
        XCTAssertEqual(account.id, id)
        XCTAssertTrue(account.isEnabled)
        XCTAssertTrue(account.hasUsableLogin)
        XCTAssertEqual(account.session.email, "test@example.invalid")
        XCTAssertEqual(account.session.accountTier, .unknown)
        XCTAssertEqual(account.failureCount, 0)
        XCTAssertTrue(account.cooldowns.isEmpty)
        XCTAssertEqual(try decoder.decode(AccountPoolState.self, from: JSONEncoder().encode(pool)), pool)
    }

    @MainActor
    func testConcurrentRefreshesShareTheSameFailureAndAllowLaterRetry() async throws {
        let queue = SignerWorkQueue()
        let refresh = SignerRefresh(value: nil)
        let (started, firstStarted) = AsyncStream<Void>.makeStream()
        let (secondWaiting, secondStarted) = AsyncStream<Void>.makeStream()
        let (release, releaseFirst) = AsyncStream<Void>.makeStream()
        var reloads = 0

        let first = Task {
            try await refresh.run(after: nil, on: queue) {
                reloads += 1
                firstStarted.finish()
                for await _ in release {}
                throw TestError.refresh
            }
        }
        for await _ in started {}
        let second = Task {
            secondStarted.finish()
            try await refresh.run(after: nil, on: queue) {
                XCTFail("Concurrent callers should await the active refresh.")
            }
        }
        for await _ in secondWaiting {}
        releaseFirst.finish()

        for result in [await first.result, await second.result] {
            guard case .failure(TestError.refresh) = result else {
                XCTFail("Both callers should receive the refresh failure.")
                continue
            }
        }
        XCTAssertEqual(reloads, 1)

        try await refresh.run(after: nil, on: queue) {
            reloads += 1
            _ = refresh.didRefresh()
        }
        try await refresh.run(after: nil, on: queue) {
            XCTFail("An already refreshed session should be reused.")
        }
        XCTAssertEqual(reloads, 2)
    }

    @MainActor
    func testCancelingOneRefreshWaiterKeepsTheSharedWorkAlive() async throws {
        let queue = SignerWorkQueue()
        let refresh = SignerRefresh(value: nil)
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (joined, signalJoin) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        defer { signalRelease.finish() }

        let first = Task {
            try await refresh.run(after: nil, on: queue) {
                signalStart.finish()
                for await _ in release {}
                try Task.checkCancellation()
                _ = refresh.didRefresh()
            }
        }
        for await _ in started {}
        let other = Task {
            signalJoin.finish()
            try await refresh.run(after: nil, on: queue) {
                XCTFail("The second caller should share the first refresh")
            }
        }
        for await _ in joined {}
        first.cancel()
        guard case .failure(let error) = await first.result, error is CancellationError else {
            return XCTFail("A canceled caller should exit before the refresh finishes")
        }
        XCTAssertTrue(queue.hasWork)
        signalRelease.finish()
        try await other.value
        XCTAssertNotNil(refresh.value)
    }

    func testCallbackTimeoutReleasesWaiterAndIgnoresLateReply() async throws {
        let pending = PendingCallback<Int>()
        do {
            _ = try await pending.value(deadline: .now + .milliseconds(20), timeoutError: TestError.refresh)
            XCTFail("Expected timeout")
        } catch TestError.refresh {}
        XCTAssertFalse(pending.resolve(.success(1)))
    }

    @MainActor
    func testQueuedReloadWaitsForAnActiveSignature() async throws {
        let queue = SignerWorkQueue()
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        var order: [String] = []
        let signing = queue.submit {
            order.append("signing")
            signalStart.finish()
            for await _ in release {}
            order.append("signed")
        }
        for await _ in started {}
        let reload = queue.submit { order.append("reload") }
        XCTAssertTrue(queue.hasWork)
        signalRelease.finish()
        try await signing.value
        try await reload.value
        XCTAssertEqual(order, ["signing", "signed", "reload"])
        XCTAssertFalse(queue.hasWork)
    }

    func testRegionPausesCallsAndOutputPreventsRetryOrFailover() {
        let region = MakerSuiteHTTPError(statusCode: 403, rawBody: "Region not supported.")
        let demand = MakerSuiteHTTPError(statusCode: 503, rawBody: "This model is currently experiencing high demand.")
        let auth = MakerSuiteHTTPError(statusCode: 403, rawBody: "The caller does not have permission")

        for hasOutput in [false, true] {
            XCTAssertEqual(
                MakerSuiteRetryAction(failure: region, hasOutput: hasOutput, authRefreshUsed: false, retriesRemaining: 2),
                .pauseRegion(region.message)
            )
        }
        for failure in [demand, auth, nil] {
            XCTAssertEqual(
                MakerSuiteRetryAction(failure: failure, hasOutput: true, authRefreshUsed: false, retriesRemaining: 2),
                .stopAfterOutput
            )
        }
        XCTAssertEqual(
            MakerSuiteRetryAction(failure: demand, hasOutput: false, authRefreshUsed: false, retriesRemaining: 2),
            .retrySameAccount
        )
        XCTAssertEqual(
            MakerSuiteRetryAction(failure: auth, hasOutput: false, authRefreshUsed: true, retriesRemaining: 2),
            .tryNextAccount
        )
    }

    func testModelCooldownKeepsAccountAvailableForOtherModels() {
        let now = Date()
        let active = CooldownEntry(until: now.addingTimeInterval(60), reason: "Model quota reached")
        var session = StoredSession()
        session.cookies = [AuthCookieRecord(name: "SAPISID", value: "test-cookie")]
        var account = AccountProfile(id: UUID(), label: "Test", session: session, cooldowns: [
            "active-model": active,
            "expired-model": CooldownEntry(until: now, reason: "Expired")
        ])

        XCTAssertEqual(account.activeModelCooldowns(now: now).map(\.model), ["active-model"])
        XCTAssertTrue(account.isAccountAvailable(now: now))
        XCTAssertEqual(account.activeCooldown(for: "active-model", now: now), active)
        XCTAssertNil(account.activeCooldown(for: "other-model", now: now))

        account.cooldowns["*"] = active
        XCTAssertFalse(account.isAccountAvailable(now: now))
        XCTAssertEqual(account.activeCooldown(for: "other-model", now: now), active)
        XCTAssertEqual(account.activeModelCooldowns(now: now).map(\.model), ["active-model"])
    }

    @MainActor
    func testStreamEarlyServiceStopLeavesNoStaleActiveCallRegistration() async throws {
        let pool = WebViewSignerPool(config: .default)
        let client = MakerSuiteClient(pool: pool, config: .default)
        let spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon"))
        for i in 0..<20 {
            let record = RequestRecord(
                id: "early-\(i)", startedAt: .now, quotaDay: "2026-12-02", protocolKind: .openAI,
                path: "/v1/chat/completions", model: spec.displayModel, upstreamModel: spec.upstreamModel,
                thinkingLevel: nil, disableThinking: false, delivery: .sse, clientUserAgent: nil
            )
            let trace = InvocationTrace(record)
            let body: JSONValue = .object(["contents": .array([.object(["parts": .array([.object(["text": .string("1")])])])])])
            let stream = client.streamGenerateContent(
                geminiBody: body, spec: spec, trace: trace
            )
            do {
                for try await _ in stream {}
                XCTFail("Expected serviceNotRunning")
            } catch {}
        }
        XCTAssertEqual(client.activeCallCountForTesting, 0)
    }

    @MainActor
    func testSelectCandidatesExcludesIneligibleTrialAccountsAndKeepsUnknownFallback() throws {
        func makeAccount(label: String, tier: AccountTier, cooledModel: String? = nil) -> AccountProfile {
            var session = StoredSession()
            session.accountTier = tier
            session.cookies = [
                AuthCookieRecord(name: "SAPISID", value: "tok-\(label)", domain: ".google.com", path: "/")
            ]
            var cooldowns: [String: CooldownEntry] = [:]
            if let cooledModel {
                cooldowns[cooledModel] = CooldownEntry(until: Date().addingTimeInterval(300), reason: "Limit")
            }
            return AccountProfile(id: UUID(), label: label, session: session, cooldowns: cooldowns)
        }

        let paidPro = makeAccount(label: "PaidPro", tier: .pro)
        let proTrial = makeAccount(label: "ProTrial", tier: .proTrial)
        let unknownAcc = makeAccount(label: "Unknown", tier: .unknown)
        let neonModel = PlaygroundCatalogModel(
            upstreamModel: "gemini-4-neon", displayName: "Gemini 4 Neon",
            accessModes: [3], thinkingLevels: ["LOW", "HIGH"], requiresPaidPlan: true
        )
        var neonEntry = PlaygroundCatalogEntry(model: neonModel)
        neonEntry.add(neonModel, accountID: paidPro.id, tier: .pro)
        neonEntry.add(neonModel, accountID: proTrial.id, tier: .proTrial)
        let neonSpec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon", discoveredEntries: [neonEntry]))

        let pool = WebViewSignerPool(config: .default)

        // 1. Pro + ProTrial + Unknown -> Pro first, Unknown as fallback, ProTrial strictly excluded;
        // disabled and never-logged-in accounts are excluded silently without emitting skip events.
        var disabledPro = makeAccount(label: "DisabledPro", tier: .pro)
        disabledPro.isEnabled = false
        let unsignedAcc = AccountProfile(id: UUID(), label: "Unsigned", session: StoredSession())
        var reloginAcc = makeAccount(label: "Relogin", tier: .pro)
        reloginAcc.loginRequired = true
        pool.setAccountsForTesting([disabledPro, unsignedAcc, reloginAcc, paidPro, proTrial, unknownAcc])
        var skipped: [(String, String)] = []
        if case .ready(let ordered) = pool.selectCandidates(for: neonSpec, onSkip: { skipped.append(($0, $1)) }) {
            XCTAssertEqual(ordered.map(\.id), [paidPro.id, unknownAcc.id])
            XCTAssertFalse(skipped.contains(where: { $0.0 == "DisabledPro" || $0.0 == "Unsigned" }))
            XCTAssertTrue(skipped.contains(where: { $0.0 == "Relogin" && $0.1 == "需重新登录" }))
            XCTAssertTrue(skipped.contains(where: { $0.0 == "ProTrial" }))
        } else {
            XCTFail("Expected ready candidates")
        }

        // 2. PaidPro in cooldown + healthy ProTrial -> allInCooldown (must NOT fall back to ProTrial!).
        let cooledPro = makeAccount(label: "CooledPro", tier: .pro, cooledModel: "gemini-4-neon")
        pool.setAccountsForTesting([cooledPro, proTrial])
        if case .allInCooldown = pool.selectCandidates(for: neonSpec) {
            // expected
        } else {
            XCTFail("Expected allInCooldown instead of falling back to ProTrial")
        }

        // 3. Only ProTrial account -> tierNotSatisfied(pro, requiresPaidPlan: true).
        pool.setAccountsForTesting([proTrial])
        if case .tierNotSatisfied(let req, let paidOnly) = pool.selectCandidates(for: neonSpec) {
            XCTAssertEqual(req, .pro)
            XCTAssertTrue(paidOnly)
        } else {
            XCTFail("Expected tierNotSatisfied for ProTrial-only pool requesting Neon")
        }

        // 4. ProTrial requesting 3.1-pro-preview (not paid-only) -> allowed!
        let pro31Spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-3.1-pro-preview"))
        if case .ready(let ordered) = pool.selectCandidates(for: pro31Spec) {
            XCTAssertEqual(ordered.map(\.id), [proTrial.id])
        } else {
            XCTFail("Expected ProTrial to be allowed for gemini-3.1-pro-preview")
        }

        // 5. Mixed catalogs: PaidPro's catalog has requiresPaidPlan=false, while ProTrial's own catalog has
        // requiresPaidPlan=true -> ProTrial must STILL be excluded even if PaidPro is in cooldown!
        let neonNoPaidFlag = PlaygroundCatalogModel(
            upstreamModel: "gemini-4-neon", displayName: "Gemini 4 Neon",
            accessModes: [3], thinkingLevels: ["LOW", "HIGH"], requiresPaidPlan: false
        )
        var mixedEntry = PlaygroundCatalogEntry(model: neonNoPaidFlag)
        mixedEntry.add(neonNoPaidFlag, accountID: cooledPro.id, tier: .pro)
        mixedEntry.add(neonModel, accountID: proTrial.id, tier: .proTrial)
        let mixedSpec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon", discoveredEntries: [mixedEntry]))
        XCTAssertFalse(mixedSpec.requiresPaidPlan)
        pool.setAccountsForTesting([cooledPro, proTrial])
        if case .allInCooldown = pool.selectCandidates(for: mixedSpec) {
            // expected
        } else {
            XCTFail("Expected ProTrial to remain excluded by its own catalog policy when PaidPro is cooling down")
        }

        // 6. Reverse mixed catalogs: PaidPro has requiresPaidPlan=true, while ProTrial's own catalog has
        // requiresPaidPlan=false -> ProTrial must NOT be falsely excluded.
        var reverseEntry = PlaygroundCatalogEntry(model: neonModel)
        reverseEntry.add(neonModel, accountID: cooledPro.id, tier: .pro)
        reverseEntry.add(neonNoPaidFlag, accountID: proTrial.id, tier: .proTrial)
        let reverseSpec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon", discoveredEntries: [reverseEntry]))
        XCTAssertTrue(reverseSpec.requiresPaidPlan)
        pool.setAccountsForTesting([cooledPro, proTrial])
        if case .ready(let ordered) = pool.selectCandidates(for: reverseSpec) {
            XCTAssertEqual(ordered.map(\.id), [proTrial.id])
        } else {
            XCTFail("Expected ProTrial to stay eligible when its own catalog allows Trial")
        }
    }

    private enum TestError: Error {
        case refresh
    }
}
