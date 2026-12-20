import Combine
import Foundation

struct ModelQuotaCap: Codable, Equatable, Sendable {
    static let unknown = ModelQuotaCap(maxRequests: -1, maxTokens: -1)
    static let unavailable = ModelQuotaCap(maxRequests: 0, maxTokens: 0)

    var maxRequests: Int
    var maxTokens: Int

    var isRequestsUnknown: Bool { maxRequests < 0 }
    var isTokensUnknown: Bool { maxTokens < 0 }
    var isUnknown: Bool { maxRequests < 0 && maxTokens < 0 }
    var isUnavailable: Bool { maxRequests == 0 && maxTokens == 0 }

    func normalized() -> ModelQuotaCap {
        ModelQuotaCap(
            maxRequests: maxRequests < 0 ? -1 : maxRequests,
            maxTokens: maxTokens < 0 ? -1 : maxTokens
        )
    }
}

struct QuotaImportDiffItem: Identifiable, Equatable, Sendable {
    enum Metric: String, Sendable {
        case requests = "次数"
        case tokens = "Token"
    }

    var id: String { "\(tier.rawValue)|\(upstreamModel)|\(metric.rawValue)" }
    let tier: AccountTier
    let upstreamModel: String
    let displayModel: String
    let metric: Metric
    let oldValue: Int
    let newValue: Int
}

struct QuotaImportPreview: Identifiable, Equatable, Sendable {
    let id = UUID()
    let parsedTiers: [String: [String: ModelQuotaCap]]
    let changes: [QuotaImportDiffItem]
}

enum QuotaPeriod: String, CaseIterable, Identifiable, Sendable {
    case current = "本周期"
    case previous = "上一周期"

    var id: Self { self }
    var isPrevious: Bool { self == .previous }
}

enum QuotaRestrictionKind: Equatable, Sendable {
    case none
    case requests
    case tokens
    case both
}

struct AccountModelQuotaStat: Identifiable, Equatable, Sendable {
    var id: UUID { accountID }
    let accountID: UUID
    let accountLabel: String
    let accountTier: AccountTier
    let isSchedulable: Bool
    let isEligible: Bool
    let calls: Int
    let tokens: Int
    let capRequests: Int
    let capTokens: Int
    let solidRequests: Int
    let lockedRequests: Int
    let solidTokens: Int
    let lockedTokens: Int
    let remainingRequests: Int
    let restriction: QuotaRestrictionKind
    var retryableAfterLimit: Bool = false
    let overCapWithoutRestriction: Bool

    var isRestricted: Bool { restriction != .none }
    var rawRequestRatio: Double { capRequests > 0 ? Double(calls) / Double(capRequests) : 0 }
    var rawTokenRatio: Double { capTokens > 0 ? Double(tokens) / Double(capTokens) : 0 }
    var effectiveRequestRatio: Double { capRequests > 0 ? (Double(solidRequests) + Double(lockedRequests)) / Double(capRequests) : 0 }
    var effectiveTokenRatio: Double { capTokens > 0 ? (Double(solidTokens) + Double(lockedTokens)) / Double(capTokens) : 0 }
}

struct ModelQuotaRowStat: Identifiable, Equatable, Sendable {
    var id: String { upstreamModel }
    let upstreamModel: String
    let displayModel: String
    let isSingleAccount: Bool
    let calls: Int
    let tokens: Int
    let capRequests: Int
    let capTokens: Int
    let solidRequests: Int
    let lockedRequests: Int
    let solidTokens: Int
    let lockedTokens: Int
    let exactCalls: Double
    let exactTokens: Double
    let exactCapRequests: Double
    let exactCapTokens: Double
    let exactSolidRequests: Double
    let exactLockedRequests: Double
    let exactSolidTokens: Double
    let exactLockedTokens: Double
    let remainingRequests: Int
    let restriction: QuotaRestrictionKind
    var retryableAfterLimit: Bool = false
    let overCapWithoutRestriction: Bool
    var hasRestrictedScopedAccount: Bool = false
    let perAccount: [AccountModelQuotaStat]

    var isRestricted: Bool { restriction != .none }
    var rawRequestRatio: Double { exactCapRequests > 0 ? exactCalls / exactCapRequests : 0 }
    var rawTokenRatio: Double { exactCapTokens > 0 ? exactTokens / exactCapTokens : 0 }
    var effectiveRequestRatio: Double { exactCapRequests > 0 ? (exactSolidRequests + exactLockedRequests) / exactCapRequests : 0 }
    var effectiveTokenRatio: Double { exactCapTokens > 0 ? (exactSolidTokens + exactLockedTokens) / exactCapTokens : 0 }
    var urgency: Double {
        if isRestricted { return 2.0 }
        return isSingleAccount ? max(rawRequestRatio, rawTokenRatio * 0.85) : effectiveRequestRatio
    }
}

