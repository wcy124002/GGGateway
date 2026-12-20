import Combine
import Foundation

struct InvocationHistoryFilter: Equatable, Hashable, Sendable {
    enum Range: String, CaseIterable, Identifiable, Sendable {
        case currentCycle = "本额度周期"
        case previousCycle = "上一额度周期"
        case last24Hours = "近 24 小时"
        case all = "全部时间"
        case custom = "自定义"

        var id: Self { self }

        var duration: TimeInterval? {
            switch self {
            case .last24Hours: return 24 * 60 * 60
            case .currentCycle, .previousCycle, .all, .custom: return nil
            }
        }
    }

    var range: Range = .currentCycle
    var customStart: Date?
    var customEnd: Date?
    var accountID: UUID?
    var protocolKind: APIProtocolKind?
    var model: String?
    var status: RequestStatus?
    var text = ""

    var activeFilterCount: Int {
        (range != .currentCycle ? 1 : 0)
            + (accountID != nil ? 1 : 0)
            + (model != nil ? 1 : 0)
            + (protocolKind != nil ? 1 : 0)
    }

    mutating func resetFiltersKeepingSearch() {
        let savedText = text
        self = InvocationHistoryFilter(text: savedText)
    }

    func matches(_ record: RequestRecord, now: Date, day: String, previousDay: String) -> Bool {
        if let protocolKind, record.protocolKind != protocolKind { return false }
        if !includes(status: record.status) { return false }

        let targetCanonicalModel = model.map(PlaygroundModelCatalog.canonicalUpstreamModel)
        func matchesModel(_ raw: String) -> Bool {
            guard let model, let targetCanonicalModel else { return true }
            return raw == model || PlaygroundModelCatalog.canonicalUpstreamModel(raw) == targetCanonicalModel
        }
        func matchesRange(dayKey: String, date: Date) -> Bool {
            switch range {
            case .currentCycle:
                return dayKey == day
            case .previousCycle:
                return dayKey == previousDay
            case .last24Hours:
                return date.addingTimeInterval(24 * 60 * 60) > now
            case .custom:
                let start = customStart ?? InvocationDay.interval(at: now).start
                let end = customEnd ?? now
                let lower = min(start, end)
                let upper = max(start, end)
                return date >= lower && date <= upper
            case .all:
                return true
            }
        }

        let hasAttempts = record.quotaAttempts?.isEmpty == false
        let scopeMatched: Bool
        if hasAttempts, let attempts = record.quotaAttempts {
            let directMatch = attempts.contains { attempt in
                (accountID == nil || attempt.accountID == accountID)
                    && matchesModel(attempt.upstreamModel.isEmpty ? record.filterModel : attempt.upstreamModel)
                    && matchesRange(dayKey: attempt.quotaDay ?? record.quotaDay, date: attempt.startedAt ?? record.startedAt)
            }
            if directMatch {
                scopeMatched = true
            } else if let finalAcc = record.accountID, !attempts.contains(where: { $0.accountID == finalAcc }) {
                let tailDate = attempts.compactMap(\.startedAt).max() ?? record.startedAt
                scopeMatched = (accountID == nil || finalAcc == accountID)
                    && matchesModel(record.filterModel)
                    && matchesRange(dayKey: record.latestQuotaDay, date: tailDate)
            } else {
                scopeMatched = false
            }
        } else {
            scopeMatched = (accountID == nil || record.accountID == accountID)
                && matchesModel(record.filterModel)
                && matchesRange(dayKey: record.quotaDay, date: record.startedAt)
        }
        guard scopeMatched else { return false }

        let statusLabel = record.status == .cancelled || record.httpStatus == 499 ? "取消" : ""
        return text.isEmpty || [record.model, record.upstreamModel, record.accountLabel, record.id, record.errorMessage ?? "",
                               record.errorStatus ?? "", record.httpStatus.map(String.init) ?? "", statusLabel]
            .contains { $0.localizedCaseInsensitiveContains(text) }
    }

