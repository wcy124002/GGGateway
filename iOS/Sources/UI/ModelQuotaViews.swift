import SwiftUI
import UIKit

struct QuotaHatchProgressBar: View {
    @Environment(\.colorScheme) private var colorScheme

    let solid: Double
    let locked: Double
    let cap: Double
    let rawRatio: Double
    let isRowRestricted: Bool
    var isLarge: Bool = false

    private var barHeight: CGFloat { isLarge ? 6 : 5 }

    private var solidFraction: CGFloat {
        guard cap > 0, solid > 0 else { return 0 }
        return CGFloat(max(0.02, min(1.0, solid / cap)))
    }

    private var lockedFraction: CGFloat {
        guard cap > 0, locked > 0 else { return 0 }
        return CGFloat(max(0, min(Double(1.0 - solidFraction), locked / cap)))
    }

    private var effectiveRatio: Double {
        guard cap > 0 else { return 0 }
        return (solid + locked) / cap
    }

    private var solidColor: Color {
        if isRowRestricted { return AppTheme.danger }
        if rawRatio >= 0.8 || effectiveRatio >= 0.8 { return AppTheme.warning }
        return AppTheme.success
    }

    var body: some View {
        GeometryReader { geo in
            let totalW = max(0, geo.size.width)
            let isUnknownCap = cap < 0

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(AppTheme.progressTrack)

                if isUnknownCap {
                    DiagonalHatchStrip(isDark: colorScheme == .dark, isUnknown: !isRowRestricted)
                        .frame(width: totalW)
                } else {
                    let solidW = totalW * solidFraction
                    let lockedW = totalW * lockedFraction
                    let separatorW: CGFloat = (solidW > 0 && lockedW > 0) ? 1 : 0

                    HStack(spacing: 0) {
                        if solidW > 0 {
                            Rectangle()
                                .fill(solidColor)
                                .frame(width: solidW)
                        }
                        if separatorW > 0 {
                            Rectangle()
                                .fill(AppTheme.surface)
                                .frame(width: separatorW)
                        }
                        if lockedW > 0 {
                            DiagonalHatchStrip(isDark: colorScheme == .dark, isUnknown: false)
                                .frame(width: max(0, lockedW - separatorW))
                        }
                    }
                }
            }
            .clipShape(Capsule(style: .continuous))
        }
        .frame(height: barHeight)
        .accessibilityHidden(true)
    }
}

private struct DiagonalHatchStrip: View {
    let isDark: Bool
    var isUnknown: Bool = false

    var body: some View {
        Canvas { context, size in
            let fullRect = CGRect(origin: .zero, size: size)
            let fillTint: Color = isUnknown
                ? (isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.045))
                : AppTheme.danger.opacity(isDark ? 0.16 : 0.15)
            let strokeTint: Color = isUnknown
                ? (isDark ? Color.white.opacity(0.24) : Color(red: 17 / 255, green: 19 / 255, blue: 24 / 255).opacity(0.20))
                : AppTheme.danger.opacity(isDark ? 0.76 : 0.72)

            context.fill(Path(fullRect), with: .color(fillTint))

            var stripePath = Path()
            let pitch: CGFloat = 5.0
            let h = size.height
            var x: CGFloat = -h - pitch
            while x < size.width + h + pitch {
                stripePath.move(to: CGPoint(x: x, y: h + 1))
                stripePath.addLine(to: CGPoint(x: x + h + 2, y: -1))
                x += pitch
            }
            context.stroke(
                stripePath,
                with: .color(strokeTint),
                style: StrokeStyle(lineWidth: 2.3, lineCap: .butt)
            )
        }
    }
}

struct QuotaDualRowView: View {
    let title: String
    let isModelTitle: Bool
    var tierBadge: AccountTier? = nil
    let calls: Int
    let tokens: Int
    let capRequests: Int
    let capTokens: Int
    let solidRequests: Int
    let lockedRequests: Int
    let solidTokens: Int
    let lockedTokens: Int
    var exactCalls: Double? = nil
    var exactTokens: Double? = nil
    var exactCapRequests: Double? = nil
    var exactCapTokens: Double? = nil
    var exactSolidRequests: Double? = nil
    var exactLockedRequests: Double? = nil
    var exactSolidTokens: Double? = nil
    var exactLockedTokens: Double? = nil
    let remainingRequests: Int
    let restriction: QuotaRestrictionKind
    var retryableAfterLimit: Bool = false
    let overCapWithoutRestriction: Bool
    let isPreviousPeriod: Bool
    var showsUnusedHint: Bool = false
    var showsChevron: Bool = true

