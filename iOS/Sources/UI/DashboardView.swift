import SwiftUI
import UIKit

struct DashboardView: View {
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var tunnel: CloudflareTunnelClient
    @EnvironmentObject private var pool: WebViewSignerPool
    @EnvironmentObject private var keepAlive: BackgroundKeepAlive
    @EnvironmentObject private var invocations: InvocationStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let actions: AccountActions
    let openAccounts: () -> Void
    let openAccountQuota: (UUID?) -> Void
    let openRecords: (LogsView.LogSection) -> Void
    let openToday: (UUID?) -> Void
    let openKeepAliveSettings: () -> Void

    @State private var message: TransientMessage?
    @State private var selectedInvocation: RequestRecord?
    @State private var isHeaderCollapsed = false
    @ScaledMetric(relativeTo: .largeTitle) private var brandTitleSize: CGFloat = 32

    private static let scrollCoordinateSpace = "dashboardScroll"

    private var accentColor: Color { AppTheme.accent }
    private var appVersion: String? {
        Bundle.main.gatewayShortVersion
    }

    private var serviceStatus: DashboardServiceStatus {
        let running = server.isRunning
        let starting = server.isStarting
        let paused = running && pool.regionPauseMessage != nil
        if paused {
            return DashboardServiceStatus(
                title: "调用已暂停", tone: AppTheme.danger, background: AppTheme.dangerSoft, isRunningLive: false
            )
        }
        if running {
            return DashboardServiceStatus(
                title: "运行中", tone: AppTheme.success, background: AppTheme.successSoft, isRunningLive: true
            )
        }
        if starting {
            return DashboardServiceStatus(
                title: "启动中", tone: AppTheme.warning, background: AppTheme.warningSoft, isRunningLive: false
            )
        }
        return DashboardServiceStatus(
            title: "未运行", tone: AppTheme.textSecondary, background: AppTheme.textSecondary.opacity(0.12), isRunningLive: false
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection

                notices
                serviceCard
                quickActions
                accountSummary
                recentInvocations
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)
        }
        .coordinateSpace(name: Self.scrollCoordinateSpace)
        .onPreferenceChange(DashboardHeaderMaxYKey.self) { maxY in
            guard maxY.isFinite else { return }
            let collapsed = isHeaderCollapsed ? (maxY < 24) : (maxY < 12)
            if collapsed != isHeaderCollapsed {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isHeaderCollapsed = collapsed
                }
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle("GG Gateway")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .top) {
            if isHeaderCollapsed {
                collapsedNavigationBar
                    .transition(.opacity)
            }
        }
        .sheet(item: $selectedInvocation) { InvocationDetailSheet(record: $0).appPresentationTheme() }
        .onAppear { server.refreshLANAddress() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            server.refreshLANAddress()
        }
        .gatewayToast($message)
    }

    @ViewBuilder
    private var notices: some View {
        if let reason = pool.regionPauseMessage, server.isRunning {
            GatewayNotice(
                title: "上游调用已暂停", message: "\(MakerSuiteClient.regionPauseNotice)\n\(reason)",
                icon: "pause.circle", tone: AppTheme.danger
            ) {
                HStack {
                    Button("恢复调用", systemImage: "play.fill") { pool.resumeUpstreamAfterRegionPause() }
                        .buttonStyle(.bordered)
                    Button("查看日志") { openRecords(.runtime) }
                        .buttonStyle(.bordered)
                }
            }
        }

        let attention = pool.accounts.filter { AccountDisplayStatus($0, pool: pool).needsAttention }
        if server.isRunning, !attention.isEmpty {
            GatewayNotice(
                title: "\(attention.count) 个账号需要处理",
                message: attention.prefix(4).map { "\($0.label) \(AccountDisplayStatus($0, pool: pool).title)" }.joined(separator: " · "),
                icon: "exclamationmark.triangle", tone: AppTheme.warning
            ) {
                Button("去处理", systemImage: "chevron.right", action: openAccounts)
                    .buttonStyle(.bordered)
                    .tint(AppTheme.warning)
            }
        }
        if let error = server.lastError {
            GatewayNotice(title: "服务启动失败", message: error, icon: "exclamationmark.circle", tone: AppTheme.danger) {}
        }
        if pool.isAccountStorageUnavailable {
            GatewayNotice(title: "账号暂时不可用", message: "无法读取已保存的账号。", icon: "exclamationmark.circle", tone: AppTheme.warning) {
                Button("管理账号", action: openAccounts).buttonStyle(.bordered)
            }
        }
        if let error = keepAliveNoticeMessage {
            GatewayNotice(title: "后台保活异常", message: error, icon: "exclamationmark.triangle", tone: AppTheme.warning) {
                Button("前往设置", systemImage: "chevron.right", action: openKeepAliveSettings)
                    .buttonStyle(.bordered)
                    .tint(AppTheme.warning)
            }
        }
    }

    private var keepAliveNoticeMessage: String? {
        guard container.config.keepAliveEnabled else { return nil }
        if container.config.keepAliveMode == .location {
            if let error = keepAlive.location.lastError, !error.isEmpty { return error }
            if (server.isRunning || server.isStarting),
               !keepAlive.location.isAwaitingAuthorization,
               !keepAlive.location.isAuthorized {
                return keepAlive.location.locationServicesDisabled
                    ? "系统定位服务已关闭，定位后台保活未生效。"
                    : "未授予本 App 定位权限，定位后台保活未生效。"
            }
            return nil
        }
        guard let error = keepAlive.lastError, !error.isEmpty else { return nil }
        return error
    }

    private var headerSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                brandTitle(size: brandTitleSize, compact: false, version: appVersion, fixedHorizontal: true)
                Spacer(minLength: 8)
                headerStatusCapsule
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 10) {
                    brandTitle(size: brandTitleSize, compact: false, version: nil, fixedHorizontal: true)
                    Spacer(minLength: 8)
                    headerStatusCapsule
                }
                if let version = appVersion {
                    Text(verbatim: "v\(version)")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(AppTheme.textSecondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                brandTitle(size: brandTitleSize, compact: false, version: nil, fixedHorizontal: false)
                HStack(spacing: 8) {
                    if let version = appVersion {
                        Text(verbatim: "v\(version)")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    Spacer(minLength: 4)
                    headerStatusCapsule
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: DashboardHeaderMaxYKey.self,
                    value: proxy.frame(in: .named(Self.scrollCoordinateSpace)).maxY
                )
            }
        )
    }

    private func brandTitle(
        size: CGFloat,
        compact: Bool,
        version: String? = nil,
        fixedHorizontal: Bool = false
    ) -> some View {
        let markSize = size * 1.05
        let tailWeight: Font.Weight = compact ? .medium : .regular
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            GatewayBrandMark()
                .frame(width: markSize, height: markSize)
                .alignmentGuide(.firstTextBaseline) { d in
                    d[.bottom] - size * 0.035
                }
                .padding(.trailing, -(size * 0.075))
            Text(verbatim: "ateway")
                .font(.system(size: size, weight: tailWeight))
                .foregroundStyle(AppTheme.textPrimary)
                .tracking(compact ? -0.2 : -0.7)
                .lineLimit(1)
                .minimumScaleFactor(fixedHorizontal ? 1.0 : 0.75)
            if !compact, let version {
                Text(verbatim: "v\(version)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding(.leading, 7)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .fixedSize(horizontal: fixedHorizontal, vertical: false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(version.map { "GG Gateway 版本 \($0)" } ?? "GG Gateway")
    }

    private var headerStatusCapsule: some View {
        let status = serviceStatus
        let isPulsing = status.isRunningLive && !isHeaderCollapsed
        return HStack(spacing: 6) {
            CompatPulseDot(isPulsing: isPulsing)
                .accessibilityHidden(true)
            if status.isRunningLive, let startedAt = server.startedAt {
                HeaderUptimeClock(
                    startedAt: startedAt,
                    font: .caption.weight(.semibold).monospacedDigit(),
                    color: status.tone,
                    active: !isHeaderCollapsed,
                    accessibilityPrefix: "运行中，已运行 "
                )
            } else {
                Text(status.title)
                    .font(.caption.weight(.semibold))
            }
        }
        .foregroundStyle(status.tone)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var collapsedNavigationBar: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 10) {
                    brandTitle(size: 17, compact: true)
                    Spacer(minLength: 8)
                    collapsedStatusIndicator
                }
            } else {
                ZStack {
                    brandTitle(size: 17, compact: true)
                    HStack {
                        Spacer(minLength: 0)
                        collapsedStatusIndicator
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .background(.bar, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppTheme.hairline)
                .frame(height: 0.5)
        }
        .allowsHitTesting(false)
    }

    private var collapsedStatusIndicator: some View {
        let status = serviceStatus
        return HStack(spacing: 5) {
            Circle()
                .fill(status.tone)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            if status.isRunningLive, let startedAt = server.startedAt {
                HeaderUptimeClock(
                    startedAt: startedAt,
                    font: .caption.weight(.medium).monospacedDigit(),
                    color: AppTheme.textSecondary,
                    active: true,
                    accessibilityPrefix: "运行中，已运行 "
                )
            } else {
                Text(status.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(status.tone)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var serviceCard: some View {
        let running = server.isRunning
        let starting = server.isStarting
        let paused = running && pool.regionPauseMessage != nil
        let port = server.boundPort
        let connection = ClientConnection(port: port, key: container.config.localAPIKey)
        return SurfaceCard {
            HStack(spacing: 10) {
                Button {
                    copy(connection.baseURL, message: "已复制 Base URL")
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Base URL", systemImage: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                        (Text(verbatim: "http://").foregroundColor(AppTheme.textSecondary)
                         + Text(verbatim: "127.0.0.1").bold()
                         + Text(verbatim: ":\(port)").bold().foregroundColor(accentColor))
                            .font(.title3)
                            .lineLimit(1)
                            .minimumScaleFactor(0.68)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                GatewayServiceToggleButton(
                    isRunning: running,
                    isStarting: starting,
                    action: { container.toggleService() }
                )
            }

            if container.config.allowLANAccess {
                Divider()
                let lanURL = server.lanAddress.map { "http://\($0):\(port)" }
                HStack(spacing: 6) {
                    Text("局域网地址").font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Text(lanURL ?? "暂无可用局域网地址")
                        .font(lanURL == nil ? .caption : .system(.caption, design: .monospaced))
                        .foregroundStyle(lanURL == nil ? AppTheme.textMuted : AppTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let lanURL {
                        Button("复制局域网地址", systemImage: "doc.on.doc") { copy(lanURL, message: "已复制局域网地址") }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                }
            }

            if container.config.cloudflareTunnelEnabled {
                Divider()
                let publicHost = tunnel.status.phase == .connected ? tunnel.status.hostnames.first : nil
                let publicURL = publicHost.map { "https://\($0)" }
                let fallbackText: String = {
                    if !running { return "服务启动后自动连接" }
                    switch tunnel.status.phase {
                    case .connected:
                        return "已连接（未配置域名）"
                    case .failed:
                        return "连接失败"
                    default:
                        return "\(tunnel.status.phase.label)…"
                    }
                }()
                HStack(spacing: 6) {
                    Text("公网地址").font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Text(publicURL ?? fallbackText)
                        .font(publicURL == nil ? .caption : .system(.caption, design: .monospaced))
                        .foregroundStyle(
                            tunnel.status.phase == .failed && running
                                ? AppTheme.danger
                                : (publicURL == nil ? AppTheme.textMuted : AppTheme.textSecondary)
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let publicURL {
                        Button("复制公网地址", systemImage: "doc.on.doc") { copy(publicURL, message: "已复制公网地址") }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                }
            }

            Divider()
            HStack(spacing: 6) {
                Text("API Key").font(.subheadline.weight(.medium))
                Spacer(minLength: 0)
                Text(connection.maskedKey)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(AppTheme.textSecondary)
                Button("复制 API Key", systemImage: "doc.on.doc") { copy(connection.key, message: "已复制 API Key") }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(connection.key.isEmpty)
            }
            Divider()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .top, spacing: 12) {
                        metric("\(paused ? 0 : pool.enabledHealthyCount)/\(pool.accounts.count)", label: "可用账号")
                        Divider()
                        Button { openToday(nil) } label: {
                            metric(
                                invocations.history.todayCounts(live: server.liveInvocations, at: context.date).total.formatted(),
                                label: "本周期调用 ›", color: accentColor
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    QuotaDayCaption(now: context.date, showsCountdown: true)
                }
            }
        }
    }

    private func metric(_ value: String, label: String, color: Color = AppTheme.textPrimary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.66)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var quickActions: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            NavigationLink { AddAccountView() } label: { quickAction("添加账号", icon: "plus") }
            NavigationLink { ModelCatalogView() } label: { quickAction("模型目录", icon: "cpu") }
        }
        .buttonStyle(.plain)
    }

    private func quickAction(_ title: String, icon: String) -> some View {
        SurfaceCard(padding: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 32, height: 32)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.textMuted)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .contentShape(Rectangle())
    }

    private var accountSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionEyebrow(text: "账号池")
                Spacer()
                Button("管理", systemImage: "chevron.right", action: openAccounts)
                    .font(.footnote.weight(.semibold))
            }
            SurfaceCard(padding: 12) {
                if pool.accounts.isEmpty {
                    Text("暂无账号")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textSecondary)
                } else {
                    HStack {
                        Text("\(pool.regionPauseMessage == nil ? pool.enabledHealthyCount : 0) / \(pool.accounts.count) 可用")
                            .font(.footnote.monospacedDigit().weight(.semibold))
                        Spacer()
                        Text(container.config.routingStrategy.displayName)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    AccountHealthBar()
                    ForEach(Array(pool.accounts.prefix(4).enumerated()), id: \.element.id) { index, account in
                        let status = AccountDisplayStatus(account, pool: pool)
                        Divider()
                        AccountActionsMenu(account: account, position: index + 1, actions: actions) {
                            HStack {
                                AccountIdentity(account: account, position: index + 1, status: status)
                                Spacer(minLength: 3)
                                DotStatusText(title: status.title, color: status.tone)
                                Image(systemName: "ellipsis").foregroundStyle(AppTheme.textSecondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .accessibilityHint("打开账号操作")
                        }
                    }
                    if pool.accounts.count > 4 {
                        Button("查看全部 \(pool.accounts.count) 个账号", action: openAccounts)
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private var recentInvocations: some View {
        let stored = invocations.history.latest
        let storedIDs = Set(stored.map(\.id))
        let latest = (stored + server.liveInvocations.filter { !storedIDs.contains($0.id) })
            .sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionEyebrow(text: "最近调用")
                Spacer()
                Button("全部记录", systemImage: "chevron.right") { openRecords(.calls) }
                    .font(.footnote.weight(.semibold))
            }
            SurfaceCard(padding: 12) {
                if latest.isEmpty {
                    Text("暂无调用记录")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textSecondary)
                } else {
                    ForEach(Array(latest.prefix(5))) { record in
                        if record.id != latest.first?.id { Divider() }
                        Button { selectedInvocation = record } label: {
                            InvocationRow(record: record, compact: true)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func copy(_ value: String, message text: String) {
        guard !value.isEmpty else { return }
        UIPasteboard.general.string = value
        message = TransientMessage(text: text)
    }
}

private struct CompatPulseDot: View {
    let isPulsing: Bool

    var body: some View {
        if #available(iOS 17.0, *) {
            Image(systemName: "circle.fill")
                .font(.system(size: 7))
                .symbolEffect(.pulse, isActive: isPulsing)
        } else {
            Image(systemName: "circle.fill")
                .font(.system(size: 7))
        }
    }
}

private struct DashboardServiceStatus {
    let title: String
    let tone: Color
    let background: Color
    let isRunningLive: Bool
}

private struct DashboardHeaderMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct HeaderUptimeClock: View {
    let startedAt: Date
    let font: Font
    let color: Color
    let active: Bool
    let accessibilityPrefix: String

    var body: some View {
        if active {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                clockText(at: context.date)
            }
        } else {
            clockText(at: Date())
        }
    }

    private func clockText(at date: Date) -> some View {
        let text = GatewayTime.clock(Int(date.timeIntervalSince(startedAt)))
        return Text(text)
            .font(font)
            .foregroundStyle(color)
            .monospacedDigit()
            .accessibilityLabel("\(accessibilityPrefix)\(text)")
    }
}