    func matchingCandidateDates(for record: RequestRecord) -> [Date] {
        let targetCanonicalModel = model.map(PlaygroundModelCatalog.canonicalUpstreamModel)
        func matchesModel(_ raw: String) -> Bool {
            guard let model, let targetCanonicalModel else { return true }
            return raw == model || PlaygroundModelCatalog.canonicalUpstreamModel(raw) == targetCanonicalModel
        }
        if let attempts = record.quotaAttempts, !attempts.isEmpty {
            var dates = attempts.compactMap { attempt -> Date? in
                guard (accountID == nil || attempt.accountID == accountID),
                      matchesModel(attempt.upstreamModel.isEmpty ? record.filterModel : attempt.upstreamModel) else { return nil }
                return attempt.startedAt ?? record.startedAt
            }
            if let finalAcc = record.accountID,
               !attempts.contains(where: { $0.accountID == finalAcc }),
               (accountID == nil || finalAcc == accountID),
               matchesModel(record.filterModel) {
                dates.append(attempts.compactMap(\.startedAt).max() ?? record.startedAt)
            }
            return dates
        }
        guard (accountID == nil || record.accountID == accountID),
              matchesModel(record.filterModel) else { return [] }
        return [record.startedAt]
    }

    func includes(status actual: RequestStatus) -> Bool {
        guard let status else { return true }
        return actual == status || (status == .error && actual == .cancelled)
    }
}

struct InvocationCounts: Equatable, Sendable {
    var total = 0
    var succeeded = 0
    var failed = 0
    var cancelled = 0

    mutating func add(_ status: RequestStatus) {
        total += 1
        switch status {
        case .success: succeeded += 1
        case .error: failed += 1
        case .cancelled: cancelled += 1
        case .active: break
        }
    }
}

struct InvocationStatistics: Sendable {
    var counts = InvocationCounts()
    var inputTokens = 0
    var cachedTokens = 0
    var outputTokens = 0
    var thoughtsTokens = 0
    private var ttftTotal = 0
    private var ttftCount = 0
    private var streamedTokens = 0.0
    private var streamingMilliseconds = 0.0

    var averageTTFT: Int? { ttftCount > 0 ? ttftTotal / ttftCount : nil }
    var averageSpeed: Double? { streamingMilliseconds > 0 ? streamedTokens * 1_000 / streamingMilliseconds : nil }
    var successRate: Double? {
        let completed = counts.succeeded + counts.failed
        return completed > 0 ? Double(counts.succeeded) / Double(completed) : nil
    }
    var cacheHitRate: Double? { inputTokens > 0 ? Double(cachedTokens) / Double(inputTokens) : nil }
    var thoughtsRate: Double? { outputTokens > 0 ? Double(thoughtsTokens) / Double(outputTokens) : nil }

    mutating func add(_ record: RequestRecord) {
        counts.add(record.status)
        inputTokens = RequestRecord.add(inputTokens, record.totalInputTokens ?? 0)
        cachedTokens = RequestRecord.add(cachedTokens, min(record.inputTokens ?? 0, record.cachedTokens ?? 0))
        outputTokens = RequestRecord.add(outputTokens, record.generatedTokens ?? 0)
        thoughtsTokens = RequestRecord.add(thoughtsTokens, record.thoughtsTokens ?? 0)
        if record.status == .success, record.stream, let ttft = record.ttftMs {
            ttftTotal = RequestRecord.add(ttftTotal, ttft)
            ttftCount += 1
        }
        if let sample = record.generationSpeedSample {
            streamedTokens += Double(sample.tokens)
            streamingMilliseconds += Double(sample.milliseconds)
        }
    }
}

struct InvocationQueryResult: Sendable {
    var revision = 0
    var records: [RequestRecord] = []
    var dayCounts: [Date: Int] = [:]
    var counts = InvocationCounts()
    var statistics = InvocationStatistics()
    var nextExpiration: Date?
    var matchedBaseIDs: Set<String> = []