    private var isRestricted: Bool { restriction != .none }
    private var effCapReq: Double { exactCapRequests ?? Double(capRequests) }
    private var effCapTok: Double { exactCapTokens ?? Double(capTokens) }
    private var effSolidReq: Double { exactSolidRequests ?? Double(solidRequests) }
    private var effLockedReq: Double { exactLockedRequests ?? Double(lockedRequests) }
    private var effSolidTok: Double { exactSolidTokens ?? Double(solidTokens) }
    private var effLockedTok: Double { exactLockedTokens ?? Double(lockedTokens) }
    private var rawRequestRatio: Double { effCapReq > 0 ? (exactCalls ?? Double(calls)) / effCapReq : 0 }
    private var rawTokenRatio: Double { effCapTok > 0 ? (exactTokens ?? Double(tokens)) / effCapTok : 0 }
    private var effectiveRequestRatio: Double { effCapReq > 0 ? (effSolidReq + effLockedReq) / effCapReq : 0 }
    private var effectiveTokenRatio: Double { effCapTok > 0 ? (effSolidTok + effLockedTok) / effCapTok : 0 }

    private var requestValueTone: Color? {
        if isRestricted {
            return (restriction == .requests || restriction == .both) ? AppTheme.danger : nil
        }
        return (rawRequestRatio >= 0.8 || effectiveRequestRatio >= 0.8) ? AppTheme.warning : nil
    }

    private var tokenValueTone: Color? {
        if isRestricted {
            return (restriction == .tokens || restriction == .both) ? AppTheme.danger : nil
        }
        return (rawTokenRatio >= 0.8 || effectiveTokenRatio >= 0.8) ? AppTheme.warning : nil
    }

    var body: some View {
        HStack(spacing: 7) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(isModelTitle ? .system(.footnote, design: .monospaced).weight(.semibold) : .subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(2)
                        if let tierBadge, tierBadge != .unknown {
                            GatewayTag(title: tierBadge.displayName, color: AppTheme.tierColor(for: tierBadge))
                        }
                    }
                    Spacer(minLength: 4)
                    rightHeadline
                }

