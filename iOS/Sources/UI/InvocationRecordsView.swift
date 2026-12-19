import SwiftUI

struct InvocationRecordsView: View {
    @EnvironmentObject private var invocations: InvocationStore
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var pool: WebViewSignerPool
    @Binding var filter: InvocationHistoryFilter
    @State private var diskResult: InvocationQueryResult?
    @State private var loadedQuery: DiskQuery?
    @State private var inFlightQuery: DiskQuery?
    @State private var queryGeneration = 0
    @State private var expirationRevision = 0
    @State private var limit = 50
    @State private var selected: RequestRecord?
    @State private var showsClear = false
    @State private var showsFilterSheet = false

    private struct DiskQuery: Equatable {
        let filter: InvocationHistoryFilter
        let revision: Int
        let expirationRevision: Int
    }

    private var accent: Color { AppTheme.accent }

    private var accountNames: [UUID: String] {
        invocations.history.accountLabels.merging(
            Dictionary(uniqueKeysWithValues: pool.accounts.map { ($0.id, $0.label) })
        ) { _, current in current }
    }

    var body: some View {
        let result: InvocationQueryResult? = diskResult.map { base in
            let bridged = invocations.history.bridgedRecords(after: base.revision)
            return base.merging(live: bridged + server.liveInvocations, filter: filter)
        }
        let records = result?.records ?? []
        let diskQuery = DiskQuery(
            filter: filter, revision: invocations.history.revision, expirationRevision: expirationRevision
        )

        VStack(spacing: 0) {
            pinnedFilterHeader(counts: result?.counts ?? InvocationCounts())

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if let result {
                        VStack(alignment: .leading, spacing: 12) {
                            InvocationStatCards(statistics: result.statistics)
                            HStack {
                                let prefix = filter.range == .currentCycle ? "本额度周期 · " : ""
                                Text("\(prefix)共 \(records.count.formatted()) 条")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(AppTheme.textSecondary)
                                Spacer()
                                if server.isRunning {
                                    DotStatusText(title: "实时", color: AppTheme.success)
                                }
                            }
                            .padding(.horizontal, 2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                    }

                    if result == nil {
                        ProgressView("正在读取调用记录")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else if records.isEmpty {
                        CompatContentUnavailableView(
                            "暂无调用记录", systemImage: "list.bullet.rectangle",
                            description: Text(filter == InvocationHistoryFilter() ? "客户端发送请求后会在这里显示。" : "没有符合当前筛选的请求。")
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    } else {
                        let dayGroups = GatewayTime.groupByDay(Array(records.prefix(limit)), date: \.startedAt)
                        let dayCounts = result?.dayCounts ?? [:]
                        ForEach(dayGroups) { group in
                            Section {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(group.items) { record in
                                        if record.id != group.items.first?.id { Divider().padding(.horizontal, 12) }
                                        Button { selected = record } label: {
                                            InvocationRow(record: record)
                                                .padding(12)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius))
                                .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius).strokeBorder(AppTheme.hairline))
                                .padding(.horizontal, 16)
                                .padding(.bottom, 6)
                            } header: {
                                StickyDateHeader(
                                    title: GatewayTime.dayHeader(group.day),
                                    count: dayCounts[group.day]
                                )
                            }
                        }
                        if records.count > limit {
                            Button("加载更多") { limit += 50 }
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .padding(.horizontal, 16)
                                .padding(.top, 6)
                        }
                    }
                }
                .padding(.bottom, 16)
            }
        }
        .onAppear {
            ensureLoaded(diskQuery)
        }
        .onChange(of: diskQuery) {  newQuery in
            ensureLoaded(newQuery)
        }
        .task(id: result?.nextExpiration) {
            guard let expiration = result?.nextExpiration else { return }
            do {
                while Date() < expiration {
                    try await Task.sleep(for: .seconds(max(0, expiration.timeIntervalSinceNow) + 0.05))
                }
            } catch { return }
            if !Task.isCancelled { expirationRevision += 1 }
        }
        .onChange(of: filter) {  _ in limit = 50 }
        .sheet(item: $selected) { InvocationDetailSheet(record: $0).appPresentationTheme() }
        .sheet(isPresented: $showsFilterSheet) {
            InvocationFilterSheet(filter: $filter, accountNames: accountNames)
                .appPresentationTheme()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    showsClear = true
                } label: {
                    Label("清空调用记录", systemImage: "trash")
                }
                .disabled(invocations.history.latest.isEmpty && server.liveInvocations.isEmpty)
            }
        }
        .confirmationDialog("清空调用记录？", isPresented: $showsClear, titleVisibility: .visible) {
            Button("清空调用记录", role: .destructive) {
                queryGeneration &+= 1
                inFlightQuery = nil
                loadedQuery = nil
                diskResult = InvocationQueryResult(revision: invocations.history.revision)
                invocations.clear()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func ensureLoaded(_ target: DiskQuery) {
        if loadedQuery == target, diskResult != nil {
            if inFlightQuery != nil {
                queryGeneration &+= 1
                inFlightQuery = nil
            }
            return
        }
        if inFlightQuery == target { return }
        inFlightQuery = target
        queryGeneration &+= 1
        let generation = queryGeneration
        var currentFilter = target.filter
        currentFilter.text = currentFilter.text.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            let loaded = await invocations.query(currentFilter)
            guard generation == queryGeneration else { return }
            diskResult = loaded
            loadedQuery = target
            inFlightQuery = nil
        }
    }

    private func pinnedFilterHeader(counts: InvocationCounts) -> some View {
        let activeCount = filter.activeFilterCount
        let chips = activeChips

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                statusSegmentedControl(counts: counts)

                Button {
                    showsFilterSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.footnote.weight(.semibold))
                        Text("筛选")
                            .font(.footnote.weight(.semibold))
                        if activeCount > 0 {
                            Text("\(activeCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(AppTheme.accentContrast)
                                .padding(.horizontal, 5)
                                .frame(minWidth: 18, minHeight: 18)
                                .background(accent, in: Capsule())
                        }
                    }
                    .foregroundStyle(activeCount > 0 ? accent : AppTheme.textPrimary)
                    .padding(.horizontal, 11)
                    .frame(height: 32)
                    .background(
                        activeCount > 0 ? AppTheme.accentSoft : AppTheme.tertiarySurface,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }

            if !chips.isEmpty {
                FlowWrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(chips) { chip in
                        Button(action: chip.onRemove) {
                            HStack(spacing: 4) {
                                Text(chip.title)
                                    .font(chip.isMonospaced ? .system(.caption, design: .monospaced).weight(.medium) : .footnote.weight(.medium))
                                    .lineLimit(1)
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .frame(width: 18, height: 18)
                                    .background(accent.opacity(0.16), in: Circle())
                            }
                            .foregroundStyle(accent)
                            .padding(.leading, 10)
                            .padding(.trailing, 5)
                            .frame(minHeight: 28)
                            .background(AppTheme.accentSoft, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if chips.count > 1 {
                        Button("全部清除") {
                            filter.resetFiltersKeepingSearch()
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 28)
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .background(AppTheme.background)
    }

    private func statusSegmentedControl(counts: InvocationCounts) -> some View {
        let options: [(title: String, status: RequestStatus?, count: Int)] = [
            ("全部", nil, counts.total),
            ("成功", .success, counts.succeeded),
            ("失败", .error, counts.failed + counts.cancelled)
        ]
        return HStack(spacing: 2) {
            ForEach(options, id: \.title) { item in
                let isSelected = filter.status == item.status
                Button {
                    filter.status = item.status
                } label: {
                    Text("\(item.title) \(item.count.formatted())")
                        .font(.footnote.weight(isSelected ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .padding(.horizontal, 4)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(AppTheme.surface)
                                    .shadow(color: .black.opacity(0.08), radius: 1.5, y: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: 32)
        .background(AppTheme.tertiarySurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private struct ActiveChip: Identifiable {
        let id: String
        let title: String
        let isMonospaced: Bool
        let onRemove: () -> Void
    }

    private var activeChips: [ActiveChip] {
        var list: [ActiveChip] = []
        if filter.range != .currentCycle {
            let label: String
            if filter.range == .custom {
                let now = Date()
                let s = filter.customStart ?? InvocationDay.interval(at: now).start
                let e = filter.customEnd ?? now
                label = "\(InvocationDay.monthDayHourMinute(min(s, e))) – \(InvocationDay.monthDayHourMinute(max(s, e)))"
            } else {
                label = filter.range.rawValue
            }
            list.append(ActiveChip(id: "range", title: label, isMonospaced: false) {
                filter.range = .currentCycle
                filter.customStart = nil
                filter.customEnd = nil
            })
        }
        if let accountID = filter.accountID {
            let name = accountNames[accountID] ?? "已选账号"
            list.append(ActiveChip(id: "acc", title: name, isMonospaced: false) {
                filter.accountID = nil
            })
        }
        if let model = filter.model {
            let display = PlaygroundModelCatalog.canonicalDisplayModel(model)
            list.append(ActiveChip(id: "model", title: display.isEmpty ? model : display, isMonospaced: true) {
                filter.model = nil
            })
        }
        if let proto = filter.protocolKind {
            list.append(ActiveChip(id: "proto", title: proto.rawValue, isMonospaced: false) {
                filter.protocolKind = nil
            })
        }
        return list
    }
}

private struct InvocationFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var invocations: InvocationStore
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var pool: WebViewSignerPool

    @Binding var filter: InvocationHistoryFilter
    let accountNames: [UUID: String]

    @State private var modelQuery = ""
    @State private var showsAllAccounts = false
    @State private var showsAllModels = false
    @State private var modelCallCounts: [String: Int] = [:]
    @State private var loadedScopeKey: ScopeKey?
    @State private var inFlightScopeKey: ScopeKey?
    @State private var scopeGeneration = 0

    private struct ScopeKey: Equatable {
        let range: InvocationHistoryFilter.Range
        let customStart: Date?
        let customEnd: Date?
        let accountID: UUID?
        let protocolKind: APIProtocolKind?
        let revision: Int
        let liveCount: Int
    }

    private var allKnownUpstreamModels: [String] {
        let catalog = server.modelCatalog.entries.map(\.model.upstreamModel)
        let history = Array(invocations.history.models)
        let live = server.liveInvocations.map(\.filterModel)
        return ModelQuotaStore.orderedUniqueUpstreamModels(
            catalog + history + live, usageByAccount: [:], accounts: [], excludeAliases: false
        )
    }

    var body: some View {
        let now = Date()
        let scopeKey = ScopeKey(
            range: filter.range, customStart: filter.customStart, customEnd: filter.customEnd,
            accountID: filter.accountID, protocolKind: filter.protocolKind,
            revision: invocations.history.revision, liveCount: server.liveInvocations.count
        )

        NavigationStack {
            List {
                timeSection(now: now)
                accountSection
                modelSection
                protocolSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("重置") {
                        filter.resetFiltersKeepingSearch()
                    }
                    .disabled(filter.activeFilterCount == 0)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                ensureModelCountsLoaded(scopeKey)
            }
            .onChange(of: scopeKey) {  newKey in
                ensureModelCountsLoaded(newKey)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func ensureModelCountsLoaded(_ key: ScopeKey) {
        if loadedScopeKey == key {
            if inFlightScopeKey != nil {
                scopeGeneration &+= 1
                inFlightScopeKey = nil
            }
            return
        }
        if inFlightScopeKey == key { return }
        inFlightScopeKey = key
        scopeGeneration &+= 1
        let generation = scopeGeneration
        var scoped = filter
        scoped.model = nil
        scoped.status = nil
        scoped.text = ""
        let liveSnapshot = server.liveInvocations
        Task { @MainActor in
            let loaded = await invocations.query(scoped, live: liveSnapshot)
            guard generation == scopeGeneration else { return }
            var counts: [String: Int] = [:]
            for rec in loaded.records {
                let u = PlaygroundModelCatalog.canonicalUpstreamModel(rec.filterModel)
                if !u.isEmpty { counts[u, default: 0] += 1 }
            }
            modelCallCounts = counts
            loadedScopeKey = key
            inFlightScopeKey = nil
        }
    }

    private func timeSection(now: Date) -> some View {
        Section("时间") {
            ForEach(InvocationHistoryFilter.Range.allCases) { item in
                Button {
                    if item == .custom && filter.customStart == nil {
                        filter.customStart = InvocationDay.interval(at: now).start
                        filter.customEnd = now
                    }
                    filter.range = item
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.rawValue)
                                .foregroundStyle(AppTheme.textPrimary)
                            if let sub = rangeSubtitle(item, now: now) {
                                Text(sub)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(AppTheme.textSecondary)
                            }
                        }
                        Spacer()
                        if filter.range == item {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                }
                .listRowBackground(AppTheme.surface)
            }

            if filter.range == .custom {
                DatePicker(
                    "开始",
                    selection: Binding(
                        get: { filter.customStart ?? InvocationDay.interval(at: now).start },
                        set: { filter.customStart = $0 }
                    ),
                    displayedComponents: [.date, .hourAndMinute]
                )
                .listRowBackground(AppTheme.surface)

                DatePicker(
                    "结束",
                    selection: Binding(
                        get: { filter.customEnd ?? now },
                        set: { filter.customEnd = $0 }
                    ),
                    displayedComponents: [.date, .hourAndMinute]
                )
                .listRowBackground(AppTheme.surface)
            }
        }
    }

    private func rangeSubtitle(_ item: InvocationHistoryFilter.Range, now: Date) -> String? {
        switch item {
        case .currentCycle:
            return "\(InvocationDay.monthDayHourMinute(InvocationDay.interval(at: now).start)) 起"
        case .previousCycle:
            let prev = InvocationDay.previousInterval(at: now)
            return "\(InvocationDay.monthDayHourMinute(prev.start)) – \(InvocationDay.monthDayHourMinute(prev.end))"
        case .last24Hours:
            return "\(InvocationDay.monthDayHourMinute(now.addingTimeInterval(-24 * 3_600))) 起"
        case .all:
            return nil
        case .custom:
            let s = filter.customStart ?? InvocationDay.interval(at: now).start
            let e = filter.customEnd ?? now
            return "\(InvocationDay.monthDayHourMinute(min(s, e))) – \(InvocationDay.monthDayHourMinute(max(s, e)))"
        }
    }

    private var accountSection: some View {
        let orderedAccounts: [(id: UUID, label: String, tier: AccountTier?)] = {
            var seen = Set<UUID>()
            var out: [(UUID, String, AccountTier?)] = []
            for acc in pool.accounts {
                seen.insert(acc.id)
                out.append((acc.id, acc.label, acc.session.accountTier))
            }
            for (id, label) in accountNames.sorted(by: { $0.value < $1.value }) where !seen.contains(id) {
                out.append((id, label, nil))
            }
            return out
        }()
        let limit = 6
        let visible = (showsAllAccounts || orderedAccounts.count <= limit + 1)
            ? orderedAccounts
            : Array(orderedAccounts.prefix(limit))

        return Section("账号") {
            Button {
                filter.accountID = nil
            } label: {
                HStack {
                    Text("全部账号").foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    if filter.accountID == nil {
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                    }
                }
            }
            .listRowBackground(AppTheme.surface)

            ForEach(visible, id: \.id) { item in
                Button {
                    filter.accountID = item.id
                } label: {
                    HStack(spacing: 8) {
                        Text(item.label).foregroundStyle(AppTheme.textPrimary)
                        if let tier = item.tier, tier != .unknown {
                            GatewayTag(title: tier.displayName, color: AppTheme.tierColor(for: tier))
                        }
                        Spacer()
                        if filter.accountID == item.id {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                }
                .listRowBackground(AppTheme.surface)
            }

            if visible.count < orderedAccounts.count {
                Button("显示全部 \(orderedAccounts.count) 个账号") {
                    showsAllAccounts = true
                }
                .foregroundStyle(AppTheme.accent)
                .listRowBackground(AppTheme.surface)
            }
        }
    }

    private var modelSection: some View {
        let q = modelQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allModels = allKnownUpstreamModels
        let used = allModels.filter { (modelCallCounts[$0] ?? 0) > 0 }
            .sorted { (modelCallCounts[$0] ?? 0) > (modelCallCounts[$1] ?? 0) }
        let unused = allModels.filter { (modelCallCounts[$0] ?? 0) == 0 }
        let matchQuery: (String) -> Bool = { upstream in
            guard !q.isEmpty else { return true }
            let display = PlaygroundModelCatalog.canonicalDisplayModel(upstream).lowercased()
            return upstream.lowercased().contains(q) || display.contains(q)
        }
        let filteredUsed = used.filter(matchQuery)
        let filteredUnused = unused.filter(matchQuery)
        let selectedCanonical = filter.model.map(PlaygroundModelCatalog.canonicalUpstreamModel)

        return Section("模型") {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AppTheme.textMuted)
                TextField("搜索模型", text: $modelQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !modelQuery.isEmpty {
                    Button {
                        modelQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 36)
            .background(AppTheme.tertiarySurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .listRowBackground(AppTheme.surface)

            if q.isEmpty {
                Button {
                    filter.model = nil
                } label: {
                    HStack {
                        Text("全部模型").foregroundStyle(AppTheme.textPrimary)
                        Spacer()
                        if filter.model == nil {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                }
                .listRowBackground(AppTheme.surface)
            }

            ForEach(filteredUsed, id: \.self) { upstream in
                let display = PlaygroundModelCatalog.canonicalDisplayModel(upstream)
                let isSelected = selectedCanonical == upstream
                Button {
                    filter.model = upstream
                } label: {
                    HStack(spacing: 8) {
                        Text(display)
                            .font(.system(.footnote, design: .monospaced).weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Spacer()
                        if let count = modelCallCounts[upstream] {
                            Text("\(count.formatted()) 次")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(AppTheme.textMuted)
                        }
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                }
                .listRowBackground(AppTheme.surface)
            }

            if showsAllModels || !q.isEmpty {
                ForEach(filteredUnused, id: \.self) { upstream in
                    let display = PlaygroundModelCatalog.canonicalDisplayModel(upstream)
                    let isSelected = selectedCanonical == upstream
                    Button {
                        filter.model = upstream
                    } label: {
                        HStack {
                            Text(display)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(AppTheme.textSecondary)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(AppTheme.accent)
                            }
                        }
                    }
                    .listRowBackground(AppTheme.surface)
                }
            } else if !unused.isEmpty {
                Button("显示其余 \(unused.count) 个未调用的模型") {
                    showsAllModels = true
                }
                .foregroundStyle(AppTheme.accent)
                .listRowBackground(AppTheme.surface)
            }
        }
    }

    private var protocolSection: some View {
        Section("协议") {
            Picker("协议", selection: $filter.protocolKind) {
                Text("全部").tag(nil as APIProtocolKind?)
                ForEach(ClientConnection.protocols, id: \.self) { proto in
                    Text(proto.rawValue).tag(Optional(proto))
                }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }
}

private struct InvocationStatCards: View {
    let statistics: InvocationStatistics

    var body: some View {
        let counts = statistics.counts
        let avgTTFT = GatewayTime.latency(statistics.averageTTFT)
        let speed = statistics.averageSpeed.map { $0.formatted(.number.precision(.fractionLength(0))) + " t/s" } ?? "—"
        let success = percentage(statistics.successRate)
        let cache = percentage(statistics.cacheHitRate)
        let thoughts = percentage(statistics.thoughtsRate)
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            InvocationMetric(title: "调用", value: "\(counts.total.formatted()) 次", note: "成功率 \(success) · 取消 \(counts.cancelled)")
            InvocationMetric(title: "平均首字", value: avgTTFT, note: "生成均速 \(speed)")
            InvocationMetric(title: "输入 Token", value: ModelQuotaFormatting.compactTokens(statistics.inputTokens), note: "缓存命中 \(cache)")
            InvocationMetric(title: "输出 Token", value: ModelQuotaFormatting.compactTokens(statistics.outputTokens), note: "含思考 \(thoughts)")
        }
    }

    private func percentage(_ rate: Double?) -> String {
        rate?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—"
    }
}

struct InvocationMetric: View {
    let title: String
    let value: String
    var note: String?

    var body: some View {
        SurfaceCard(padding: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption.weight(.medium)).foregroundStyle(AppTheme.textSecondary)
                Text(value)
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                if let note {
                    Text(note).font(.caption2.monospacedDigit()).foregroundStyle(AppTheme.textSecondary)
                }
            }
        }
    }
}

struct InvocationRow: View {
    let record: RequestRecord
    var compact = false

    private var accent: Color { AppTheme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                InvocationStatusTag(record: record)
                Text(record.model.isEmpty ? record.path : record.model)
                    .font(.system(.footnote, design: .monospaced).weight(.semibold))
                    .lineLimit(compact ? 1 : 2)
                Spacer(minLength: 4)
                Text(compact ? GatewayTime.compactRowTime(record.startedAt) : GatewayTime.clockTime(record.startedAt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize()
            }
            FlowWrapLayout(horizontalSpacing: 5, verticalSpacing: 4) {
                GatewayTag(title: record.protocolKind.rawValue, color: accent)
                GatewayTag(
                    title: record.delivery.shortLabel,
                    color: record.stream ? AppTheme.thinking : AppTheme.tierColor(for: .pro)
                )
                if !record.accountLabel.isEmpty {
                    GatewayTag(title: record.accountLabel, color: AppTheme.textSecondary, truncates: true)
                }
                if let tier = record.accountTier, tier != .unknown {
                    GatewayTag(title: tier.displayName, color: AppTheme.tierColor(for: tier))
                }
            }
            if let error = record.errorMessage, record.status == .error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(AppTheme.danger)
                    .lineLimit(compact ? 1 : 2)
            } else if !compact && (record.totalInputTokens != nil || record.outputTokens != nil) {
                let cached = record.cachedTokens ?? 0
                let toolInput = record.toolInputTokens ?? 0
                let thought = record.thoughtsTokens ?? 0
                let hitRate = record.cacheHitRate.map { " · " + $0.formatted(.percent.precision(.fractionLength(0))) } ?? ""
                let inputNote: String? = {
                    var items: [String] = []
                    if cached > 0 { items.append("缓存 \(cached.formatted())\(hitRate)") }
                    if toolInput > 0 { items.append("工具 \(toolInput.formatted())") }
                    return items.isEmpty ? nil : items.joined(separator: " · ")
                }()
                HStack(alignment: .top, spacing: 8) {
                    tokenCell(
                        "输入", count: record.totalInputTokens,
                        note: inputNote,
                        tone: cached > 0 ? AppTheme.success : AppTheme.toolInput
                    )
                    Divider()
                    tokenCell("输出", count: record.generatedTokens, note: thought > 0 ? "思考 \(thought.formatted())" : nil, tone: accent)
                }
            }
            HStack(spacing: 8) {
                if compact, record.status == .success, let input = record.totalInputTokens, let output = record.generatedTokens {
                    Text("输入 \(input.formatted()) · 输出 \(output.formatted())")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if let first = record.ttftMs {
                    Text("首字 \(GatewayTime.latency(first))")
                        .fixedSize()
                } else if record.stream, record.status == .active {
                    Text("等待首字")
                        .fixedSize()
                }
                if let duration = record.durationMs {
                    Text("耗时 \(GatewayTime.latency(duration))")
                        .fixedSize()
                } else if record.status == .active {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("已用 \(GatewayTime.latency(max(0, Int(context.date.timeIntervalSince(record.startedAt) * 1_000))))")
                            .fixedSize()
                    }
                }
                if !compact, let speed = record.tokensPerSecond {
                    Text("\(speed.formatted(.number.precision(.fractionLength(0)))) t/s")
                        .fixedSize()
                } else if !compact, record.stream, record.status == .active, record.ttftMs != nil {
                    Text("生成中").foregroundStyle(accent).fixedSize()
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(AppTheme.textSecondary)
            InvocationTags(record: record, schedulingOnly: compact)
        }
        .foregroundStyle(AppTheme.textPrimary)
        .accessibilityElement(children: .combine)
    }

    private func tokenCell(_ label: String, count: Int?, note: String?, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(label).foregroundStyle(AppTheme.textSecondary)
                Text(count?.formatted() ?? "—").fontWeight(.semibold)
            }
            if let note { Text(note).foregroundStyle(tone) }
        }
        .font(.caption.monospacedDigit())
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct InvocationStatusTag: View {
    let record: RequestRecord

    var body: some View {
        let isCancelled = record.status == .cancelled || record.httpStatus == 499
        let label = isCancelled
            ? "取消"
            : (record.httpStatus.map { String($0) } ?? (record.stream ? record.delivery.shortLabel : "进行中"))
        let color: Color = switch record.status {
        case .active: AppTheme.accent
        case .success: record.matchesSafetyBlock ? AppTheme.warning : AppTheme.success
        case .error: record.httpStatus == 429 ? AppTheme.warning : AppTheme.danger
        case .cancelled: AppTheme.textSecondary
        }
        let fixedBox = isCancelled || record.httpStatus != nil || label.count <= 2
        StatusCodeTag(title: label, color: color, fixedThreeDigitSize: fixedBox)
    }
}

struct InvocationTags: View {
    let record: RequestRecord
    var schedulingOnly = false

    var body: some View {
        let tags = tags(for: record)
        if !tags.isEmpty {
            FlowWrapLayout(horizontalSpacing: 5, verticalSpacing: 5) {
                ForEach(tags, id: \.self) { GatewayTag(title: $0, color: AppTheme.accent) }
            }
        }
    }

    private func tags(for record: RequestRecord) -> [String] {
        var tags: [String] = []
        if record.retryCount > 0 { tags.append("重试 ×\(record.retryCount)") }
        if record.switchCount > 0 { tags.append("切号 ×\(record.switchCount)") }
        if record.continuationCount > 0 { tags.append("续写 \(record.continuationCount) 轮") }
        guard !schedulingOnly else { return tags }
        let tools = record.toolCallCount ?? record.toolNames.count
        if tools > 0 { tags.append("工具 ×\(tools)") }
        if record.groundingSources > 0 { tags.append("搜索来源 \(record.groundingSources)") }
        if record.hasImageInput { tags.append("图片输入") }
        if record.matchesSafetyBlock { tags.append("内容拦截") }
        return tags
    }
}