    func merging(live: [RequestRecord], filter: InvocationHistoryFilter, now: Date = .now) -> InvocationQueryResult {
        guard !live.isEmpty else { return self }
        let localCalendar = Calendar.current
        var normalized = filter
        normalized.text = normalized.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = normalized
        base.status = nil
        let day = InvocationDay.key(at: now)
        let previousDay = InvocationDay.previousKey(at: now)
        var out = self
        var appendedRecords = false
        for record in live {
            guard base.matches(record, now: now, day: day, previousDay: previousDay),
                  out.matchedBaseIDs.insert(record.id).inserted else { continue }
            out.counts.add(record.status)
            if let duration = normalized.range.duration {
                for candidateDate in base.matchingCandidateDates(for: record) {
                    let expiration = candidateDate.addingTimeInterval(duration)
                    guard expiration > now else { continue }
                    if out.nextExpiration.map({ expiration < $0 }) ?? true {
                        out.nextExpiration = expiration
                    }
                }
            }
            if normalized.includes(status: record.status) {
                out.records.append(record)
                out.dayCounts[localCalendar.startOfDay(for: record.startedAt), default: 0] += 1
                out.statistics.add(record)
                appendedRecords = true
            }
        }
        if appendedRecords {
            out.records.sort { lhs, rhs in
                lhs.startedAt == rhs.startedAt ? lhs.id > rhs.id : lhs.startedAt > rhs.startedAt
            }
        }
        return out
    }
}

struct ModelCycleUsage: Equatable, Sendable {
    var calls = 0
    var tokens = 0
    var hitRequestLimit = false
    var hitTokenLimit = false
    var lastSuccessAt: Date?
    var lastRequestLimitAt: Date?
    var lastTokenLimitAt: Date?
    var lastKnownLabel = ""
    var lastKnownTier: AccountTier = .unknown
    var lastTierAt: Date?

    private static func tierRank(_ tier: AccountTier) -> Int {
        switch tier {
        case .ultra: return 5
        case .ultraTrial: return 4
        case .pro: return 3
        case .proTrial: return 2
        case .free: return 1
        case .unknown: return 0
        }
    }

    static func latestTier(in modelMap: [String: ModelCycleUsage]?) -> AccountTier? {
        guard let modelMap else { return nil }
        let candidates = modelMap.filter { $0.value.lastKnownTier != .unknown }
        guard !candidates.isEmpty else { return nil }
        return candidates.max(by: { lhs, rhs in
            switch (lhs.value.lastTierAt, rhs.value.lastTierAt) {
            case let (l?, r?):
                if l != r { return l < r }
            case (nil, _?):
                return true
            case (_?, nil):
                return false
            case (nil, nil):
                break
            }
            let lr = tierRank(lhs.value.lastKnownTier)
            let rr = tierRank(rhs.value.lastKnownTier)
            if lr != rr { return lr < rr }
            return lhs.key > rhs.key
        })?.value.lastKnownTier
    }

    func hasUnrecoveredRequestLimit(after clearedCut: Date) -> Bool {
        guard let limAt = lastRequestLimitAt, limAt > clearedCut else { return false }
        if let succAt = lastSuccessAt, succAt >= limAt { return false }
        return true
    }

    func hasUnrecoveredTokenLimit(after clearedCut: Date) -> Bool {
        guard let limAt = lastTokenLimitAt, limAt > clearedCut else { return false }
        if let succAt = lastSuccessAt, succAt >= limAt { return false }
        return true
    }