                HStack(alignment: .center, spacing: 11) {
                    gaugeColumn(
                        label: "次数",
                        usedText: calls.formatted(),
                        capText: capRequests < 0 ? "-" : capRequests.formatted(),
                        tone: requestValueTone,
                        solid: effSolidReq,
                        locked: effLockedReq,
                        cap: effCapReq,
                        rawRatio: rawRequestRatio
                    )

                    Rectangle()
                        .fill(AppTheme.hairline)
                        .frame(width: 0.5, height: 22)

                    gaugeColumn(
                        label: "Token",
                        usedText: ModelQuotaFormatting.compactTokens(tokens),
                        capText: capTokens < 0 ? "-" : ModelQuotaFormatting.compactTokens(capTokens),
                        tone: tokenValueTone,
                        solid: effSolidTok,
                        locked: effLockedTok,
                        cap: effCapTok,
                        rawRatio: rawTokenRatio
                    )
                }
            }

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.textMuted)
            }
        }
        .padding(.vertical, 11)
        .padding(.leading, 13)
        .padding(.trailing, showsChevron ? 11 : 13)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var rightHeadline: some View {
        if isPreviousPeriod {
            Text(calls.formatted())
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(isRestricted ? AppTheme.danger : AppTheme.textPrimary)
                .fixedSize()
        } else if isRestricted {
            Text("0")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(AppTheme.danger)
                .fixedSize()
        } else if remainingRequests < 0 {
            if showsUnusedHint && calls == 0 {
                HStack(spacing: 5) {
                    Text("未使用")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.textMuted)
                    Text("未知")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textSecondary)
                }
                .fixedSize()
            } else {
                Text("未知")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize()
            }
        } else if showsUnusedHint && calls == 0 {
            HStack(spacing: 5) {
                Text("未使用")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                Text(remainingRequests.formatted())
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.textPrimary)
            }
            .fixedSize()
        } else {
            Text(remainingRequests.formatted())
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(overCapWithoutRestriction && remainingRequests == 0 ? AppTheme.warning : AppTheme.textPrimary)
                .fixedSize()
        }
    }

    private func gaugeColumn(
        label: String,
        usedText: String,
        capText: String,
        tone: Color?,
        solid: Double,
        locked: Double,
        cap: Double,
        rawRatio: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize()
                Spacer(minLength: 2)
                (Text(usedText)
                    .fontWeight(.semibold)
                    .foregroundColor(tone ?? AppTheme.textPrimary)
                 + Text(" / \(capText)")
                    .foregroundColor(tone ?? AppTheme.textSecondary))
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            QuotaHatchProgressBar(
                solid: solid,
                locked: locked,
                cap: cap,
                rawRatio: rawRatio,
                isRowRestricted: isRestricted
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ModelQuotaListView: View {
    @EnvironmentObject private var pool: WebViewSignerPool
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var invocations: InvocationStore
    @EnvironmentObject private var quotaStore: ModelQuotaStore

    @Binding var selectedAccountID: UUID?
    @State private var period: QuotaPeriod = .current
    @State private var showsUnused = false
    @State private var selectedModel: String?
    let openFilteredRecords: (InvocationHistoryFilter) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let catalogSnap = server.quotaCatalogSnapshot
            let usageMap = invocations.history.cycleModelUsage(
                previous: period.isPrevious, live: server.liveInvocations, at: now
            )
            let selectableAccounts = Self.mergedSelectableAccounts(
                poolAccounts: pool.accounts,
                usageMap: usageMap,
                labels: invocations.history.accountLabels,
                tiers: invocations.history.accountTiers
            )
            let effectiveSelectedID = selectedAccountID.flatMap { id in
                selectableAccounts.contains(where: { $0.id == id }) ? id : nil
            }
            let stats = quotaStore.computeModelStats(
                models: catalogSnap.entries.map(\.model.upstreamModel),
                catalogEntries: catalogSnap.entries,
                usesDefaults: catalogSnap.usesDefaults,
                accountModels: catalogSnap.accountModels,
                accounts: pool.accounts,
                accountLabels: invocations.history.accountLabels,
                accountTiers: invocations.history.accountTiers,
                usageByAccount: usageMap,
                period: period,
                scopedAccountID: effectiveSelectedID,
                storageUnavailable: pool.isAccountStorageUnavailable,
                now: now
            )
            let scopedAccount = effectiveSelectedID.flatMap { id in selectableAccounts.first { $0.id == id } }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    scopeControls(scopedAccount: scopedAccount, selectableAccounts: selectableAccounts)

                    Label(
                        InvocationDay.cycleRangeText(previous: period.isPrevious, now: now),
                        systemImage: "clock"
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding(.horizontal, 2)
                    .padding(.top, -6)

                    if pool.accounts.isEmpty && stats.used.isEmpty {
                        SurfaceCard {
                            Text("添加 Google 账号后即可查看各模型的每日额度余量。")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    } else {
                        unifiedModelList(used: stats.used, unused: stats.unused)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 20)
            }
            .sheet(item: Binding(
                get: { selectedModel.map { SelectedModelTarget(upstreamModel: $0) } },
                set: { selectedModel = $0?.upstreamModel }
            )) { target in
                ModelQuotaDetailSheet(
                    upstreamModel: target.upstreamModel,
                    period: period,
                    scopedAccountID: effectiveSelectedID,
                    selectAccount: { accountID in
                        selectedAccountID = accountID
                        selectedModel = nil
                    },
                    jumpToRecords: { filter in
                        selectedModel = nil
                        openFilteredRecords(filter)
                    }
                )
                .appPresentationTheme()
            }
        }
    }

    static func mergedSelectableAccounts(
        poolAccounts: [AccountProfile],
        usageMap: [UUID: [String: ModelCycleUsage]],
        labels: [UUID: String],
        tiers: [UUID: AccountTier]
    ) -> [AccountProfile] {
        var out = poolAccounts
        let existing = Set(poolAccounts.map(\.id))
        let extraIDs = usageMap.keys.filter { !existing.contains($0) && !(usageMap[$0]?.isEmpty ?? true) }
        for id in extraIDs.sorted(by: { (labels[$0] ?? "") < (labels[$1] ?? "") }) {
            let modelMap = usageMap[id]
            let sample = modelMap?.values.first
            let name = labels[id] ?? (sample?.lastKnownLabel).flatMap({ $0.isEmpty ? nil : $0 }) ?? "历史账号"
            let tier = ModelCycleUsage.latestTier(in: modelMap) ?? tiers[id] ?? .unknown
            var session = StoredSession()
            session.accountTier = tier
            out.append(AccountProfile(id: id, label: name, isEnabled: false, session: session))
        }
        return out
    }

    private func scopeControls(scopedAccount: AccountProfile?, selectableAccounts: [AccountProfile]) -> some View {
        HStack(spacing: 8) {
            Menu {
                Button {
                    selectedAccountID = nil
                } label: {
                    if scopedAccount == nil {
                        Label("全部账号（\(pool.accounts.count)）", systemImage: "checkmark")
                    } else {
                        Text("全部账号（\(pool.accounts.count)）")
                    }
                }
                if !selectableAccounts.isEmpty {
                    Divider()
                    ForEach(selectableAccounts) { account in
                        let title = account.session.accountTier == .unknown
                            ? account.label
                            : "\(account.label) · \(account.session.accountTier.displayName)"
                        Button {
                            selectedAccountID = account.id
                        } label: {
                            if scopedAccount?.id == account.id {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "person.2")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textSecondary)
                    Text(scopedAccount?.label ?? "全部账号")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    if let tier = scopedAccount?.session.accountTier, tier != .unknown {
                        GatewayTag(title: tier.displayName, color: AppTheme.tierColor(for: tier))
                    } else if scopedAccount == nil {
                        Text("\(pool.accounts.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textMuted)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AppTheme.hairline))
            }
            .buttonStyle(.plain)

            Picker("周期", selection: $period) {
                ForEach(QuotaPeriod.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 150)
        }
    }

    private func unifiedModelList(used: [ModelQuotaRowStat], unused: [ModelQuotaRowStat]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                SectionEyebrow(text: "模型")
                Spacer()
                Text(period.isPrevious ? "调用次数" : "剩余次数")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textMuted)
                    .padding(.trailing, 24)
            }

            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(used.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        Divider().padding(.leading, 13)
                    }
                    Button {
                        selectedModel = row.upstreamModel
                    } label: {
                        QuotaDualRowView(
                            title: row.displayModel,
                            isModelTitle: true,
                            calls: row.calls,
                            tokens: row.tokens,
                            capRequests: row.capRequests,
                            capTokens: row.capTokens,
                            solidRequests: row.solidRequests,
                            lockedRequests: row.lockedRequests,
                            solidTokens: row.solidTokens,
                            lockedTokens: row.lockedTokens,
                            exactCalls: row.exactCalls,
                            exactTokens: row.exactTokens,
                            exactCapRequests: row.exactCapRequests,
                            exactCapTokens: row.exactCapTokens,
                            exactSolidRequests: row.exactSolidRequests,
                            exactLockedRequests: row.exactLockedRequests,
                            exactSolidTokens: row.exactSolidTokens,
                            exactLockedTokens: row.exactLockedTokens,
                            remainingRequests: row.remainingRequests,
                            restriction: row.restriction,
                            retryableAfterLimit: row.retryableAfterLimit,
                            overCapWithoutRestriction: row.overCapWithoutRestriction,
                            isPreviousPeriod: period.isPrevious
                        )
                    }
                    .buttonStyle(.plain)
                }

                if !unused.isEmpty {
                    if !used.isEmpty {
                        Divider().padding(.leading, 13)
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showsUnused.toggle()
                        }
                    } label: {
                        HStack {
                            let prefix = used.isEmpty ? "" : "其余 "
                            let cycleWord = period.isPrevious ? "上一周期" : "本周期"
                            Text(showsUnused
                                 ? "收起 \(unused.count) 个未使用的模型"
                                 : "\(prefix)\(unused.count) 个模型\(cycleWord)未使用")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.textSecondary)
                            Spacer()
                            Image(systemName: showsUnused ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.textMuted)
                        }
                        .padding(.horizontal, 13)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showsUnused {
                        ForEach(unused) { row in
                            Divider().padding(.leading, 13)
                            Button {
                                selectedModel = row.upstreamModel
                            } label: {
                                QuotaDualRowView(
                                    title: row.displayModel,
                                    isModelTitle: true,
                                    calls: row.calls,
                                    tokens: row.tokens,
                                    capRequests: row.capRequests,
                                    capTokens: row.capTokens,
                                    solidRequests: row.solidRequests,
                                    lockedRequests: row.lockedRequests,
                                    solidTokens: row.solidTokens,
                                    lockedTokens: row.lockedTokens,
                                    exactCalls: row.exactCalls,
                                    exactTokens: row.exactTokens,
                                    exactCapRequests: row.exactCapRequests,
                                    exactCapTokens: row.exactCapTokens,
                                    exactSolidRequests: row.exactSolidRequests,
                                    exactLockedRequests: row.exactLockedRequests,
                                    exactSolidTokens: row.exactSolidTokens,
                                    exactLockedTokens: row.exactLockedTokens,
                                    remainingRequests: row.remainingRequests,
                                    restriction: row.restriction,
                                    retryableAfterLimit: row.retryableAfterLimit,
                                    overCapWithoutRestriction: row.overCapWithoutRestriction,
                                    isPreviousPeriod: period.isPrevious,
                                    showsUnusedHint: true
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.hairline))
        }
    }
}

private struct SelectedModelTarget: Identifiable {
    var id: String { upstreamModel }
    let upstreamModel: String
}

struct ModelQuotaDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var pool: WebViewSignerPool
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var invocations: InvocationStore
    @EnvironmentObject private var quotaStore: ModelQuotaStore

    let upstreamModel: String
    let period: QuotaPeriod
    let scopedAccountID: UUID?
    let selectAccount: (UUID) -> Void
    let jumpToRecords: (InvocationHistoryFilter) -> Void

    @State private var toast: TransientMessage?

    var body: some View {
        NavigationStack {
            let now = Date()
            let catalogSnap = server.quotaCatalogSnapshot
            let usageMap = invocations.history.cycleModelUsage(
                previous: period.isPrevious, live: server.liveInvocations, at: now
            )
            let targetAccounts: [AccountProfile] = {
                if let scopedAccountID {
                    return pool.accounts.filter { $0.id == scopedAccountID }
                }
                return pool.accounts
            }()
            let stat = quotaStore.buildRowStat(
                upstreamModel: upstreamModel,
                targetAccounts: targetAccounts,
                allAccounts: pool.accounts,
                catalogEntries: catalogSnap.entries,
                usesDefaults: catalogSnap.usesDefaults,
                accountModels: catalogSnap.accountModels,
                accountLabels: invocations.history.accountLabels,
                accountTiers: invocations.history.accountTiers,
                usageByAccount: usageMap,
                period: period,
                scopedAccountID: scopedAccountID,
                isSingleAccount: scopedAccountID != nil,
                storageUnavailable: pool.isAccountStorageUnavailable,
                now: now
            )
            let scopedName = scopedAccountID.flatMap { id in
                pool.accounts.first(where: { $0.id == id })?.label
                    ?? stat.perAccount.first(where: { $0.accountID == id })?.accountLabel
                    ?? invocations.history.accountLabels[id]
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heroCard(stat: stat, scopedName: scopedName)

                    if !stat.perAccount.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline) {
                                SectionEyebrow(text: "各账号明细 · \(stat.perAccount.count)")
                                Spacer()
                                Text(period.isPrevious ? "调用次数" : "剩余次数")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textMuted)
                                    .padding(.trailing, 24)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(stat.perAccount.enumerated()), id: \.element.id) { idx, accStat in
                                    if idx > 0 { Divider().padding(.leading, 13) }
                                    Button {
                                        selectAccount(accStat.accountID)
                                    } label: {
                                        QuotaDualRowView(
                                            title: accStat.accountLabel,
                                            isModelTitle: false,
                                            tierBadge: accStat.accountTier,
                                            calls: accStat.calls,
                                            tokens: accStat.tokens,
                                            capRequests: accStat.capRequests,
                                            capTokens: accStat.capTokens,
                                            solidRequests: accStat.solidRequests,
                                            lockedRequests: accStat.lockedRequests,
                                            solidTokens: accStat.solidTokens,
                                            lockedTokens: accStat.lockedTokens,
                                            remainingRequests: accStat.remainingRequests,
                                            restriction: accStat.restriction,
                                            retryableAfterLimit: accStat.retryableAfterLimit,
                                            overCapWithoutRestriction: accStat.overCapWithoutRestriction,
                                            isPreviousPeriod: period.isPrevious,
                                            showsUnusedHint: true
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.hairline))
                        }
                    }

                    Button {
                        let filter = InvocationHistoryFilter(
                            range: period.isPrevious ? .previousCycle : .currentCycle,
                            accountID: scopedAccountID,
                            model: stat.upstreamModel
                        )
                        jumpToRecords(filter)
                    } label: {
                        Label(
                            period.isPrevious ? "查看上一周期调用记录" : "查看本周期调用记录",
                            systemImage: "list.bullet.rectangle"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("模型额度详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .gatewayToast($toast)
        }
        .presentationDetents([.large])
    }

    private func heroCard(stat: ModelQuotaRowStat, scopedName: String?) -> some View {
        let reqTone: Color? = {
            if stat.isRestricted {
                return (stat.restriction == .requests || stat.restriction == .both) ? AppTheme.danger : nil
            }
            return (stat.rawRequestRatio >= 0.8 || stat.effectiveRequestRatio >= 0.8) ? AppTheme.warning : nil
        }()
        let tokTone: Color? = {
            if stat.isRestricted {
                return (stat.restriction == .tokens || stat.restriction == .both) ? AppTheme.danger : nil
            }
            return (stat.rawTokenRatio >= 0.8 || stat.effectiveTokenRatio >= 0.8) ? AppTheme.warning : nil
        }()

        return SurfaceCard(padding: 14) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(stat.displayModel)
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text(scopedName ?? "全部 \(stat.perAccount.count) 个账号合计")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                }
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = stat.displayModel
                    toast = TransientMessage(text: "已复制模型名")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.accent)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("复制模型名")
            }

            Divider()

            HStack(alignment: .firstTextBaseline) {
                Text(period.isPrevious ? "上一周期调用" : "可用余量")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textSecondary)
                Spacer()
                if period.isPrevious {
                    Text("\(stat.calls.formatted()) 次")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)
                } else if stat.isRestricted {
                    Text("0 次")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(AppTheme.danger)
                } else if stat.remainingRequests < 0 {
                    Text("未知")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textSecondary)
                } else {
                    Text("\(stat.remainingRequests.formatted()) 次")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)
                }
            }

            HStack(alignment: .center, spacing: 11) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("次数")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                        Spacer(minLength: 2)
                        let capReqText = stat.capRequests < 0 ? "-" : stat.capRequests.formatted()
                        (Text(stat.calls.formatted()).fontWeight(.semibold).foregroundColor(reqTone ?? AppTheme.textPrimary)
                         + Text(" / \(capReqText)").foregroundColor(reqTone ?? AppTheme.textSecondary))
                            .font(.caption.monospacedDigit())
                    }
                    QuotaHatchProgressBar(
                        solid: stat.exactSolidRequests, locked: stat.exactLockedRequests, cap: stat.exactCapRequests,
                        rawRatio: stat.rawRequestRatio, isRowRestricted: stat.isRestricted, isLarge: true
                    )
                }
                .frame(maxWidth: .infinity)

                Rectangle()
                    .fill(AppTheme.hairline)
                    .frame(width: 0.5, height: 26)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("Token")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                        Spacer(minLength: 2)
                       let capTokText = stat.capTokens < 0 ? "-" : ModelQuotaFormatting.compactTokens(stat.capTokens)
                        (Text(ModelQuotaFormatting.compactTokens(stat.tokens)).fontWeight(.semibold).foregroundColor(tokTone ?? AppTheme.textPrimary)
                         + Text(" / \(capTokText)").foregroundColor(tokTone ?? AppTheme.textSecondary))
                            .font(.caption.monospacedDigit())
                    }
                    QuotaHatchProgressBar(
                        solid: stat.exactSolidTokens, locked: stat.exactLockedTokens, cap: stat.exactCapTokens,
                        rawRatio: stat.rawTokenRatio, isRowRestricted: stat.isRestricted, isLarge: true
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

struct QuotaSettingsView: View {
    @EnvironmentObject private var quotaStore: ModelQuotaStore
    @EnvironmentObject private var pool: WebViewSignerPool
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var invocations: InvocationStore

    @State private var selectedTier: AccountTier = .pro
    @State private var importPreview: QuotaImportPreview?
    @State private var showsResetConfirmation = false
    @State private var toast: TransientMessage?

    private var allKnownModels: [String] {
        let catalog = server.quotaCatalogSnapshot.entries.map(\.model.upstreamModel)
        let historyModels = Array(invocations.history.models)
        let configured = quotaStore.configuredUpstreamModels
        return ModelQuotaStore.orderedUniqueUpstreamModels(
            catalog + historyModels + configured, usageByAccount: [:], accounts: pool.accounts
        ).filter { !PlaygroundModelCatalog.isExcludedAlias($0) }
    }

    private var heldTierSummary: String? {
        var counts: [AccountTier: Int] = [:]
        for account in pool.accounts where account.session.accountTier != .unknown {
            counts[account.session.accountTier, default: 0] += 1
        }
        let parts = [AccountTier.ultra, .ultraTrial, .pro, .proTrial, .free].compactMap { tier -> String? in
            guard let n = counts[tier], n > 0 else { return nil }
            return "\(tier.displayName) ×\(n)"
        }
        return parts.isEmpty ? nil : "你的账号：\(parts.joined(separator: " · "))"
    }

    var body: some View {
        let models = allKnownModels
        let modCount = quotaStore.modifiedCount(in: selectedTier, models: models)

        List {
            Section {
                LabeledContent("数据来源", value: quotaStore.sourceLabel)
                    .listRowBackground(AppTheme.surface)

                Button {
                    handleClipboardImport(knownModels: models)
                } label: {
                    Label("从剪贴板导入", systemImage: "doc.on.clipboard")
                }
                .listRowBackground(AppTheme.surface)

                Button {
                    UIPasteboard.general.string = quotaStore.exportJSON(models: models)
                    toast = TransientMessage(text: "已复制配额上限 JSON")
                } label: {
                    Label("复制为 JSON", systemImage: "doc.on.doc")
                }
                .listRowBackground(AppTheme.surface)
            }

            Section {
                Picker("订阅等级", selection: $selectedTier) {
                    ForEach(AccountTier.quotaTiers, id: \.self) { tier in
                        Text(tier.displayName).tag(tier)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            } footer: {
                if let heldTierSummary {
                    Text(heldTierSummary)
                }
            }

            Section {
                ForEach(models, id: \.self) { upstream in
                    let display = PlaygroundModelCatalog.canonicalDisplayModel(upstream)
                    let current = quotaStore.cap(for: upstream, tier: selectedTier)
                    let modified = quotaStore.isModified(upstreamModel: upstream, tier: selectedTier)
                    NavigationLink {
                        QuotaEditView(upstreamModel: upstream, tier: selectedTier) {
                            toast = TransientMessage(text: "已保存")
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(display)
                                    .font(.system(.footnote, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(AppTheme.textPrimary)
                                if modified {
                                    Circle()
                                        .fill(AppTheme.accent)
                                        .frame(width: 7, height: 7)
                                }
                            }
                            Text(Self.capSummaryText(current))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowBackground(AppTheme.surface)
                }
            } header: {
                HStack {
                    Text("\(selectedTier.displayName) · \(models.count) 个模型")
                    Spacer()
                    if modCount > 0 {
                        Text("已修改 \(modCount)")
                            .foregroundStyle(AppTheme.accent)
                    }
                }
            }

            Section {
                Button("恢复全部默认", role: .destructive) {
                    showsResetConfirmation = true
                }
                .disabled(!quotaStore.canRestoreAll)
                .listRowBackground(AppTheme.surface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle("配额上限")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $importPreview) { preview in
            QuotaImportPreviewSheet(preview: preview) {
                quotaStore.applyImport(preview)
                importPreview = nil
                toast = TransientMessage(text: "已更新 \(preview.changes.count) 项配额上限")
            }
            .appPresentationTheme()
        }
        .confirmationDialog("恢复全部默认配额？", isPresented: $showsResetConfirmation, titleVisibility: .visible) {
            Button("恢复默认", role: .destructive) {
                quotaStore.restoreAllDefaults()
                toast = TransientMessage(text: "已恢复全部默认配额")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("导入和手动修改的上限都会被覆盖。")
        }
        .gatewayToast($toast)
    }

    static func capSummaryText(_ cap: ModelQuotaCap) -> String {
        if cap.isUnknown { return "未知" }
        if cap.isUnavailable { return "不可用" }
        let req = cap.maxRequests < 0 ? "-" : cap.maxRequests.formatted()
        let tok = cap.maxTokens < 0 ? "-" : cap.maxTokens.formatted()
        return "次数 \(req) · Token \(tok)"
    }

    static func defaultFooterText(_ baseline: ModelQuotaCap) -> String {
        if baseline.isUnknown { return "默认值：未知" }
        if baseline.isUnavailable { return "默认值：不可用" }
        let req = baseline.maxRequests < 0 ? "未知" : "\(baseline.maxRequests.formatted()) 次"
        let tok = baseline.maxTokens < 0 ? "未知" : "\(baseline.maxTokens.formatted()) Token"
        return "默认值：\(req) · \(tok)"
    }

    private func handleClipboardImport(knownModels: [String]) {
        guard let raw = UIPasteboard.general.string, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            toast = TransientMessage(text: "剪贴板为空")
            return
        }
        do {
            importPreview = try quotaStore.previewImport(jsonString: raw, knownModels: knownModels)
        } catch {
            toast = TransientMessage(text: error.localizedDescription)
        }
    }
}

struct QuotaEditView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var quotaStore: ModelQuotaStore

    let upstreamModel: String
    let tier: AccountTier
    var onSaved: (() -> Void)? = nil

    private enum EditMode: String, CaseIterable, Identifiable {
        case fixed = "固定上限"
        case unknown = "未知"
        case unavailable = "不可用"

        var id: Self { self }
    }

    @State private var mode: EditMode = .fixed
    @State private var requestsDraft = ""
    @State private var tokensDraft = ""
    @State private var didInitialize = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case requests, tokens
    }

    private static func parseFixedMetric(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "-" { return -1 }
        guard trimmed.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(trimmed), v >= 0 else { return nil }
        return v
    }

    private func parsedDraftCap() -> ModelQuotaCap? {
        switch mode {
        case .unknown:
            return .unknown
        case .unavailable:
            return .unavailable
        case .fixed:
            guard let r = Self.parseFixedMetric(requestsDraft),
                  let t = Self.parseFixedMetric(tokensDraft),
                  !(r < 0 && t < 0),
                  !(r == 0 && t == 0) else {
                return nil
            }
            return ModelQuotaCap(maxRequests: r, maxTokens: t)
        }
    }

    var body: some View {
        let display = PlaygroundModelCatalog.canonicalDisplayModel(upstreamModel)
        let current = quotaStore.cap(for: upstreamModel, tier: tier)
        let baseline = quotaStore.baselineCap(for: upstreamModel, tier: tier)
        let draftCap = parsedDraftCap()
        let canSave = draftCap != nil && draftCap != current
        let differsFromBaseline = draftCap == nil || draftCap != baseline

        List {
            Section {
                HStack(spacing: 8) {
                    Text(display)
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    GatewayTag(title: tier.displayName, color: AppTheme.tierColor(for: tier))
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }

            Section {
                Picker("配额模式", selection: $mode) {
                    ForEach(EditMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            } footer: {
                if mode != .fixed {
                    Text(QuotaSettingsView.defaultFooterText(baseline))
                        .monospacedDigit()
                }
            }

            if mode == .fixed {
                Section {
                    HStack {
                        Text("每日次数")
                        Spacer()
                        TextField("未知", text: $requestsDraft)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .focused($focusedField, equals: .requests)
                            .frame(maxWidth: 160)
                    }
                    .listRowBackground(AppTheme.surface)

                    HStack {
                        Text("每日 Token")
                        Spacer()
                        TextField("未知", text: $tokensDraft)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .focused($focusedField, equals: .tokens)
                            .frame(maxWidth: 160)
                    }
                    .listRowBackground(AppTheme.surface)
                } footer: {
                    Text(QuotaSettingsView.defaultFooterText(baseline))
                        .monospacedDigit()
                }
            }

            if differsFromBaseline {
                Section {
                    Button("恢复默认") {
                        focusedField = nil
                        applyCapToDraft(baseline, fallbackSeed: baseline)
                    }
                    .listRowBackground(AppTheme.surface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle("编辑上限")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") {
                    focusedField = nil
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    saveAndDismiss()
                }
                .fontWeight(.semibold)
                .disabled(!canSave)
            }
        }
        .onAppear {
            guard !didInitialize else { return }
            didInitialize = true
            applyCapToDraft(current, fallbackSeed: baseline)
        }
        .onChange(of: mode) {  nextMode in
            if nextMode != .fixed {
                focusedField = nil
            } else if requestsDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && tokensDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let seedReq = baseline.maxRequests > 0 ? baseline.maxRequests : 100
                let seedTok = baseline.maxTokens > 0 ? baseline.maxTokens : 10_000_000
                requestsDraft = String(seedReq)
                tokensDraft = String(seedTok)
            }
        }
    }

    private func applyCapToDraft(_ cap: ModelQuotaCap, fallbackSeed: ModelQuotaCap) {
        if cap.isUnknown {
            mode = .unknown
            let seedReq = fallbackSeed.maxRequests > 0 ? fallbackSeed.maxRequests : 100
            let seedTok = fallbackSeed.maxTokens > 0 ? fallbackSeed.maxTokens : 10_000_000
            requestsDraft = String(seedReq)
            tokensDraft = String(seedTok)
        } else if cap.isUnavailable {
            mode = .unavailable
            let seedReq = fallbackSeed.maxRequests > 0 ? fallbackSeed.maxRequests : 100
            let seedTok = fallbackSeed.maxTokens > 0 ? fallbackSeed.maxTokens : 10_000_000
            requestsDraft = String(seedReq)
            tokensDraft = String(seedTok)
        } else {
            mode = .fixed
            requestsDraft = cap.maxRequests < 0 ? "" : String(cap.maxRequests)
            tokensDraft = cap.maxTokens < 0 ? "" : String(cap.maxTokens)
        }
    }

    private func saveAndDismiss() {
        focusedField = nil
        guard let next = parsedDraftCap() else { return }
        let current = quotaStore.cap(for: upstreamModel, tier: tier)
        if next != current {
            quotaStore.setCap(next, for: upstreamModel, tier: tier)
            onSaved?()
        }
        dismiss()
    }
}

struct QuotaImportPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss

    let preview: QuotaImportPreview
    let onApply: () -> Void

    private var groupedChanges: [(key: String, tier: AccountTier, displayModel: String, items: [QuotaImportDiffItem])] {
        var map: [String: (tier: AccountTier, displayModel: String, items: [QuotaImportDiffItem])] = [:]
        var order: [String] = []
        for item in preview.changes {
            let k = "\(item.tier.rawValue)|\(item.displayModel)"
            if map[k] == nil {
                order.append(k)
                map[k] = (item.tier, item.displayModel, [])
            }
            map[k]?.items.append(item)
        }
        return order.compactMap { k in map[k].map { (k, $0.tier, $0.displayModel, $0.items) } }
    }

    var body: some View {
        NavigationStack {
            Group {
                if preview.changes.isEmpty {
                    CompatContentUnavailableView(
                        "已是最新",
                        systemImage: "checkmark.circle",
                        description: Text("剪贴板中的配额与当前配置一致。")
                    )
                } else {
                    List {
                        Section {
                            LabeledContent("来源", value: "剪贴板")
                                .listRowBackground(AppTheme.surface)
                            LabeledContent("变更", value: "\(preview.changes.count) 项")
                                .monospacedDigit()
                                .listRowBackground(AppTheme.surface)
                        }

                        Section("将要更新") {
                            ForEach(groupedChanges, id: \.key) { group in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(group.displayModel)
                                            .font(.system(.footnote, design: .monospaced).weight(.semibold))
                                        Spacer()
                                        GatewayTag(title: group.tier.displayName, color: AppTheme.tierColor(for: group.tier))
                                    }
                                    ForEach(group.items) { diff in
                                        HStack(spacing: 5) {
                                            Text(diff.metric.rawValue)
                                                .foregroundStyle(AppTheme.textSecondary)
                                            Text(diff.oldValue < 0 ? "未知" : diff.oldValue.formatted())
                                                .foregroundStyle(AppTheme.textSecondary)
                                            Image(systemName: "arrow.right")
                                                .font(.caption2)
                                                .foregroundStyle(AppTheme.textMuted)
                                            Text(diff.newValue < 0 ? "未知" : diff.newValue.formatted())
                                                .fontWeight(.semibold)
                                                .foregroundStyle(AppTheme.accent)
                                        }
                                        .font(.caption.monospacedDigit())
                                    }
                                }
                                .padding(.vertical, 2)
                                .listRowBackground(AppTheme.surface)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("导入配额上限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用", action: onApply)
                        .fontWeight(.semibold)
                        .disabled(preview.changes.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
