import AVFoundation
import Combine
import SwiftUI

private struct AccountSheetTarget: Identifiable {
    let id: UUID
}

private struct AccountRemovalTarget {
    let id: UUID
    let label: String
}

struct RootView: View {
    @EnvironmentObject private var container: AppContainer

    private enum Tab { case overview, accounts, records, settings }
    @State private var selectedTab: Tab = .overview
    @State private var accountsSegment: AccountsView.Segment = .accounts
    @State private var quotaAccountID: UUID?
    @State private var recordSection: LogsView.LogSection = .calls
    @State private var recordFilter = InvocationHistoryFilter()
    @State private var settingsPath = NavigationPath()
    @State private var attentionCount = 0

    @State private var loginTarget: AccountSheetTarget?
    @State private var importTarget: AccountSheetTarget?
    @State private var debugTarget: AccountSheetTarget?
    @State private var inspectedSigner: AccountSignerInstance?
    @State private var renameTarget: UUID?
    @State private var renameDraft = ""
    @State private var removalTarget: AccountRemovalTarget?

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                DashboardView(
                    actions: accountActions,
                    openAccounts: {
                        accountsSegment = .accounts
                        selectedTab = .accounts
                    },
                    openAccountQuota: { accountID in
                        quotaAccountID = accountID
                        accountsSegment = .models
                        selectedTab = .accounts
                    },
                    openRecords: openRecords, openToday: openToday,
                    openKeepAliveSettings: {
                        var path = NavigationPath()
                        path.append(SettingsRoute.background)
                        settingsPath = path
                        selectedTab = .settings
                    }
                )
            }
            .tabItem { Label("概览", systemImage: "gauge.with.dots.needle.67percent") }
            .tag(Tab.overview)

            NavigationStack {
                AccountsView(
                    segment: $accountsSegment,
                    quotaAccountID: $quotaAccountID,
                    actions: accountActions,
                    openToday: openToday,
                    openFilteredRecords: openFilteredRecords
                )
            }
            .tabItem { Label("账号", systemImage: "person.2") }
            .badge(attentionCount)
            .tag(Tab.accounts)

            NavigationStack {
                LogsView(selectedSection: $recordSection, invocationFilter:$recordFilter)
            }
            .tabItem { Label("记录", systemImage: "list.bullet.rectangle") }
            .tag(Tab.records)

            NavigationStack(path: $settingsPath) {
                SettingsView()
            }
            .tabItem { Label("设置", systemImage: "gearshape") }
            .tag(Tab.settings)
        }
        .onReceive(container.pool.$poolState.map { state in
            state.accounts.filter { $0.isEnabled && (!$0.hasUsableLogin || $0.verificationRequiredMessage != nil) }.count
        }.removeDuplicates()) { attentionCount = $0 }
        .tint(AppTheme.accent)
        .preferredColorScheme(container.config.appearanceMode.preferredColorScheme)
        .background(alignment: .topLeading) {
            BackgroundSignerViews(pool: container.pool)
        }
        .background(alignment: .bottomTrailing) {
            PictureInPictureInlineHost(keepAlive: container.keepAlive)
                .padding(.bottom, 60)
        }
        .sheet(item: $loginTarget) { target in
            LoginWebViewSheet(target: .existing(target.id))
                .appPresentationTheme()
        }
        .sheet(item: $importTarget) { target in
            CookieImportSheet(target: .existing(target.id))
                .appPresentationTheme()
        }
        .sheet(item: $debugTarget, onDismiss: releaseInspector) { _ in
            if let inspectedSigner {
                SignerDebugSheet(signer: inspectedSigner)
                    .appPresentationTheme()
            }
        }
        .alert("重命名账号", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        ), presenting: renameTarget) { id in
            TextField("账号名称", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") { container.pool.renameAccount(id: id, label: renameDraft) }
        }
        .confirmationDialog("删除账号", isPresented: Binding(
            get: { removalTarget != nil },
            set: { if !$0 { removalTarget = nil } }
        ), titleVisibility: .visible, presenting: removalTarget) { target in
            Button("删除账号", role: .destructive) {
                Task { await container.pool.deleteAccount(id: target.id) }
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("删除「\(target.label)」并清除其本地登录状态和网页数据？")
        }
        .onChange(of: container.server.isRunning) { isRunning in
            if !isRunning {
                debugTarget = nil
            }
        }
        .onChange(of: container.config.signerMode) { mode in
            if mode != .full