    static func apply(_ item: RequestRecord, targetDay: String? = nil, into map: inout [UUID: [String: ModelCycleUsage]]) {
        if let attempts = item.quotaAttempts {
            for attempt in attempts {
                let attemptDay = attempt.quotaDay ?? item.quotaDay
                if let targetDay, attemptDay != targetDay { continue }
                let rawModel = attempt.upstreamModel.isEmpty ? item.filterModel : attempt.upstreamModel
                let upstream = PlaygroundModelCatalog.canonicalUpstreamModel(rawModel)
                guard !upstream.isEmpty else { continue }
                let attemptDate = attempt.startedAt ?? item.startedAt
                var usage = map[attempt.accountID, default: [:]][upstream, default: ModelCycleUsage()]
                if let label = attempt.accountLabel, !label.isEmpty { usage.lastKnownLabel = label }
                else if item.accountID == attempt.accountID, !item.accountLabel.isEmpty { usage.lastKnownLabel = item.accountLabel }
                let candidateTier: AccountTier? = {
                    if let tier = attempt.accountTier, tier != .unknown { return tier }
                    if item.accountID == attempt.accountID, let tier = item.accountTier, tier != .unknown { return tier }
                    return nil
                }()
                if let candidateTier, usage.lastTierAt.map({ attemptDate >= $0 }) ?? true {
                    usage.lastKnownTier = candidateTier
                    usage.lastTierAt = attemptDate
                }
                if attempt.hitRequestLimit {
                    usage.hitRequestLimit = true
                    if usage.lastRequestLimitAt.map({ attemptDate > $0 }) ?? true {
                        usage.lastRequestLimitAt = attemptDate
                    }
                }
                if attempt.hitTokenLimit {
                    usage.hitTokenLimit = true
                    if usage.lastTokenLimitAt.map({ attemptDate > $0 }) ?? true {
                        usage.lastTokenLimitAt = attemptDate
                    }
                }
                if attempt.countedCall {
                    usage.calls = RequestRecord.add(usage.calls, 1)
                    usage.tokens = RequestRecord.add(usage.tokens, max(0, attempt.tokens))
                    if usage.lastSuccessAt.map({ attemptDate > $0 }) ?? true {
                        usage.lastSuccessAt = attemptDate
                    }
                }
                map[attempt.accountID, default: [:]][upstream] = usage
            }
            return
        }
        if let targetDay, item.quotaDay != targetDay { return }
        guard let accID = item.accountID else { return }
        let upstream = PlaygroundModelCatalog.canonicalUpstreamModel(item.filterModel)
        guard !upstream.isEmpty else { return }
        map[accID, default: [:]][upstream, default: ModelCycleUsage()].recordLegacy(item)
    }

    mutating func recordLegacy(_ item: RequestRecord) {
        if !item.accountLabel.isEmpty { lastKnownLabel = item.accountLabel }
        if let tier = item.accountTier, tier != .unknown, lastTierAt.map({ item.startedAt >= $0 }) ?? true {
            lastKnownTier = tier
            lastTierAt = item.startedAt
        }
        if item.httpStatus == 429 {
            let msg = (item.errorMessage ?? "").lowercased()
            guard !msg.contains("per minute") else { return }
            if msg.contains("日 token") || (msg.contains("per day") && msg.contains("token")) {
                hitTokenLimit = true
                if lastTokenLimitAt.map({ item.startedAt > $0 }) ?? true {
                    lastTokenLimitAt = item.startedAt
                }
            } else if msg.contains("日请求") || (msg.contains("per day") && !msg.contains("token")) {
                hitRequestLimit = true
                if lastRequestLimitAt.map({ item.startedAt > $0 }) ?? true {
                    lastRequestLimitAt = item.startedAt
                }
            }
            return
        }
        guard item.status == .success || item.totalInputTokens != nil || item.generatedTokens != nil || item.totalTokens != nil else { return }
        calls = RequestRecord.add(calls, 1)
        tokens = RequestRecord.add(tokens, item.effectiveQuotaTokens)
        if lastSuccessAt.map({ item.startedAt > $0 }) ?? true {
            lastSuccessAt = item.startedAt
        }
    }
}

struct InvocationHistory: Equatable, Sendable {
    struct FlushedRecordEntry: Equatable, Sendable {
        let revision: Int
        let record: RequestRecord
    }

    var day = ""
    var previousDay = ""
    var today = InvocationCounts()
    var accountsToday: [UUID: InvocationCounts] = [:]
    var currentCycleUsage: [UUID: [String: ModelCycleUsage]] = [:]
    var previousCycleUsage: [UUID: [String: ModelCycleUsage]] = [:]
    var accountLabels: [UUID: String] = [:]
    var accountTiers: [UUID: AccountTier] = [:]
    var models: Set<String> = []
    var modelCountsByDay: [String: [String: Int]] = [:]
    var latest: [RequestRecord] = []
    var recentFlushed: [FlushedRecordEntry] = []
    var fullRebuildRevision = 0
    var savedCount = 0
    var savedBytes = 0
    var revision = 0

    init(day: String = "", previousDay: String = "", revision: Int = 0) {
        self.day = day
        self.previousDay = previousDay
        self.revision = revision
        self.fullRebuildRevision = revision
        self.latest = []
    }

