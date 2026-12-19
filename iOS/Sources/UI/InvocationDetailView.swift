import SwiftUI

struct InvocationDetailSheet: View {
    let record: RequestRecord
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            InvocationDetailView(id: record.id, initial: record)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

struct InvocationDetailView: View {
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var invocations: InvocationStore
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var captures: RawTrafficStore
    @Environment(\.dynamicTypeSize) private var textSize

    let id: String
    var initial: RequestRecord?
    var linksToCapture = true

    @State private var loaded: RequestRecord?
    @State private var lastLive: RequestRecord?
    @State private var didLoad = false
    @State private var toast: TransientMessage?

    var body: some View {
        let live = server.liveInvocations.first { $0.id == id }
        let snapshot = lastLive ?? initial
        let record = live ?? loaded ?? (didLoad && snapshot?.status == .active ? nil : snapshot)
        Group {
            if let record {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        summary(record)
                        metrics(record)
                        if !record.events.isEmpty { timeline(record.events) }
                        if record.totalInputTokens != nil || record.generatedTokens != nil { tokenBreakdown(record) }
                        metadata(record)
                    }
                    .padding(16)
                }
            } else if didLoad {
                CompatContentUnavailableView("调用记录已清理", systemImage: "list.bullet.rectangle")
            } else {
                ProgressView("正在读取调用记录")
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle("调用详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    UIPasteboard.general.string = id
                    toast = TransientMessage(text: "已复制请求 ID")
                } label: {
                    Label("复制请求 ID", systemImage: "doc.on.doc")
                }
            }
        }
        .onChangeCompat(of: live, initial: true) { latest in
            if let latest { lastLive = latest }
        }
        .task(id: live != nil) {
            if live == nil {
                let detail = await invocations.detail(id: id)
                if !Task.isCancelled {
                    loaded = detail
                    didLoad = true
                }
            }
        }
        .gatewayToast($toast)
    }

    private func summary(_ record: RequestRecord) -> some View {
        let tierLabel = record.accountTier.flatMap { $0 == .unknown ? nil : $0.displayName } ?? ""
        let meta = [
            record.protocolKind.rawValue,
            record.delivery.detailLabel,
            record.accountLabel,
            tierLabel
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        return SurfaceCard {
            HStack(alignment: .top, spacing: 10) {
                InvocationStatusTag(record: record)
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.model.isEmpty ? record.path : record.model)
                        .font(.subheadline.monospaced().weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(GatewayTime.fullDateTime(record.startedAt))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AppTheme.textSecondary)
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            InvocationTags(record: record)
            if let error = record.errorMessage {
                Text(error).font(.footnote).foregroundStyle(record.status == .cancelled ? AppTheme.textSecondary : AppTheme.danger)
                    .textSelection(.enabled)
            }
            if linksToCapture {
                if let capture = captures.summaries.first(where: { $0.invocationID == record.id }) {
                    NavigationLink {
                        RawCaptureDetailView(summary: capture, linksToInvocation: false)
                    } label: {
                        Label("查看请求与响应", systemImage: "tray")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else if container.config.rawCaptureEnabled {
                    Text(record.status == .active ? "请求完成后可查看保存的请求与响应。" : "此请求暂无请求与响应记录。")
                        .font(.caption).foregroundStyle(AppTheme.textSecondary)
                }
            }
        }
    }

    private func metrics(_ record: RequestRecord) -> some View {
        let speed = record.tokensPerSecond.map { $0.formatted(.number.precision(.fractionLength(0))) + " t/s" } ?? "—"
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: textSize.isAccessibilitySize ? 1 : 3), spacing: 8) {
            InvocationMetric(title: "首字", value: GatewayTime.latency(record.ttftMs))
            InvocationMetric(title: "总耗时", value: GatewayTime.latency(record.durationMs))
            InvocationMetric(title: "生成速度", value: speed)
        }
    }

    private func timeline(_ events: [InvocationEvent]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionEyebrow(text: "调度与执行时间线")
                Spacer()
                Text("相对收到请求").font(.caption2).foregroundStyle(AppTheme.textMuted)
            }
            SurfaceCard(padding: 12) {
                ForEach(Array(events.enumerated()), id: \.offset) { index, event in
                    let tone = event.kind.tone
                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 4) {
                            Image(systemName: event.kind.icon)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(tone)
                                .frame(width: 27, height: 27)
                                .background(tone.opacity(0.11), in: Circle())
                                .accessibilityHidden(true)
                            if index + 1 < events.count {
                                Rectangle().fill(AppTheme.strongBorder).frame(width: 1, height: 13)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.kind.title).font(.footnote.weight(.semibold))
                            Text(event.detail)
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 2)
                        Text("+\(GatewayTime.latency(event.offsetMs))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }
        }
    }

    private func tokenBreakdown(_ record: RequestRecord) -> some View {
        let prompt = record.inputTokens ?? 0
        let cache = min(prompt, record.cachedTokens ?? 0)
        let toolInput = record.toolInputTokens ?? 0
        let output = record.generatedTokens ?? 0
        let thoughts = record.thoughtsTokens ?? 0
        var parts: [(String, Int, Color)] = [
            ("未缓存输入", prompt - cache, AppTheme.accent),
            ("缓存命中", cache, AppTheme.success)
        ]
        if toolInput > 0 {
            parts.append(("工具输入", toolInput, AppTheme.toolInput))
        }
        parts.append(contentsOf: [
            ("思考", thoughts, AppTheme.thinking),
            ("输出正文", record.outputTokens ?? 0, AppTheme.tierColor(for: .pro))
        ])
        let weights = parts.map { Double($0.1) }
        let sum = weights.reduce(0, +)
        let ratios = Self.percentageTenths(weights, total: sum)
        return VStack(alignment: .leading, spacing: 8) {
            SectionEyebrow(text: "Token 构成")
            SurfaceCard {
                HStack(alignment: .top) {
                    tokenTotal(
                        "输入", count: record.totalInputTokens,
                        note: toolInput > 0
                            ? "缓存命中率 \(percentage(record.cacheHitRate)) · 含工具输入"
                            : "缓存命中率 \(percentage(record.cacheHitRate))"
                    )
                    Divider()
                    tokenTotal(
                        "输出", count: record.generatedTokens,
                        note: "思考占比 \(percentage(output > 0 ? Double(thoughts) / Double(output) : nil))"
                    )
                }
                if sum > 0 {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                                Rectangle().fill(part.2).frame(width: geometry.size.width * Double(part.1) / sum)
                            }
                        }
                        .clipShape(Capsule())
                    }
                    .frame(height: 8)
                    .accessibilityHidden(true)
                }
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    HStack {
                        DotStatusText(title: part.0, color: part.2)
                        Spacer()
                        Text(part.1.formatted()).font(.footnote.monospacedDigit())
                        if sum > 0 {
                            Text(String(format: "%.1f%%", Double(ratios[index]) / 10))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private func tokenTotal(_ title: String, count: Int?, note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption)
            Text(count?.formatted() ?? "—").font(.headline.monospacedDigit())
            Text(note).font(.caption2).foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func percentage(_ ratio: Double?) -> String {
        ratio?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—"
    }

    private static func percentageTenths(_ counts: [Double], total: Double) -> [Int] {
        guard total > 0 else { return counts.map { _ in 0 } }
        let exact = counts.map { ($0 / total) * 1000 }
        var rounded = exact.map { Int($0.rounded(.down)) }
        let remainder = 1000 - rounded.reduce(0, +)
        let order = exact.indices.sorted { (exact[$0] - Double(rounded[$0])) > (exact[$1] - Double(rounded[$1])) }
        for index in order.prefix(max(0, remainder)) { rounded[index] += 1 }
        return rounded
    }

    private func metadata(_ record: RequestRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionEyebrow(text: "请求信息")
            SurfaceCard {
                metadataRow("请求 ID", record.id)
                metadataRow("路径", record.path)
                if !record.model.isEmpty { metadataRow("客户端模型", record.model) }
                if !record.upstreamModel.isEmpty { metadataRow("上游模型", record.upstreamModel) }
                if !record.upstreamModel.isEmpty { metadataRow("思考配置", thinkingDescription(record)) }
                if !record.accountLabel.isEmpty {
                    let tier = record.accountTier == .unknown ? "" : (record.accountTier.map { " · \($0.displayName)" } ?? "")
                    let attempts = record.switchCount > 0 ? " · 尝试 \(record.switchCount + 1) 个" : ""
                    metadataRow(record.status == .success ? "命中账号" : "最后尝试账号", record.accountLabel + tier + attempts)
                }
                metadataRow("重试 / 续写", "\(record.retryCount) 次 / \(record.continuationCount) 轮")
                if let finish = record.finishReason { metadataRow("上游结束原因", finish) }
                if let client = record.clientFinishReason, client != record.finishReason { metadataRow("客户端结束原因", client) }
                if let errorStatus = record.errorStatus { metadataRow("错误类型", errorStatus) }
                if !record.toolNames.isEmpty { metadataRow("工具", record.toolNames.joined(separator: " · ")) }
                if record.groundingSources > 0 { metadataRow("搜索来源", "\(record.groundingSources) 个") }
            }
        }
    }

    private func thinkingDescription(_ record: RequestRecord) -> String {
        if let level = record.appliedThinkingLevel ?? record.thinkingLevel { return level }
        if record.disableThinking || record.thinkingBudget == 0 { return "关闭" }
        if let budget = record.thinkingBudget, budget > 0 { return "预算 \(budget.formatted()) tokens" }
        return "模型默认"
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value).font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.footnote)
    }
}

