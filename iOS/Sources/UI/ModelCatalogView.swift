import SwiftUI

struct ModelCatalogView: View {
    @EnvironmentObject private var server: LocalHTTPServer
    @EnvironmentObject private var container: AppContainer

    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    @State private var filter: PlaygroundCatalogFilter = .all
    @State private var selected: PlaygroundCatalogEntry?
    @State private var toast: TransientMessage?

    var body: some View {
        let catalog = server.modelCatalog
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = catalog.entries.filter { entry in
            filter.includes(entry.model) && (query.isEmpty || entry.id.localizedCaseInsensitiveContains(query)
                || entry.model.displayName.localizedCaseInsensitiveContains(query))
        }

        Group {
            if server.isStarting {
                ProgressView("正在加载模型").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !server.isRunning {
                CompatContentUnavailableView {
                    Label("服务未运行", systemImage: "cpu")
                } description: {
                    Text("启动服务后会加载各账号的模型目录。")
                } actions: {
                    Button { container.toggleService() } label: {
                        Label("启动服务", systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 156)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            } else {
                VStack(spacing: 0) {
                    searchField
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    filterChips(totalCount: catalog.entries.count)
                        .padding(.vertical, 6)

                    List {
                        if catalog.usesDefaults {
                            Section {
                                Label("当前使用内置模型列表", systemImage: "info.circle")
                                    .font(.footnote)
                                    .foregroundStyle(AppTheme.textSecondary)
                            } footer: {
                                Text("获取到账号模型目录后会自动更新。")
                            }
                            .listRowBackground(AppTheme.surface)
                        }
                        if entries.isEmpty {
                            CompatContentUnavailableView(
                                "没有匹配的模型", systemImage: "magnifyingglass",
                                description: Text("换一个筛选条件或搜索词。")
                            )
                            .listRowBackground(Color.clear)
                        } else {
                            ForEach(entries) { entry in
                                row(entry)
                                    .listRowBackground(AppTheme.surface)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .scrollContentMarginsCompat(.top, 0)
                    .scrollDismissesKeyboard(.immediately)
                }
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle("模型目录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if server.isRunning, !catalog.entries.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        UIPasteboard.general.string = catalog.entries.map(\.id).joined(separator: "\n")
                        toast = TransientMessage(text: "已复制 \(catalog.entries.count) 个模型 ID")
                    } label: {
                        Label("复制全部模型 ID", systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .sheet(item: $selected) { ModelCatalogDetail(entry: $0).appPresentationTheme() }
        .gatewayToast($toast)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AppTheme.textSecondary)
                .accessibilityHidden(true)
            TextField("搜索模型名称或 ID", text: $searchText)
                .focused($isSearchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { isSearchFocused = false }
                .frame(minHeight: 44)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.textSecondary)
                .accessibilityLabel("清空搜索")
            }
        }
        .font(.subheadline)
        .padding(.leading, 12)
        .padding(.trailing, searchText.isEmpty ? 12 : 0)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func filterChips(totalCount: Int) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach(PlaygroundCatalogFilter.allCases) { option in
                    let selected = filter == option
                    let label = option == .all ? "\(option.rawValue) \(totalCount)" : option.rawValue
                    Button { filter = option } label: {
                        Text(label)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(selected ? AppTheme.surface : AppTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(selected ? AppTheme.textPrimary : AppTheme.surface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
    }

    private func row(_ entry: PlaygroundCatalogEntry) -> some View {
        HStack(alignment: .center, spacing: 9) {
            Button {
                isSearchFocused = false
                selected = entry
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.model.displayName).font(.subheadline.weight(.semibold))
                        Spacer(minLength: 3)
                        if let tier = entry.requiredTier, let label = entry.requiredTierLabel {
                            GatewayTag(title: label, color: AppTheme.tierColor(for: tier))
                        }
                    }
                    Text(entry.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 3) {
                        if let input = entry.model.inputTokenLimit { Text("输入 \(input.formatted())") }
                        if let output = entry.model.outputTokenLimit, let total = entry.model.totalOutputTokenLimit, total > output {
                            Text("单次输出 \(output.formatted()) · 总输出 \(total.formatted())")
                        } else if let total = entry.model.totalOutputTokenLimit ?? entry.model.outputTokenLimit {
                            Text("输出 \(total.formatted())")
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 51, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
           Button {
                UIPasteboard.general.string = entry.id
                toast = TransientMessage(text: "已复制模型 ID")
            } label: {
                Label("复制模型 ID", systemImage: "doc.on.doc")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }
}

private struct ModelCatalogDetail: View {
    @EnvironmentObject private var pool: WebViewSignerPool
    @Environment(\.dismiss) private var dismiss
    let entry: PlaygroundCatalogEntry
    @State private var toast: TransientMessage?

    var body: some View {
        let thinkingChoices = entry.model.supportedThinkingSuffixes
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    identity
                    limits
                    if !thinkingChoices.isEmpty {
                        variants(thinkingChoices)
                    }
                }
                .padding(16)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("模型详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .gatewayToast($toast)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var identity: some View {
        SurfaceCard {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.model.displayName).font(.title3.bold())
                Spacer(minLength: 4)
                if let tier = entry.requiredTier, let label = entry.requiredTierLabel {
                    GatewayTag(title: label, color: AppTheme.tierColor(for: tier))
                }
            }
            copyRow(entry.id, description: "模型 ID")
            if let description = entry.model.description, !description.isEmpty, description != entry.model.displayName {
                Text(description).font(.footnote).foregroundStyle(AppTheme.textSecondary)
            }
            let eligible = pool.accounts.filter {
                entry.accountIDs.contains($0.id) && $0.isAccountAvailable() && $0.activeCooldown(for: entry.model.upstreamModel) == nil
            }
            if !entry.accountIDs.isEmpty {
                LabeledContent("可调度账号") {
                    Text(eligible.isEmpty ? "暂无" : eligible.map(\.label).joined(separator: " · "))
                        .multilineTextAlignment(.trailing)
                }
                .font(.footnote)
            }
        }
    }

    private var limits: some View {
        SurfaceCard {
            if let version = entry.model.version { LabeledContent("版本", value: version) }
            if let input = entry.model.inputTokenLimit { LabeledContent("输入上限", value: "\(input.formatted()) tokens") }
            if let output = entry.model.outputTokenLimit,
               let continued = entry.model.continuedOutputTokenLimit,
               continued > output {
                LabeledContent("单次输出上限", value: "\(output.formatted()) tokens")
                LabeledContent("总输出上限", value: "\(continued.formatted()) tokens")
            } else if let limit = entry.model.totalOutputTokenLimit ?? entry.model.outputTokenLimit {
                LabeledContent("输出上限", value: "\(limit.formatted()) tokens")
            }
            if entry.model.version == nil, entry.model.inputTokenLimit == nil, entry.model.totalOutputTokenLimit == nil {
                Text("当前目录未提供输入、输出上限。").foregroundStyle(AppTheme.textSecondary)
            }
        }
        .font(.footnote.monospacedDigit())
    }

    private func variants(_ choices: [(suffix: String, description: String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionEyebrow(text: "思考档位")
            SurfaceCard {
                ForEach(choices, id: \.suffix) { item in
                    if item.suffix != choices.first?.suffix { Divider() }
                    copyRow(entry.id + item.suffix, description: item.description)
                }
            }
        }
    }

    private func copyRow(_ model: String, description: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(model).font(.footnote.monospaced()).fixedSize(horizontal: false, vertical: true)
                Text(description).font(.caption).foregroundStyle(AppTheme.textSecondary)
            }
            Spacer(minLength: 4)
            Button {
                copy(model, message: "已复制模型 ID")
            } label: {
                Label("复制 \(model)", systemImage: "doc.on.doc")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }

    private func copy(_ value: String, message: String) {
        UIPasteboard.general.string = value
        toast = TransientMessage(text: message)
    }
}