    func bridgedRecords(after baseRevision: Int) -> [RequestRecord] {
        guard baseRevision >= fullRebuildRevision, revision > baseRevision else { return [] }
        return recentFlushed.compactMap { $0.revision > baseRevision ? $0.record : nil }
    }

    func todayCounts(accountID: UUID? = nil, live: [RequestRecord], at date: Date = .now) -> InvocationCounts {
        let current = InvocationDay.key(at: date)
        var counts = day == current ? (accountID.map { accountsToday[$0] ?? InvocationCounts() } ?? today) : InvocationCounts()
        for record in live where record.quotaDay == current && (accountID == nil || record.accountID == accountID) {
            counts.add(record.status)
        }
        return counts
    }

    func cycleModelUsage(previous: Bool, live: [RequestRecord], at date: Date = .now) -> [UUID: [String: ModelCycleUsage]] {
        let curKey = InvocationDay.key(at: date)
        let prevKey = InvocationDay.previousKey(at: date)
        let targetKey = previous ? prevKey : curKey
        var map: [UUID: [String: ModelCycleUsage]]
        if !previous && day == curKey {
            map = currentCycleUsage
        } else if previous && previousDay == prevKey {
            map = previousCycleUsage
        } else if previous && day == prevKey {
            map = currentCycleUsage
        } else {
            map = [:]
        }
        for record in live {
            ModelCycleUsage.apply(record, targetDay: targetKey, into: &map)
        }
        return map
    }
}

final class InvocationStore: ObservableObject, @unchecked Sendable {
    static let defaultMaxStorageMB = 100
    static let maxArchiveBytes = defaultMaxStorageMB * 1024 * 1024
    private static let maxSegmentBytes = 512 * 1024
    private static let maxInMemoryBytes = 8 * 1024 * 1024

    @Published private(set) var history = InvocationHistory()

    private struct IndexedRecord {
        let summary: RequestRecord
        let offset: Int
        let size: Int
    }

    private struct Segment {
        let url: URL
        let day: String
        var bytes: Int
        var entries: [IndexedRecord]
    }

    private let queue = DispatchQueue(label: "com.gggateway.app.invocations", qos: .userInitiated)
    private let directory: URL?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var maxArchiveBytes: Int
    private var retentionDays: Int
    private var retain: Bool
    private var segments: [Segment] = []
    private var inMemory: [(record: RequestRecord, bytes: Int)] = []
    private var pending: [RequestRecord] = []
    private var publicationCallbacks: [@MainActor @Sendable () -> Void] = []
    private var flushScheduled = false
    private var revision = 0
    private var cachedSnapshot: InvocationHistory?
    private var accumulatedIDs: Set<String> = []

    init(
        directory: URL?,
        retain: Bool,
        maxStorageMB: Int = InvocationStore.defaultMaxStorageMB,
        retentionDays: Int
    ) {
        self.directory = directory
        self.retain = retain
        self.maxArchiveBytes = Self.archiveBytes(for: maxStorageMB)
        self.retentionDays = min(180, max(1, retentionDays))
        queue.async { [self] in
            loadIndex()
            publish(forceFullRebuild: true)
        }
    }