private extension InvocationEvent.Kind {
    var title: String {
        switch self {
        case .received: return "收到请求"
        case .resolved: return "解析模型"
        case .selected: return "选择账号"
        case .switched: return "切换账号"
        case .skipped: return "跳过账号"
        case .signed: return "签名完成"
        case .failed: return "上游尝试失败"
        case .retry: return "重试"
        case .cooledDown: return "模型冷却"
        case .firstContent: return "首段响应"
        case .continued: return "自动续写"
        case .tool: return "工具调用"
        case .grounded: return "搜索来源"
        case .finished: return "请求结束"
        case .other: return "其他事件"
        }
    }

    var icon: String {
        switch self {
        case .received: return "arrow.down.to.line"
        case .resolved: return "cpu"
        case .selected: return "person.crop.circle"
        case .switched: return "arrow.left.arrow.right"
        case .skipped: return "forward.end"
        case .signed: return "signature"
        case .failed: return "exclamationmark.circle"
        case .retry: return "arrow.clockwise"
        case .cooledDown: return "clock"
        case .firstContent: return "bolt"
        case .continued: return "text.append"
        case .tool: return "wrench.and.screwdriver"
        case .grounded: return "magnifyingglass"
        case .finished: return "checkmark"
        case .other: return "circle"
        }
    }

    var tone: Color {
        switch self {
        case .failed: return AppTheme.danger
        case .cooledDown, .retry, .skipped: return AppTheme.warning
        case .finished: return AppTheme.success
        case .received, .resolved, .other: return AppTheme.textSecondary
        default: return AppTheme.accent
        }
    }
}