enum ModelQuotaFormatting {
    static func compactTokens(_ count: Int) -> String {
        let sign = count < 0 ? "-" : ""
        let value = Double(count.magnitude)
        if value < 1_000 { return "\(sign)\(count.magnitude)" }
        let units = ["K", "M", "B", "T"]
        var scaled = value / 1_000
        var unitIndex = 0
        while scaled >= 999.5 && unitIndex < units.count - 1 {
            scaled /= 1_000
            unitIndex += 1
        }
        let posix = Locale(identifier: "en_US_POSIX")
        let formatted: String
        if scaled >= 100 {
            formatted = String(format: "%.0f", locale: posix, scaled)
        } else if scaled >= 10 {
            let raw = String(format: "%.1f", locale: posix, scaled)
            formatted = raw.hasSuffix(".0") ? String(raw.dropLast(2)) : raw
        } else {
            var raw = String(format: "%.2f", locale: posix, scaled)
            while raw.hasSuffix("0") { raw.removeLast() }
            if raw.hasSuffix(".") { raw.removeLast() }
            formatted = raw
        }
        return "\(sign)\(formatted)\(units[unitIndex])"
    }
}

@MainActor
final class ModelQuotaStore: ObservableObject {
    struct PersistedState: Codable, Equatable, Sendable {
        var isImported: Bool = false
        var importedBaseline: [String: [String: ModelQuotaCap]] = [:]
        var overrides: [String: [String: ModelQuotaCap]] = [:]
    }

    enum ImportError: LocalizedError {
        case emptyClipboard
        case invalidJSON

        var errorDescription: String? {
            switch self {
            case .emptyClipboard: return "剪贴板为空"
            case .invalidJSON: return "剪贴板内容不是有效的配额 JSON"
            }
        }
    }

    static let defaultsKey = "com.gggateway.app.modelQuotas.v1"