    func append(_ record: RequestRecord, onPublished: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [self] in
            pending.append(record)
            if let onPublished { publicationCallbacks.append(onPublished) }
            if flushScheduled {
                if pending.count >= 64 { publish() }
                return
            }

            flushScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self else { return }
                self.flushScheduled = false
                if !self.pending.isEmpty { self.publish() }
            }
            publish()
        }
    }

    func updatePolicy(
        retain: Bool,
        maxStorageMB: Int = InvocationStore.defaultMaxStorageMB,
        retentionDays: Int
    ) {
        let maxBytes = Self.archiveBytes(for: maxStorageMB)
        queue.async { [self] in
            let days = min(180, max(1, retentionDays))
            guard self.retain != retain || self.maxArchiveBytes != maxBytes || self.retentionDays != days else { return }
            _ = flushPending()
            self.retain = retain
            self.maxArchiveBytes = maxBytes
            self.retentionDays = days
            publish(forceFullRebuild: true)
        }
    }

    private static func archiveBytes(for megabytes: Int) -> Int {
        let scale = 1024 * 1024
        return min(max(1, megabytes), Int.max / scale) * scale
    }

    func refresh() {
        queue.async { [self] in
            if !pending.isEmpty || historyDay != InvocationDay.key() { publish() }
        }
    }

    func clear() {
        queue.async { [self] in
            pending.removeAll()
            inMemory.removeAll()
            segments.removeAll { remove($0.url) }
            publish(forceFullRebuild: true)
        }
    }

    func query(_ filter: InvocationHistoryFilter, live: [RequestRecord] = []) async -> InvocationQueryResult {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let now = Date()
                let localCalendar = Calendar.current
                let day = InvocationDay.key(at: now)
                let previousDay = InvocationDay.previousKey(at: now)
                var base = filter
                base.status = nil
                var result = InvocationQueryResult(revision: self.revision)
                func include(_ record: RequestRecord) {
                    guard base.matches(record, now: now, day: day, previousDay: previousDay),
                          result.matchedBaseIDs.insert(record.id).inserted else { return }
                    result.counts.add(record.status)
                    if let duration = filter.range.duration {
                        for candidateDate in base.matchingCandidateDates(for: record) {
                            let expiration = candidateDate.addingTimeInterval(duration)
                            guard expiration > now else { continue }
                            if result.nextExpiration.map({ expiration < $0 }) ?? true {
                                result.nextExpiration = expiration
                            }
                        }
                    }
                    if filter.includes(status: record.status) {
                        result.records.append(record)
                        result.dayCounts[localCalendar.startOfDay(for: record.startedAt), default: 0] += 1
                        result.statistics.add(record)
                    }
                }
                forEachSummary(include)
                live.forEach(include)
                result.records.sort(by: Self.newest)
                continuation.resume(returning: result)
            }
        }
    }

    func detail(id: String) async -> RequestRecord? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let record = pending.first(where: { $0.id == id }) ?? inMemory.first(where: { $0.record.id == id })?.record {
                    continuation.resume(returning: record)
                    return
                }
                for segment in segments.reversed() {
                    guard let entry = segment.entries.first(where: { $0.summary.id == id }) else { continue }
                    let record = read(from: segment.url, entry: entry)
                    continuation.resume(returning: record ?? entry.summary)
                    return
                }
                continuation.resume(returning: nil)
            }
        }
    }

    private var historyDay = ""

    private static func accumulate(_ record: RequestRecord, day: String, prevDay: String, into snapshot: inout InvocationHistory) {
        if !record.filterModel.isEmpty { snapshot.models.insert(record.filterModel) }
        if let accountID = record.accountID {
            if !record.accountLabel.isEmpty { snapshot.accountLabels[accountID] = record.accountLabel }
            if let tier = record.accountTier, tier != .unknown { snapshot.accountTiers[accountID] = tier }
            if record.quotaDay == day {
                snapshot.accountsToday[accountID, default: InvocationCounts()].add(record.status)
            }
        }
        if let attempts = record.quotaAttempts {
            for att in attempts {
                if let label = att.accountLabel, !label.isEmpty { snapshot.accountLabels[att.accountID] = label }
                if let tier = att.accountTier, tier != .unknown { snapshot.accountTiers[att.accountID] = tier }
            }
        }
        if record.quotaDay == day {
            snapshot.today.add(record.status)
        }
        ModelCycleUsage.apply(record, targetDay: day, into: &snapshot.currentCycleUsage)
        ModelCycleUsage.apply(record, targetDay: prevDay, into: &snapshot.previousCycleUsage)
        let index = snapshot.latest.firstIndex { Self.newest(record, $0) } ?? snapshot.latest.endIndex
        if index < 5 {
            snapshot.latest.insert(record, at: index)
            if snapshot.latest.count > 5 { snapshot.latest.removeLast() }
        }
    }

    private func publish(forceFullRebuild: Bool = false) {
        let flushed = flushPending()
        let now = Date()
        let didPrune = prune(at: now)
        revision += 1
        let day = InvocationDay.key(at: now)
        let prevDay = InvocationDay.previousKey(at: now)
        historyDay = day

        let snapshot: InvocationHistory
        if !forceFullRebuild, !didPrune, var incremental = cachedSnapshot,
           incremental.day == day, incremental.previousDay == prevDay,
           flushed.allSatisfy({ !accumulatedIDs.contains($0.id) }) {
            for record in flushed {
                accumulatedIDs.insert(record.id)
                Self.accumulate(record, day: day, prevDay: prevDay, into: &incremental)
                incremental.recentFlushed.append(InvocationHistory.FlushedRecordEntry(revision: revision, record: record))
            }
            if incremental.recentFlushed.count > 256 {
                incremental.recentFlushed.removeFirst(incremental.recentFlushed.count - 256)
            }
            incremental.revision = revision
            incremental.savedCount = segments.reduce(0) { $0 + $1.entries.count }
            incremental.savedBytes = segments.reduce(0) { $0 + $1.bytes }
            cachedSnapshot = incremental
            snapshot = incremental
        } else {
            var rebuilt = InvocationHistory(day: day, previousDay: prevDay, revision: revision)
            var seen: Set<String> = []
            forEachSummary { record in
                seen.insert(record.id)
                Self.accumulate(record, day: day, prevDay: prevDay, into: &rebuilt)
            }
            if !forceFullRebuild {
                rebuilt.fullRebuildRevision = cachedSnapshot?.fullRebuildRevision ?? revision
                var preserved = (cachedSnapshot?.recentFlushed ?? []).filter { seen.contains($0.record.id) }
                for record in flushed where seen.contains(record.id) {
                    preserved.append(InvocationHistory.FlushedRecordEntry(revision: revision, record: record))
                }
                if preserved.count > 256 {
                    preserved.removeFirst(preserved.count - 256)
                }
                rebuilt.recentFlushed = preserved
            }
            rebuilt.savedCount = segments.reduce(0) { $0 + $1.entries.count }
            rebuilt.savedBytes = segments.reduce(0) { $0 + $1.bytes }
            accumulatedIDs = seen
            cachedSnapshot = rebuilt
            snapshot = rebuilt
        }

        let result = snapshot
        let callbacks = publicationCallbacks
        publicationCallbacks.removeAll(keepingCapacity: true)
        DispatchQueue.main.async { [weak self] in
            self?.history = result
            // Hand off completed records in the same main-queue update as the new history.
            for callback in callbacks { callback() }
        }
    }

    private func forEachSummary(_ body: (RequestRecord) -> Void) {
        for segment in segments {
            for entry in segment.entries { body(entry.summary) }
        }
        for item in inMemory { body(item.record) }
        pending.forEach(body)
    }

    private static func newest(_ lhs: RequestRecord, _ rhs: RequestRecord) -> Bool {
        lhs.startedAt == rhs.startedAt ? lhs.id > rhs.id : lhs.startedAt > rhs.startedAt
    }

    private func flushPending() -> [RequestRecord] {
        guard !pending.isEmpty else { return [] }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        var flushedSummaries: [RequestRecord] = []
        let days = Dictionary(grouping: batch, by: \.latestQuotaDay)
        for (day, records) in days.sorted(by: { $0.key < $1.key }) {
            let encoded = records.compactMap { record -> (RequestRecord, Data)? in
                guard let data = try? encoder.encode(record) else { return nil }
                return (record, data)
            }
            for (record, _) in encoded {
                var summary = record
                summary.events = []
                flushedSummaries.append(summary)
            }
            if retain, let directory, persist(encoded, day: day, in: directory) { continue }
            for (record, data) in encoded {
                inMemory.append((record, data.count))
            }
        }
        return flushedSummaries
    }

    private func persist(_ records: [(RequestRecord, Data)], day: String, in directory: URL) -> Bool {
        guard !records.isEmpty else { return true }
        let existing = segments.lastIndex { $0.day == day }.flatMap { index in
            segments[index].bytes < Self.maxSegmentBytes ? index : nil
        }
        let url = existing.map { segments[$0].url }
            ?? directory.appendingPathComponent("\(day)_\(Int64(Date().timeIntervalSince1970 * 1_000))_\(UUID().uuidString).jsonl")
        do {
            let file = try existing.map { _ in try FileHandle(forWritingTo: url) }
            defer { try? file?.close() }
            let actualSize = try file.map { Int(try $0.seekToEnd()) } ?? 0
            var bytes = Data()
            var entries: [IndexedRecord] = []
            // A newline isolates a partial final line left by an interrupted write.
            if actualSize > 0 { bytes.append(0x0a) }
            for (record, data) in records {
                var summary = record
                summary.events = []
                entries.append(IndexedRecord(summary: summary, offset: actualSize + bytes.count, size: data.count))
                bytes.append(data)
                bytes.append(0x0a)
            }

            if let existing, let file {
                do {
                    try file.write(contentsOf: bytes)
                } catch {
                    try? file.truncate(atOffset: UInt64(actualSize))
                    throw error
                }
                segments[existing].bytes = actualSize + bytes.count
                segments[existing].entries.append(contentsOf: entries)
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var protectedDirectory = directory
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                try? protectedDirectory.setResourceValues(resourceValues)
                try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                segments.append(Segment(url: url, day: day, bytes: bytes.count, entries: entries))
            }
            return true
        } catch {
            DiagnosticLogger.shared.warn("记录", "无法保存调用记录，本次使用期间仍可查看。")
            return false
        }
    }

    private func read(from url: URL, entry: IndexedRecord) -> RequestRecord? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        do {
            try file.seek(toOffset: UInt64(entry.offset))
            guard let data = try file.read(upToCount: entry.size) else { return nil }
            return try decoder.decode(RequestRecord.self, from: data)
        } catch {
            return nil
        }
    }

    private func loadIndex() {
        guard let directory, let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = firstRetainedDay(at: .now)
        var budget = maxArchiveBytes
        var budgetExhausted = false
        for url in urls.filter({ $0.pathExtension == "jsonl" }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let day = String(url.lastPathComponent.prefix(10))
            if day < cutoff || budgetExhausted {
                _ = remove(url)
                continue
            }
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            guard size <= budget else {
                budgetExhausted = true
                _ = remove(url)
                continue
            }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            guard data.count <= budget else {
                budgetExhausted = true
                _ = remove(url)
                continue
            }
            var entries: [IndexedRecord] = []
            for line in data.split(separator: 0x0a) {
                guard var record = try? decoder.decode(RequestRecord.self, from: line),
                      record.latestQuotaDay == day || record.quotaDay == day else { continue }
                record.events = []
                entries.append(IndexedRecord(summary: record, offset: line.startIndex, size: line.count))
            }
            guard !entries.isEmpty else {
                _ = remove(url)
                continue
            }
            segments.append(Segment(url: url, day: day, bytes: data.count, entries: entries))
            budget -= data.count
        }
        segments.reverse()
    }

    private func firstRetainedDay(at now: Date) -> String {
        let first = InvocationDay.calendar.date(byAdding: .day, value: 1 - retentionDays, to: now) ?? now
        return InvocationDay.key(at: first)
    }

    private func prune(at now: Date) -> Bool {
        let initialMemCount = inMemory.count
        let initialSegCount = segments.count
        let cutoff = firstRetainedDay(at: now)
        inMemory.removeAll { $0.record.latestQuotaDay < cutoff }
        var memoryBytes = inMemory.reduce(0) { $0 + $1.bytes }
        if memoryBytes > Self.maxInMemoryBytes {
            // A request can finish after newer requests, including across a quota-day boundary.
            inMemory.sort { Self.newest($1.record, $0.record) }
            var removals = 0
            while memoryBytes > Self.maxInMemoryBytes, removals < inMemory.count {
                memoryBytes -= inMemory[removals].bytes
                removals += 1
            }
            inMemory.removeFirst(removals)
        }
        segments.removeAll { $0.day < cutoff && remove($0.url) }
        var total = segments.reduce(0) { $0 + $1.bytes }
        if total > maxArchiveBytes {
            for index in segments.indices.sorted(by: { segments[$0].url.lastPathComponent < segments[$1].url.lastPathComponent }) {
                if total <= maxArchiveBytes { break }
                if remove(segments[index].url) {
                    total -= segments[index].bytes
                    segments[index].entries.removeAll()
                    segments[index].bytes = 0
                }
            }
            segments.removeAll { $0.bytes == 0 }
        }
        return inMemory.count != initialMemCount || segments.count != initialSegCount
    }

    private func remove(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return !FileManager.default.fileExists(atPath: url.path)
        }
    }
}
