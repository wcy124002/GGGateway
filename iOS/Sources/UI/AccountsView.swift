import SwiftUI

struct AccountActions {
    let login: (UUID) -> Void
    let importCookies: (UUID) -> Void
    let openWeb: (UUID) -> Void
    let rename: (UUID) -> Void
    let confirmDelete: (UUID) -> Void
}

enum AccountDisplayStatus: CaseIterable {
    case ready, signedIn, preparing, cooldown, verification, authentication, loggedOut, disabled

    @MainActor init(_ account: AccountProfile, pool: WebViewSignerPool, now: Date = .now) {
        if !account.isEnabled { self = .disabled }
        else if account.loginRequired == true { self = .authentication }
        else if account.verificationRequiredMessage != nil { self = .verification }
        else if !account.hasUsableLogin { self = .loggedOut }
        else if account.activeCooldown(for: "", now: now) != nil { self = .cooldown }
        else if pool.isInstanceBootstrapping(account.id) { self = .preparing }
        else if pool.isInstanceReady(account.id) { self = .ready }
        else { self = .signedIn }
    }

    var title: String {
        switch self {
        case .ready: return "已就绪"
        case .signedIn: return "已登录"
        case .preparing: return "准备中"
        case .cooldown: return "冷却中"
        case .verification: return "需要验证"
        case .authentication: return "需重新登录"
        case .loggedOut: return "未登录"
        case .disabled: return "已停用"
        }
    }

    var tone: Color {
        switch self {
        case .ready, .signedIn: return AppTheme.success
        case .preparing: return AppTheme.accent
        case .verification, .authentication, .loggedOut: return AppTheme.warning
        case .cooldown: return AppTheme.danger
        case .disabled: return AppTheme.textMuted
        }
    }

    var needsAttention: Bool {
        self == .verification || self == .authentication || self == .loggedOut
    }
}

struct AccountIdentity: View {
    let account: AccountProfile
    let position: Int
    let status: AccountDisplayStatus

    var body: some View {
        let tone = status.tone
        HStack(spacing: 9) {
            Text("\(position)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(tone)
                .frame(width: 34, height: 34)
                .background(tone.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("顺位 \(position)")

            Text(account.label)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)

            if account.session.accountTier != .unknown {
                GatewayTag(title: account.session.accountTier.displayName, color: AppTheme.tierColor(for: account.session.accountTier))
            }
        }
    }
}

struct AccountHealthBar: View {
    @EnvironmentObject private var pool: WebViewSignerPool