    @Published private(set) var state: PersistedState

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let data = userDefaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            self.state = decoded
        } else {
            self.state = PersistedState()
        }
    }

    var sourceLabel: String {
        canRestoreAll ? "自定义" : "默认"
    }

    var canRestoreAll: Bool {
        !effectiveOverrides.isEmpty
    }

    private var effectiveOverrides: [String: [String: ModelQuotaCap]] {
        var merged = state.importedBaseline
        for (tier, map) in state.overrides {
            for (model, capVal) in map {
                merged[tier, default: [:]][model] = capVal
            }
        }
        var filtered: [String: [String: ModelQuotaCap]] = [:]
        for (tierRaw, map) in merged {
            let tier = AccountTier(rawOrLegacy: tierRaw)
            for (model, capVal) in map {
                let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(model)
                guard !canonical.isEmpty, !PlaygroundModelCatalog.isExcludedAlias(canonical) else { continue }
                let norm = capVal.normalized()
                if norm != Self.builtInCap(for: canonical, tier: tier) {
                    filtered[tier.rawValue, default: [:]][canonical] = norm
                }
            }
        }
        return filtered
    }

    var configuredUpstreamModels: [String] {
        var set: Set<String> = []
        for map in state.importedBaseline.values {
            for key in map.keys {
                let u = PlaygroundModelCatalog.canonicalUpstreamModel(key)
                if !u.isEmpty, !PlaygroundModelCatalog.isExcludedAlias(u) { set.insert(u) }
            }
        }
        for map in state.overrides.values {
            for key in map.keys {
                let u = PlaygroundModelCatalog.canonicalUpstreamModel(key)
                if !u.isEmpty, !PlaygroundModelCatalog.isExcludedAlias(u) { set.insert(u) }
            }
        }
        return set.sorted()
    }

    nonisolated static func builtInCap(for upstreamModel: String, tier: AccountTier) -> ModelQuotaCap {
        let m = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel).lowercased()
        let effectiveTier = tier.quotaTier

        func pick(free: (Int, Int), pro: (Int, Int), ultra: (Int, Int)) -> ModelQuotaCap {
            switch effectiveTier {
            case .ultra, .ultraTrial: return ModelQuotaCap(maxRequests: ultra.0, maxTokens: ultra.1)
            case .pro, .proTrial: return ModelQuotaCap(maxRequests: pro.0, maxTokens: pro.1)
            case .free, .unknown: return ModelQuotaCap(maxRequests: free.0, maxTokens: free.1)
            }
        }

        switch m {
        case "gemini-4-neon":
            return pick(free: (0, 0), pro: (50, 15_000_000), ultra: (100, 15_000_000))
        case "gemini-4-carbon":
            return pick(free: (0, 0), pro: (0, 0), ultra: (150, 20_000_000))
        case "gemini-4-hydrogen", "gemini-helium":
            return pick(free: (50, 10_000_000), pro: (100, 25_000_000), ultra: (150, 35_000_000))
        case "gemini-3.1-pro-preview":
            return pick(free: (0, 0), pro: (50, 13_000_000), ultra: (100, 16_000_000))
        case "gemini-3.8-flash", "gemini-3.6-flash":
            return pick(free: (50, 5_000_000), pro: (100, 25_000_000), ultra: (150, 30_000_000))
        case "gemini-3-flash-preview":
            return pick(free: (50, 5_000_000), pro: (100, 11_000_000), ultra: (150, 15_000_000))
        case "gemini-3.5-flash-lite":
            return pick(free: (100, 11_000_000), pro: (100, 25_000_000), ultra: (150, 30_000_000))
        case "gemini-3.1-flash-lite":
            return pick(free: (100, 5_000_000), pro: (100, 11_000_000), ultra: (150, 15_000_000))
        default:
            return .unknown
        }
    }

    func baselineCap(for upstreamModel: String, tier: AccountTier) -> ModelQuotaCap {
        let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel)
        let effectiveTier = tier.quotaTier
        return Self.builtInCap(for: canonical, tier: effectiveTier)
    }

    func cap(for upstreamModel: String, tier: AccountTier) -> ModelQuotaCap {
        let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel)
        let effectiveTier = tier.quotaTier
        if let override = state.overrides[effectiveTier.rawValue]?[canonical] {
            return override.normalized()
        }
        if let imported = state.importedBaseline[effectiveTier.rawValue]?[canonical] {
            return imported.normalized()
        }
        return Self.builtInCap(for: canonical, tier: effectiveTier)
    }

    func isModified(upstreamModel: String, tier: AccountTier) -> Bool {
        let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel)
        let effectiveTier = tier.quotaTier
        return cap(for: canonical, tier: effectiveTier) != baselineCap(for: canonical, tier: effectiveTier)
    }

    func modifiedCount(in tier: AccountTier, models: [String]) -> Int {
        models.filter { isModified(upstreamModel: $0, tier: tier) }.count
    }

    func setCap(_ newCap: ModelQuotaCap, for upstreamModel: String, tier: AccountTier) {
        let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel)
        guard !canonical.isEmpty, !PlaygroundModelCatalog.isExcludedAlias(canonical) else { return }
        let effectiveTier = tier.quotaTier
        let clamped = newCap.normalized()
        let base = baselineCap(for: canonical, tier: effectiveTier)
        var next = state
        next.importedBaseline[effectiveTier.rawValue]?.removeValue(forKey: canonical)
        if next.importedBaseline[effectiveTier.rawValue]?.isEmpty == true {
            next.importedBaseline.removeValue(forKey: effectiveTier.rawValue)
        }
        if clamped == base {
            next.overrides[effectiveTier.rawValue]?.removeValue(forKey: canonical)
            if next.overrides[effectiveTier.rawValue]?.isEmpty == true {
                next.overrides.removeValue(forKey: effectiveTier.rawValue)
            }
        } else {
            next.overrides[effectiveTier.rawValue, default: [:]][canonical] = clamped
        }
        next.isImported = !next.importedBaseline.isEmpty
        save(next)
    }

    func restoreDefault(for upstreamModel: String, tier: AccountTier) {
        let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel)
        let effectiveTier = tier.quotaTier
        var next = state
        next.importedBaseline[effectiveTier.rawValue]?.removeValue(forKey: canonical)
        if next.importedBaseline[effectiveTier.rawValue]?.isEmpty == true {
            next.importedBaseline.removeValue(forKey: effectiveTier.rawValue)
        }
        next.overrides[effectiveTier.rawValue]?.removeValue(forKey: canonical)
        if next.overrides[effectiveTier.rawValue]?.isEmpty == true {
            next.overrides.removeValue(forKey: effectiveTier.rawValue)
        }
        next.isImported = !next.importedBaseline.isEmpty
        save(next)
    }

    func restoreAllDefaults() {
        save(PersistedState())
    }

    func exportJSON(models: [String]) -> String {
        let allInput = models + configuredUpstreamModels
        let uniqueModels = Array(Set(allInput.map(PlaygroundModelCatalog.canonicalUpstreamModel)))
            .filter { !$0.isEmpty && !PlaygroundModelCatalog.isExcludedAlias($0) }
            .sorted()
        var tiersObj: [String: Any] = [:]
        for tier in AccountTier.quotaTiers {
            var modelObj: [String: Any] = [:]
            for upstream in uniqueModels {
                let c = cap(for: upstream, tier: tier)
                let displayKey = PlaygroundModelCatalog.canonicalDisplayModel(upstream)
                modelObj[displayKey] = [
                    "maxRequests": c.maxRequests,
                    "maxTokens": c.maxTokens
                ]
            }
            tiersObj[tier.displayName] = modelObj
        }
        let root: [String: Any] = [
            "version": 1,
            "tiers": tiersObj
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    func previewImport(jsonString: String, knownModels: [String]) throws -> QuotaImportPreview {
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.emptyClipboard }
        guard let root = try? JSONValue.parse(trimmed),
              let rootObj = root.objectValue else {
            throw ImportError.invalidJSON
        }
        let tiersNode = rootObj["tiers"]?.objectValue ?? rootObj
        var parsedTiers: [String: [String: ModelQuotaCap]] = [:]
        var diffs: [QuotaImportDiffItem] = []

        for (rawTierName, modelsValue) in tiersNode {
            let tier = AccountTier(rawOrLegacy: rawTierName)
            guard AccountTier.quotaTiers.contains(tier),
                  let modelsMap = modelsValue.objectValue else { continue }
            for (rawModelKey, capValue) in modelsMap {
                let upstream = PlaygroundModelCatalog.canonicalUpstreamModel(rawModelKey)
                guard !upstream.isEmpty, !PlaygroundModelCatalog.isExcludedAlias(upstream) else { continue }
                let current = cap(for: upstream, tier: tier)
                var nextReq = current.maxRequests
                var nextTok = current.maxTokens
                var matchedAny = false

                if let obj = capValue.objectValue {
                    if let reqVal = obj["maxRequests"] ?? obj["requests"] ?? obj["rpd"],
                       let r = Self.importedQuotaValue(reqVal) {
                        nextReq = r
                        matchedAny = true
                    }
                    if let tokVal = obj["maxTokens"] ?? obj["tokens"] ?? obj["tpd"],
                       let t = Self.importedQuotaValue(tokVal) {
                        nextTok = t
                        matchedAny = true
                    }
                } else if let arr = capValue.arrayValue, arr.count >= 2,
                          let r = Self.importedQuotaValue(arr[0]), let t = Self.importedQuotaValue(arr[1]) {
                    nextReq = r
                    nextTok = t
                    matchedAny = true
                }
                guard matchedAny else { continue }

                let newCap = ModelQuotaCap(maxRequests: nextReq, maxTokens: nextTok)
                parsedTiers[tier.rawValue, default: [:]][upstream] = newCap
                let display = PlaygroundModelCatalog.canonicalDisplayModel(upstream)
                if nextReq != current.maxRequests {
                    diffs.append(QuotaImportDiffItem(
                        tier: tier, upstreamModel: upstream, displayModel: display,
                        metric: .requests, oldValue: current.maxRequests, newValue: nextReq
                    ))
                }
                if nextTok != current.maxTokens {
                    diffs.append(QuotaImportDiffItem(
                        tier: tier, upstreamModel: upstream, displayModel: display,
                        metric: .tokens, oldValue: current.maxTokens, newValue: nextTok
                    ))
                }
            }
        }

        guard !parsedTiers.isEmpty else { throw ImportError.invalidJSON }
        diffs.sort { ($0.tier.displayName, $0.displayModel, $0.metric.rawValue) < ($1.tier.displayName, $1.displayModel, $1.metric.rawValue) }
        return QuotaImportPreview(parsedTiers: parsedTiers, changes: diffs)
    }

    func applyImport(_ preview: QuotaImportPreview) {
        var next = state
        for (tierRaw, modelCaps) in preview.parsedTiers {
            let tier = AccountTier(rawOrLegacy: tierRaw)
            for (upstream, importedCap) in modelCaps {
                next.importedBaseline[tierRaw]?.removeValue(forKey: upstream)
                if importedCap == Self.builtInCap(for: upstream, tier: tier) {
                    next.overrides[tierRaw]?.removeValue(forKey: upstream)
                } else {
                    next.overrides[tierRaw, default: [:]][upstream] = importedCap
                }
            }
            if next.importedBaseline[tierRaw]?.isEmpty == true {
                next.importedBaseline.removeValue(forKey: tierRaw)
            }
            if next.overrides[tierRaw]?.isEmpty == true {
                next.overrides.removeValue(forKey: tierRaw)
            }
        }
        next.isImported = !next.importedBaseline.isEmpty
        save(next)
    }

    func computeModelStats(
        models: [String],
        catalogEntries: [PlaygroundCatalogEntry] = [],
        usesDefaults: Bool = true,
        accountModels: [UUID: [PlaygroundCatalogModel]] = [:],
        accounts: [AccountProfile],
        accountLabels: [UUID: String] = [:],
        accountTiers: [UUID: AccountTier] = [:],
        usageByAccount: [UUID: [String: ModelCycleUsage]],
        period: QuotaPeriod,
        scopedAccountID: UUID?,
        storageUnavailable: Bool = false,
        now: Date = .now
    ) -> (used: [ModelQuotaRowStat], unused: [ModelQuotaRowStat]) {
        let entryModels = catalogEntries.map(\.model.upstreamModel)
        let uniqueModels = Self.orderedUniqueUpstreamModels(
            models + entryModels,
            usageByAccount: usageByAccount,
            accounts: accounts,
            now: now
        )
        let targetAccounts: [AccountProfile] = {
            if let scopedAccountID {
                return accounts.filter { $0.id == scopedAccountID }
            }
            return accounts
        }()

        var usedRows: [ModelQuotaRowStat] = []
        var unusedRows: [ModelQuotaRowStat] = []

        for upstream in uniqueModels {
            let row = buildRowStat(
                upstreamModel: upstream,
                targetAccounts: targetAccounts,
                allAccounts: accounts,
                catalogEntries: catalogEntries,
                usesDefaults: usesDefaults,
                accountModels: accountModels,
                accountLabels: accountLabels,
                accountTiers: accountTiers,
                usageByAccount: usageByAccount,
                period: period,
                scopedAccountID: scopedAccountID,
                isSingleAccount: scopedAccountID != nil,
                storageUnavailable: storageUnavailable,
                now: now
            )
            if row.calls > 0 || row.tokens > 0 || row.isRestricted || row.hasRestrictedScopedAccount || row.lockedRequests > 0 || row.lockedTokens > 0 {
                usedRows.append(row)
            } else {
                unusedRows.append(row)
            }
        }

        usedRows.sort { a, b in
            if a.isRestricted != b.isRestricted { return a.isRestricted && !b.isRestricted }
            if abs(a.urgency - b.urgency) > 0.0001 { return a.urgency > b.urgency }
            if a.calls != b.calls { return a.calls > b.calls }
            return a.displayModel < b.displayModel
        }
        return (usedRows, unusedRows)
    }

    func buildRowStat(
        upstreamModel: String,
        targetAccounts: [AccountProfile],
        allAccounts: [AccountProfile],
        catalogEntries: [PlaygroundCatalogEntry] = [],
        usesDefaults: Bool = true,
        accountModels: [UUID: [PlaygroundCatalogModel]] = [:],
        accountLabels: [UUID: String] = [:],
        accountTiers: [UUID: AccountTier] = [:],
        usageByAccount: [UUID: [String: ModelCycleUsage]],
        period: QuotaPeriod,
        scopedAccountID: UUID? = nil,
        isSingleAccount: Bool,
        storageUnavailable: Bool = false,
        now: Date = .now
    ) -> ModelQuotaRowStat {
        var detailProfiles = allAccounts.isEmpty ? targetAccounts : allAccounts
        var historicalIDs: Set<UUID> = []
        let existingIDs = Set(detailProfiles.map(\.id))
        for (accID, modelMap) in usageByAccount where !existingIDs.contains(accID) && !modelMap.isEmpty {
            historicalIDs.insert(accID)
            let anyUsage = modelMap[upstreamModel] ?? modelMap.values.first
            let restoredLabel = accountLabels[accID]
                ?? (anyUsage?.lastKnownLabel).flatMap({ $0.isEmpty ? nil : $0 })
                ?? "历史账号"
            let restoredTier = ModelCycleUsage.latestTier(in: modelMap)
                ?? accountTiers[accID]
                ?? .unknown
            var session = StoredSession()
            session.accountTier = restoredTier
            detailProfiles.append(AccountProfile(
                id: accID,
                label: restoredLabel,
                isEnabled: false,
                session: session
            ))
        }

        let allPerAccount = detailProfiles.map { account in
            let cycleAccountTier = ModelCycleUsage.latestTier(in: usageByAccount[account.id])
            return accountStat(
                for: account,
                upstreamModel: upstreamModel,
                usage: usageByAccount[account.id]?[upstreamModel],
                historicalCycleTier: cycleAccountTier,
                period: period,
                catalogEntries: catalogEntries,
                usesDefaults: usesDefaults,
                accountModels: accountModels,
                storageUnavailable: storageUnavailable,
                now: now
            )
        }.sorted { a, b in
            if a.isRestricted != b.isRestricted { return a.isRestricted && !b.isRestricted }
            let ua = max(a.rawRequestRatio, a.rawTokenRatio * 0.85)
            let ub = max(b.rawRequestRatio, b.rawTokenRatio * 0.85)
            if abs(ua - ub) > 0.0001 { return ua > ub }
            return a.calls > b.calls
        }

        let displayModel = PlaygroundModelCatalog.canonicalDisplayModel(upstreamModel)
        if isSingleAccount {
            let singleID = scopedAccountID ?? targetAccounts.first?.id
            if let singleID, let single = allPerAccount.first(where: { $0.accountID == singleID }) {
                return ModelQuotaRowStat(
                    upstreamModel: upstreamModel, displayModel: displayModel, isSingleAccount: true,
                    calls: single.calls, tokens: single.tokens,
                    capRequests: single.capRequests, capTokens: single.capTokens,
                    solidRequests: single.solidRequests, lockedRequests: single.lockedRequests,
                    solidTokens: single.solidTokens, lockedTokens: single.lockedTokens,
                    exactCalls: Double(single.calls), exactTokens: Double(single.tokens),
                    exactCapRequests: Double(single.capRequests), exactCapTokens: Double(single.capTokens),
                    exactSolidRequests: Double(single.solidRequests), exactLockedRequests: Double(single.lockedRequests),
                    exactSolidTokens: Double(single.solidTokens), exactLockedTokens: Double(single.lockedTokens),
                    remainingRequests: single.remainingRequests, restriction: single.restriction,
                    retryableAfterLimit: single.retryableAfterLimit,
                    overCapWithoutRestriction: single.overCapWithoutRestriction,
                    hasRestrictedScopedAccount: single.isRestricted,
                    perAccount: allPerAccount
                )
            }
        }

        let scopedPerAccount: [AccountModelQuotaStat] = {
            if period.isPrevious {
                return allPerAccount
            }
            let targetIDs = Set(targetAccounts.map(\.id)).union(historicalIDs)
            return allPerAccount.filter { targetIDs.contains($0.accountID) }
        }()

        var calls = 0
        var tokens = 0
        var capR = 0
        var capT = 0
        var solidR = 0
        var lockedR = 0
        var solidT = 0
        var lockedT = 0
        var exactCalls = 0.0
        var exactTokens = 0.0
        var exactCapR = 0.0
        var exactCapT = 0.0
        var exactSolidR = 0.0
        var exactLockedR = 0.0
        var exactSolidT = 0.0
        var exactLockedT = 0.0
        var rem = 0
        var activeEligibleCount = 0
        var restrictedActiveCount = 0
        var retryableRestrictedCount = 0
        var hasUnknownCapReq = false
        var hasUnknownCapTok = false
        var hasUnknownRemReq = false

        for item in scopedPerAccount {
            calls = RequestRecord.add(calls, item.calls)
            tokens = RequestRecord.add(tokens, item.tokens)
            exactCalls += Double(item.calls)
            exactTokens += Double(item.tokens)
            if period.isPrevious {
                if item.capRequests < 0 {
                    hasUnknownCapReq = true
                } else {
                    capR = RequestRecord.add(capR, item.capRequests)
                    solidR = RequestRecord.add(solidR, item.solidRequests)
                    lockedR = RequestRecord.add(lockedR, item.lockedRequests)
                    exactCapR += Double(item.capRequests)
                    exactSolidR += Double(item.solidRequests)
                    exactLockedR += Double(item.lockedRequests)
                }
                if item.capTokens < 0 {
                    hasUnknownCapTok = true
                } else {
                    capT = RequestRecord.add(capT, item.capTokens)
                    solidT = RequestRecord.add(solidT, item.solidTokens)
                    lockedT = RequestRecord.add(lockedT, item.lockedTokens)
                    exactCapT += Double(item.capTokens)
                    exactSolidT += Double(item.solidTokens)
                    exactLockedT += Double(item.lockedTokens)
                }
                if item.capRequests != 0 || item.calls > 0 || item.isRestricted {
                    activeEligibleCount += 1
                    if item.isRestricted { restrictedActiveCount += 1 }
                }
            } else if item.isSchedulable && item.isEligible {
                if item.capRequests < 0 {
                    hasUnknownCapReq = true
                    if !item.isRestricted { hasUnknownRemReq = true }
                } else {
                    capR = RequestRecord.add(capR, item.capRequests)
                    solidR = RequestRecord.add(solidR, item.solidRequests)
                    lockedR = RequestRecord.add(lockedR, item.lockedRequests)
                    exactCapR += Double(item.capRequests)
                    exactSolidR += Double(item.solidRequests)
                    exactLockedR += Double(item.lockedRequests)
                    rem = RequestRecord.add(rem, item.remainingRequests)
                }
                if item.capTokens < 0 {
                    hasUnknownCapTok = true
                } else {
                    capT = RequestRecord.add(capT, item.capTokens)
                    solidT = RequestRecord.add(solidT, item.solidTokens)
                    lockedT = RequestRecord.add(lockedT, item.lockedTokens)
                    exactCapT += Double(item.capTokens)
                    exactSolidT += Double(item.solidTokens)
                    exactLockedT += Double(item.lockedTokens)
                }
                activeEligibleCount += 1
                if item.isRestricted {
                    restrictedActiveCount += 1
                    if item.retryableAfterLimit { retryableRestrictedCount += 1 }
                }
            } else if item.calls > 0 || item.tokens > 0 {
                capR = RequestRecord.add(capR, item.calls)
                capT = RequestRecord.add(capT, item.tokens)
                solidR = RequestRecord.add(solidR, item.calls)
                solidT = RequestRecord.add(solidT, item.tokens)
                exactCapR += Double(item.calls)
                exactCapT += Double(item.tokens)
                exactSolidR += Double(item.calls)
                exactSolidT += Double(item.tokens)
            }
        }

        let allRestricted = activeEligibleCount > 0 && restrictedActiveCount == activeEligibleCount
        let hasRestrictedInScope = scopedPerAccount.contains(where: \.isRestricted)
        let restriction: QuotaRestrictionKind = allRestricted ? .both : .none
        let poolRetryable = allRestricted && retryableRestrictedCount > 0
        let finalCapR = hasUnknownCapReq ? -1 : capR
        let finalCapT = hasUnknownCapTok ? -1 : capT
        let finalExactCapR = hasUnknownCapReq ? -1.0 : exactCapR
        let finalExactCapT = hasUnknownCapTok ? -1.0 : exactCapT
        let finalRem = (period.isPrevious || allRestricted) ? 0 : (hasUnknownRemReq ? -1 : rem)
        let overCap = !allRestricted && finalExactCapR > 0 && finalRem == 0 && (exactCalls >= finalExactCapR || (finalExactCapT > 0 && exactTokens >= finalExactCapT))

        return ModelQuotaRowStat(
            upstreamModel: upstreamModel, displayModel: displayModel, isSingleAccount: false,
            calls: calls, tokens: tokens, capRequests: finalCapR, capTokens: finalCapT,
            solidRequests: solidR, lockedRequests: lockedR,
            solidTokens: solidT, lockedTokens: lockedT,
            exactCalls: exactCalls, exactTokens: exactTokens,
            exactCapRequests: finalExactCapR, exactCapTokens: finalExactCapT,
            exactSolidRequests: exactSolidR, exactLockedRequests: exactLockedR,
            exactSolidTokens: exactSolidT, exactLockedTokens: exactLockedT,
            remainingRequests: finalRem, restriction: restriction,
            retryableAfterLimit: poolRetryable,
            overCapWithoutRestriction: overCap,
            hasRestrictedScopedAccount: hasRestrictedInScope,
            perAccount: allPerAccount
        )
    }

    func accountStat(
        for account: AccountProfile,
        upstreamModel: String,
        usage: ModelCycleUsage?,
        historicalCycleTier: AccountTier? = nil,
        period: QuotaPeriod,
        catalogEntries: [PlaygroundCatalogEntry] = [],
        usesDefaults: Bool = true,
        accountModels: [UUID: [PlaygroundCatalogModel]] = [:],
        storageUnavailable: Bool = false,
        now: Date = .now
    ) -> AccountModelQuotaStat {
        let canonical = PlaygroundModelCatalog.canonicalUpstreamModel(upstreamModel)
        let schedulable = !storageUnavailable
            && account.isEnabled
            && account.hasUsableLogin
            && account.verificationRequiredMessage == nil
        let effectiveTier: AccountTier = {
            if period.isPrevious {
                if let cycleTier = historicalCycleTier, cycleTier != .unknown { return cycleTier }
                if let histTier = usage?.lastKnownTier, histTier != .unknown { return histTier }
            }
            return account.session.accountTier
        }()
        var tierAdjustedAccount = account
        tierAdjustedAccount.session.accountTier = effectiveTier
        let eligible = Self.isAccountEligible(
            account: tierAdjustedAccount,
            upstreamModel: canonical,
            catalogEntries: catalogEntries,
            usesDefaults: usesDefaults,
            accountModels: accountModels
        )

        let calls = usage?.calls ?? 0
        let tokens = usage?.tokens ?? 0

        let (restriction, retryableAfterLimit): (QuotaRestrictionKind, Bool) = {
            if period.isPrevious {
                if usage?.hitRequestLimit == true && usage?.hitTokenLimit == true { return (.both, false) }
                if usage?.hitTokenLimit == true { return (.tokens, false) }
                if usage?.hitRequestLimit == true { return (.requests, false) }
                return (.none, false)
            }
            if let cd = account.cooldowns[canonical], cd.until > now {
                let reason = cd.reason.lowercased()
                let hasTok = reason.contains("日 token")
                let hasReq = reason.contains("日请求")
                if hasReq && hasTok { return (.both, false) }
                if hasTok { return (.tokens, false) }
                if hasReq { return (.requests, false) }
            }
            let clearedCut = account.cooldownClearedAt ?? .distantPast
            let unrecReq = usage?.hasUnrecoveredRequestLimit(after: clearedCut) == true
            let unrecTok = usage?.hasUnrecoveredTokenLimit(after: clearedCut) == true
            if unrecReq && unrecTok { return (.both, true) }
            if unrecTok { return (.tokens, true) }
            if unrecReq { return (.requests, true) }
            return (.none, false)
        }()

        let isRestricted = restriction != .none
        if !eligible && calls == 0 && tokens == 0 && !isRestricted {
            return AccountModelQuotaStat(
                accountID: account.id,
                accountLabel: account.label,
                accountTier: effectiveTier,
                isSchedulable: schedulable,
                isEligible: false,
                calls: 0,
                tokens: 0,
                capRequests: 0,
                capTokens: 0,
                solidRequests: 0,
                lockedRequests: 0,
                solidTokens: 0,
                lockedTokens: 0,
                remainingRequests: 0,
                restriction: .none,
                retryableAfterLimit: false,
                overCapWithoutRestriction: false
            )
        }

        let modelCap = cap(for: canonical, tier: effectiveTier)
        let solidR = modelCap.maxRequests < 0 ? 0 : min(modelCap.maxRequests, calls)
        let solidT = modelCap.maxTokens < 0 ? 0 : min(modelCap.maxTokens, tokens)

        if !period.isPrevious && (!schedulable || !eligible) {
            let lockedR = (isRestricted && modelCap.maxRequests >= 0) ? max(0, modelCap.maxRequests - solidR) : 0
            let lockedT = (isRestricted && modelCap.maxTokens >= 0) ? max(0, modelCap.maxTokens - solidT) : 0
            return AccountModelQuotaStat(
                accountID: account.id,
                accountLabel: account.label,
                accountTier: effectiveTier,
                isSchedulable: schedulable,
                isEligible: eligible,
                calls: calls,
                tokens: tokens,
                capRequests: modelCap.maxRequests,
                capTokens: modelCap.maxTokens,
                solidRequests: solidR,
                lockedRequests: lockedR,
                solidTokens: solidT,
                lockedTokens: lockedT,
                remainingRequests: 0,
                restriction: restriction,
                retryableAfterLimit: retryableAfterLimit,
                overCapWithoutRestriction: false
            )
        }

        let lockedR = (isRestricted && modelCap.maxRequests >= 0) ? max(0, modelCap.maxRequests - solidR) : 0
        let lockedT = (isRestricted && modelCap.maxTokens >= 0) ? max(0, modelCap.maxTokens - solidT) : 0
        let rem: Int = {
            if period.isPrevious || isRestricted { return 0 }
            if modelCap.maxRequests < 0 { return -1 }
            return max(0, modelCap.maxRequests - calls)
        }()
        let overCap = !period.isPrevious && !isRestricted && (
            (modelCap.maxRequests > 0 && calls >= modelCap.maxRequests)
                || (modelCap.maxTokens > 0 && tokens >= modelCap.maxTokens)
        )

        return AccountModelQuotaStat(
            accountID: account.id,
            accountLabel: account.label,
            accountTier: effectiveTier,
            isSchedulable: schedulable,
            isEligible: eligible,
            calls: calls,
            tokens: tokens,
            capRequests: modelCap.maxRequests,
            capTokens: modelCap.maxTokens,
            solidRequests: solidR,
            lockedRequests: lockedR,
            solidTokens: solidT,
            lockedTokens: lockedT,
            remainingRequests: rem,
            restriction: restriction,
            retryableAfterLimit: retryableAfterLimit,
            overCapWithoutRestriction: overCap
        )
    }

    private static func isAccountEligible(
        account: AccountProfile,
        upstreamModel: String,
        catalogEntries: [PlaygroundCatalogEntry],
        usesDefaults: Bool,
        accountModels: [UUID: [PlaygroundCatalogModel]]
    ) -> Bool {
        if PlaygroundModelCatalog.isExcludedAlias(upstreamModel) { return false }
        if let cached = accountModels[account.id], !cached.isEmpty {
            return cached.contains {
                $0.upstreamModel == upstreamModel && $0.isAvailable(to: account.session.accountTier)
            }
        }
        if let entry = catalogEntries.first(where: { $0.model.upstreamModel == upstreamModel }) {
            return entry.accepts(account, usesDefaults: usesDefaults, cachedModels: nil)
        }
        guard PlaygroundModelCatalog.resolve(upstreamModel) != nil else { return false }
        return account.supportsTierPriority(for: upstreamModel)
    }

    static func orderedUniqueUpstreamModels(
        _ catalogModels: [String],
        usageByAccount: [UUID: [String: ModelCycleUsage]],
        accounts: [AccountProfile],
        now: Date = .now,
        excludeAliases: Bool = true
    ) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        func add(_ raw: String) {
            let u = PlaygroundModelCatalog.canonicalUpstreamModel(raw)
            guard !u.isEmpty,
                  (!excludeAliases || !PlaygroundModelCatalog.isExcludedAlias(u)),
                  seen.insert(u).inserted else { return }
            ordered.append(u)
        }
        for model in catalogModels { add(model) }
        for base in PlaygroundModelCatalog.baseModels { add(base.upstreamModel) }
        for map in usageByAccount.values {
            for key in map.keys.sorted() { add(key) }
        }
        for account in accounts {
            for (model, _) in account.activeModelCooldowns(now: now) { add(model) }
        }
        return ordered
    }

    private static func importedQuotaValue(_ value: JSONValue) -> Int? {
        if value.isNull { return -1 }
        if let i = value.intValue { return i < 0 ? -1 : i }
        if let d = value.doubleValue, d.isFinite {
            if d < 0 { return -1 }
            let rounded = d.rounded()
            if let exact = Int(exactly: rounded) {
                return exact
            }
            return nil
        }
        if let s = value.stringValue {
            let cleaned = s.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if cleaned == "unknown" || cleaned == "未知" || cleaned == "-" { return -1 }
            if let i = Int(cleaned) { return i < 0 ? -1 : i }
            if let d = Double(cleaned), d.isFinite {
                if d < 0 { return -1 }
                let rounded = d.rounded()
                if let exact = Int(exactly: rounded) {
                    return exact
                }
            }
        }
        return nil
    }

    private func save(_ next: PersistedState) {
        state = next
        if let data = try? JSONEncoder().encode(next) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