    var body: some View {
        HStack(spacing: 3) {
            ForEach(pool.accounts) { account in
                Capsule().fill(AccountDisplayStatus(account, pool: pool).tone)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

struct AccountsView: View {
    enum Segment: String, CaseIterable, Identifiable {
        case accounts = "账号"
        case models = "模型额度"
        var id: Self { self }
    }

    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var pool: WebViewSignerPool
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var invocations: InvocationStore
    @Environment(\.dynamicTypeSize) private var textSize

    @Binding var segment: Segment
    @Binding var quotaAccountID: UUID?
    let actions: AccountActions
    let openToday: (UUID?) -> Void
    let openFilteredRecords: (InvocationHistoryFilter) -> Void

    @State private var sorting = false
    @State private var showsEmail = false
    @State private var toast: TransientMessage?

    private var accent: Color { AppTheme.accent }

    var body: some View {
        VStack(spacing: 0) {
            if !sorting {
                Picker("视图", selection: $segment) {
                    ForEach(Segment.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 2)
                .padding(.bottom, 8)
            }

            Group {
                if segment == .models && !sorting {
                    ModelQuotaListView(
                        selectedAccountID: $quotaAccountID,
                        openFilteredRecords: openFilteredRecords
                    )
                } else if sorting && pool.accounts.count > 1 {
                    sortingList
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 19) {
                            if pool.isAccountStorageUnavailable {
                                GatewayNotice(
                                    title: "账号暂时不可用", message: "无法读取已保存的账号。",
                                    icon: "exclamationmark.triangle", tone: AppTheme.warning
                                ) {
                                    Button("重试读取") { pool.recoverAccountStorageIfNeeded() }
                                        .buttonStyle(.bordered)
                                }
                            }
                            poolOverview
                            routingChoices
                            accounts
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle("账号池")
        .modifier(AccountsTitleDisplayModeModifier(sorting: sorting))
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if segment == .models && !sorting {
                    NavigationLink("配额上限") {
                        QuotaSettingsView()
                    }
                } else if sorting {
                    Button("完成") { sorting = false }
                        .fontWeight(.semibold)
                } else {
                    if pool.accounts.count > 1 {
                        Button("排序") { sorting = true }
                    }
                    if !pool.accounts.isEmpty {
                        Button(action: toggleEmails) {
                            emailVisibilityIcon
                        }
                        .accessibilityLabel(showsEmail ? "隐藏所有邮箱" : "显示所有邮箱")
                    }
                    NavigationLink {
                        AddAccountView()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加账号")
                }
            }
        }
        .compatOnChange(of: pool.accounts.count) { count in
            if count < 2 { sorting = false }
        }
        .compatOnChange(of: segment) { next in
            if next == .models { sorting = false }
        }
        .onDisappear { sorting = false }
        .gatewayToast($toast)
    }

    private var sortingList: some View {
        List {
            Section {
                ForEach(Array(pool.accounts.enumerated()), id: \.element.id) { index, account in
                    let state = AccountDisplayStatus(account, pool: pool)
                    HStack {
                        AccountIdentity(account: account, position: index + 1, status: state)
                        Spacer(minLength: 4)
                        DotStatusText(title: state.title, color: state.tone)
                    }
                    .frame(minHeight: 36)
                    .listRowBackground(AppTheme.surface)
                    .accessibilityAction(named: Text("上移")) {
                        if index > 0 { pool.moveAccounts(from: IndexSet(integer: index), to: index - 1) }
                    }
                    .accessibilityAction(named: Text("下移")) {
                        if index + 1 < pool.accounts.count {
                            pool.moveAccounts(from: IndexSet(integer: index), to: index + 2)
                        }
                    }
                }
                .onMove { pool.moveAccounts(from: $0, to: $1) }
            } header: {
                Text("调度顺位")
            } footer: {
                Text("拖动右侧手柄调整顺位，松手后立即生效。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(.active))
    }

    private var poolOverview: some View {
        SurfaceCard {
            HStack(alignment: .center) {
                Text("\(pool.regionPauseMessage == nil ? pool.enabledHealthyCount : 0)")
                    .font(.title.bold().monospacedDigit())
                Text("/ \(pool.accounts.count) 可参与调度")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textSecondary)
                Spacer(minLength: 4)
                Button {
                    quotaAccountID = nil
                    segment = .models
                } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(invocations.history.todayCounts(live: server.liveInvocations).total.formatted())
                            .font(.title3.weight(.bold).monospacedDigit())
                        Label("查看全池额度", systemImage: "chevron.right")
                            .labelStyle(.titleAndIcon)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看全部账号模型额度")
            }
            if !pool.accounts.isEmpty {
                AccountHealthBar()
                let qualified = pool.accounts.filter { $0.isAccountAvailable() }.count
                let needsAttention = pool.accounts.filter { AccountDisplayStatus($0, pool: pool).needsAttention }.count
                let cooling = pool.accounts.filter { AccountDisplayStatus($0, pool: pool) == .cooldown }.count
                let disabled = pool.accounts.filter { !$0.isEnabled }.count
                FlowWrapLayout(horizontalSpacing: 9, verticalSpacing: 6) {
                    legend(qualified, "可用", AppTheme.success)
                    legend(cooling, "冷却", AppTheme.danger)
                    legend(needsAttention, "待处理", AppTheme.warning)
                    legend(disabled, "停用", AppTheme.textMuted)
                }
            }
            Divider()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                QuotaDayCaption(now: context.date, showsCountdown: true)
            }
        }
    }

    private func legend(_ count: Int, _ title: String, _ tone: Color) -> some View {
        DotStatusText(title: "\(title) \(count)", color: tone).fixedSize()
    }

    private var routingChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionEyebrow(text: "调度方式")
            SurfaceCard(padding: 12) {
                FunctionChoices(
                    options: RoutingStrategy.allCases,
                    selection: $container.config.routingStrategy,
                    horizontal: true,
                    title: \.displayName
                ) { $0 == .fillFirst ? "arrow.down.to.line" : "arrow.triangle.2.circlepath" }
                Text(container.config.routingStrategy == .fillFirst
                     ? "优先使用顺位最靠前的可用账号，失败或冷却时自动切换。"
                     : "按可用账号的顺位依次轮换。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            }
        }
    }

    private var accounts: some View {
        Section {
            if pool.accounts.isEmpty {
                SurfaceCard {
                    VStack(spacing: 12) {
                        Image(systemName: "person.badge.plus")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(accent)
                            .frame(width: 48, height: 48)
                            .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .accessibilityHidden(true)
                        VStack(spacing: 4) {
                            Text("暂无账号")
                                .font(.subheadline.weight(.semibold))
                            Text("添加 Google 账号后即可开始使用。")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        NavigationLink {
                            AddAccountView()
                        } label: {
                            Label("添加账号", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.accentContrast)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
            }
            ForEach(Array(pool.accounts.enumerated()), id: \.element.id) { index, account in
                accountCard(account, position: index + 1)
            }
        } header: {
            HStack {
                SectionEyebrow(text: "账号")
                Spacer()
                if pool.accounts.count > 1 {
                    Button("排序", systemImage: "line.3.horizontal") { sorting = true }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(accent)
                }
            }
        }
    }

    private func accountCard(_ account: AccountProfile, position: Int) -> some View {
        let status = AccountDisplayStatus(account, pool: pool)
        let today = invocations.history.todayCounts(accountID: account.id, live: server.liveInvocations)
        let secondaryStatus = pool.secondaryAccountStatus(
            for: account,
            isReady: pool.isInstanceReady(account.id),
            isBootstrapping: pool.isInstanceBootstrapping(account.id)
        )
        return SurfaceCard(padding: 13) {
            HStack(spacing: 5) {
                AccountIdentity(account: account, position: position, status: status)
                Spacer(minLength: 2)
                Toggle("启用 \(account.label)", isOn: Binding(
                    get: { account.isEnabled },
                    set: { pool.setAccountEnabled(id: account.id, enabled: $0) }
                ))
                .labelsHidden()
            }

            HStack {
                if let cooldown = account.activeCooldown(for: ""), status == .cooldown {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = cooldown.until.timeIntervalSince(context.date)
                        if remaining > 0 {
                            DotStatusText(title: "冷却 \(GatewayTime.clock(Int(ceil(remaining))))", color: AppTheme.danger)
                        } else {
                            let status = AccountDisplayStatus(account, pool: pool, now: context.date)
                            DotStatusText(title: status.title, color: status.tone)
                        }
                    }
                } else {
                    DotStatusText(title: status.title, color: status.tone)
                }
                Spacer(minLength: 4)
                if let secondaryStatus {
                    Text(secondaryStatus)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            emailRow(account)

            HStack(spacing: 6) {
                Button { openToday(account.id) } label: {
                    HStack(spacing: 5) {
                        Text("本周期调用")
                            .foregroundStyle(AppTheme.textSecondary)
                        Spacer(minLength: 4)
                        Text("\(today.total.formatted()) 次")
                            .fontWeight(.semibold)
                            .foregroundStyle(AppTheme.textPrimary)
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 11)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(AppTheme.recessedSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    quotaAccountID = account.id
                    segment = .models
                } label: {
                    HStack(spacing: 3) {
                        Text("模型额度")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 34)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
            }

            accountContext(account)
            accountControls(account, position: position)
        }
    }

    private func emailRow(_ account: AccountProfile) -> some View {
        let address = account.session.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let maskedAddress = account.session.maskedEmail
        let email = showsEmail ? address : maskedAddress
        return Button(action: toggleEmails) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "envelope").accessibilityHidden(true)
                ZStack(alignment: .topLeading) {
                    Text(address.isEmpty ? (account.hasUsableLogin ? "邮箱待同步" : "尚未登录 Google 账号") : email)
                        .compatMonospaced()
                    if !address.isEmpty {
                        Text(showsEmail ? maskedAddress : address)
                            .compatMonospaced()
                            .hidden()
                            .accessibilityHidden(true)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !address.isEmpty { emailVisibilityIcon }
            }
            .font(.caption)
            .foregroundStyle(AppTheme.textSecondary)
            .padding(8)
            .background(AppTheme.recessedSurface, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(address.isEmpty)
        .accessibilityHint(showsEmail ? "隐藏所有邮箱" : "显示所有邮箱")
        .contextMenu {
            if !address.isEmpty {
                Button("复制邮箱", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = address
                    toast = TransientMessage(text: "已复制邮箱")
                }
            }
        }
    }

    private var emailVisibilityIcon: some View {
        ZStack {
            Image(systemName: showsEmail ? "eye" : "eye.slash")
            Image(systemName: showsEmail ? "eye.slash" : "eye").hidden()
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func accountContext(_ account: AccountProfile) -> some View {
        if account.loginRequired == true {
            message("认证失败，请重新登录。", tone: AppTheme.warning)
        } else if let message = account.verificationRequiredMessage {
            self.message(
                "\(message)\n完成 Google 账号验证后点击「已验证，恢复使用」即可。",
                tone: AppTheme.warning
            )
        } else if let cooldown = account.activeCooldown(for: "") {
            message(cooldown.reason, tone: AppTheme.danger)
        }
    }

    private func message(_ text: String, tone: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(tone)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(tone.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private func accountControls(_ account: AccountProfile, position: Int) -> some View {
        let booting = pool.isInstanceBootstrapping(account.id)
        let cardActions = AccountCardActions(account)
        let showsWebInspector = container.config.signerMode == .fullPage
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            switch cardActions {
            case .login:
                action(account.loginRequired == true ? "重新登录" : "网页登录", icon: "safari", tint: accent) { actions.login(account.id) }
                action("导入 Cookie", icon: "square.and.arrow.down") { actions.importCookies(account.id) }
            case .verification:
                if showsWebInspector {
                    action("查看网页", icon: "macwindow", tint: AppTheme.warning) { actions.openWeb(account.id) }
                        .disabled(!server.isRunning)
                }
                action("已验证，恢复使用", icon: "checkmark.shield", tint: accent) { pool.clearVerificationRequired(for: account.id) }
            case .cooldown, .ready:
                action(booting ? "刷新中" : "刷新", icon: "arrow.clockwise", tint: accent) {
                    Task { await container.refreshAccount(id: account.id) }
                }
                .disabled(!server.isRunning || booting || pool.regionPauseMessage != nil)
                if cardActions == .cooldown {
                    action("清除冷却", icon: "flame.slash", tint: AppTheme.danger) { pool.clearCooldowns(for: account.id) }
                } else if showsWebInspector {
                    action("查看网页", icon: "macwindow", tint: accent) { actions.openWeb(account.id) }
                        .disabled(!server.isRunning)
                }
            }
            AccountActionsMenu(account: account, position: position, actions: actions, cardActions: cardActions) {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 42, height: 38)
                    .background(AppTheme.secondarySurface, in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityLabel("账号操作")
            }
        }
    }

    private func action(_ title: String, icon: String, tint: Color = AppTheme.textPrimary, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.bordered)
        .tint(tint)
    }

    private func toggleEmails() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { showsEmail.toggle() }
    }
}

private struct AccountsTitleDisplayModeModifier: ViewModifier {
    let sorting: Bool

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.toolbarTitleDisplayMode(sorting ? .inline : .inlineLarge)
        } else {
            content.navigationBarTitleDisplayMode(sorting ? .inline : .automatic)
        }
    }
}

private extension View {
    @ViewBuilder
    func compatOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            onChange(of: value, perform: action)
        }
    }

    @ViewBuilder
    func compatMonospaced() -> some View {
        if #available(iOS 16.1, *) {
            fontDesign(.monospaced)
        } else {
            font(.system(.caption, design: .monospaced))
        }
    }
}

enum AccountCardActions {
    case login, verification, cooldown, ready

    init(_ account: AccountProfile) {
        if !account.hasUsableLogin { self = .login }
        else if account.verificationRequiredMessage != nil { self = .verification }
        else if account.activeCooldown(for: "") != nil { self = .cooldown }
        else { self = .ready }
    }
}

struct AccountActionsMenu<LabelContent: View>: View {
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var pool: WebViewSignerPool
    @EnvironmentObject private var server: LocalHTTPServer
    let account: AccountProfile
    let position: Int
    let actions: AccountActions
    var cardActions: AccountCardActions? = nil
    @ViewBuilder var label: () -> LabelContent

    var body: some View {
        let now = Date()
        let showsWebInspector = container.config.signerMode == .fullPage
        let hasActiveCooldown = account.cooldowns.values.contains { $0.until > now }
        let clearsCooldownOnCard = cardActions == .cooldown
        Menu {
            Section {
                if cardActions != .login {
                    Button(account.hasUsableLogin || account.loginRequired == true ? "重新登录" : "网页登录", systemImage: "safari") {
                        actions.login(account.id)
                    }
                    Button("导入 Cookie", systemImage: "square.and.arrow.down") { actions.importCookies(account.id) }
                }
                if showsWebInspector && cardActions != .ready && cardActions != .verification {
                    Button("查看网页", systemImage: "macwindow") { actions.openWeb(account.id) }
                        .disabled(!server.isRunning)
                }
            }
            Section {
                Button("重命名", systemImage: "pencil") {
                    actions.rename(account.id)
                }
                if position > 1 {
                    Button("移到首位", systemImage: "arrow.up.to.line") { pool.moveAccountToTop(id: account.id) }
                }
                if cardActions == nil {
                    Button(account.isEnabled ? "停用账号" : "启用账号", systemImage: "power") {
                        pool.setAccountEnabled(id: account.id, enabled: !account.isEnabled)
                    }
                }
                if !clearsCooldownOnCard && hasActiveCooldown {
                    Button("清除冷却", systemImage: "flame.slash") { pool.clearCooldowns(for: account.id) }
                }
                if cardActions != .verification && account.verificationRequiredMessage != nil {
                    Button("已验证，恢复使用", systemImage: "checkmark.shield") { pool.clearVerificationRequired(for: account.id) }
                }
            }
            Section {
                Button("删除账号", systemImage: "trash", role: .destructive) {
                    actions.confirmDelete(account.id)
                }
            }
        } label: {
            label()
        }
        .buttonStyle(.plain)
    }
}
