import Combine
import SwiftUI
import UIKit

struct LogsView: View {
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var logger: DiagnosticLogger
    @EnvironmentObject private var rawCaptures: RawTrafficStore

    @Binding var selectedSection: LogSection
    @Binding var invocationFilter: InvocationHistoryFilter
    @State private var showsClear = false
    @State private var selectedCapture: RawCaptureSummary?
    @State private var selectedLevel: LevelFilter = .all
    @State private var captureFilter: CaptureFilter = .chat
    @State private var searchSection: LogSection
    @State private var isClosingSearch = false
    @State private var runtimeSearchText = ""
    @State private var captureSearchText = ""
    @State private var copiedHint: TransientMessage?
    @State private var selectedLaunchID: UUID?
    @State private var archive: ArchivedLogs?
    @State private var isExportingLogs = false
    @State private var exportedLogItem: ExportedLogFile?

    private struct ExportedLogFile: Identifiable {
        let id = UUID()
        let url: URL
        let count: Int
    }

    init(selectedSection: Binding<LogSection>, invocationFilter: Binding<InvocationHistoryFilter>) {
        _selectedSection = selectedSection
        _invocationFilter = invocationFilter
        _searchSection = State(initialValue: selectedSection.wrappedValue)
    }

    private struct RuntimeQuery: Hashable {
        let launchID: UUID
        let historyRevision: Int
        let filter: RuntimeLogFilter
    }

    private struct ArchivedLogs {
        let query: RuntimeQuery
        let generation = UUID()
        var liveBoundary: Int64?
        var entriesToShow = 300
        var page = RuntimeLogPage()
        var requestID: UUID?
    }

    private var accentColor: Color { AppTheme.accent }

    enum LogSection: String, CaseIterable, Identifiable {
        case calls = "调用记录"
        case captures = "请求与响应"
        case runtime = "运行日志"
        var id: String { rawValue }
    }

    enum CaptureFilter: String, CaseIterable, Identifiable {
        case chat = "对话请求"
        case control = "其他请求"
        case all = "全部"
        var id: String { rawValue }

        func matches(_ category: RawCaptureCategory) -> Bool {
            switch self {
            case .chat: return category == .chat
            case .control: return category == .control
            case .all: return true
            }
        }
    }

    enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case info = "INFO+"
        case warn = "WARN+"
        case error = "ERROR"
        var id: String { rawValue }

        func matches(_ level: LogLevel) -> Bool {
            switch self {
            case .all: return true
            case .info: return level != .debug
            case .warn: return level == .warn || level == .error
            case .error: return level == .error
            }
        }
    }

    private var previousLaunches: [RuntimeLogLaunch] {
        logger.history.launches.filter { $0.id != logger.archive.currentLaunch.id }
    }

    private var runtimeQuery: RuntimeQuery {
        RuntimeQuery(
            launchID: selectedLaunchID ?? logger.archive.currentLaunch.id,
            historyRevision: logger.history.revision,
            filter: RuntimeLogFilter(
                levels: Set(LogLevel.allCases.filter(selectedLevel.matches)),
                query: runtimeSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
    }

    private var filteredEntries: [LogEntry] {
        let query = runtimeQuery
        let saved = archive?.query == query ? (archive?.page.entries ?? []) : []
        guard selectedLaunchID == nil else { return saved }
        let live = logger.entries
        let entries = live.reversed().filter(query.filter.matches)
        guard let firstID = live.first?.id else { return saved }
        return entries + saved.filter { $0.id < firstID }
    }

    private var filteredCaptures: [RawCaptureSummary] {
        let q = captureSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return rawCaptures.summaries.filter { item in
            guard captureFilter.matches(item.category) else { return false }
            if q.isEmpty { return true }
            return item.model.lowercased().contains(q) ||
                item.protocolKind.lowercased().contains(q) ||
                item.clientPath.lowercased().contains(q)
        }
    }

    private var currentSearch: Binding<String> {
        let section = searchSection
        let target: Binding<String>
        switch section {
        case .calls: target = $invocationFilter.text
        case .runtime: target = $runtimeSearchText
        case .captures: target = $captureSearchText
        }
        return Binding(get: { target.wrappedValue }, set: { text in
            guard !isClosingSearch, selectedSection == section, searchSection == section else { return }
            target.wrappedValue = text
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            SectionPicker(selection: $selectedSection, searchSection: $searchSection, isClosingSearch: $isClosingSearch)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            if selectedSection == .calls {
                InvocationRecordsView(filter: $invocationFilter)
            } else {
                diagnosticsBody
            }
        }
        .navigationTitle("记录")
        .inlineLargeTitleCompat()
        .task(id: selectedSection == .runtime ? runtimeQuery : nil) {
            guard selectedSection == .runtime else { return }
            let query = runtimeQuery
            let initialLive = logger.entries
            await loadArchivedLogs(for: query)
            if query.launchID == logger.archive.currentLaunch.id {
                await followLiveBoundary(for: query, initialLive: initialLive)
            }
        }
        .onChange(of: previousLaunches) { launches in
            if let selectedLaunchID, !launches.contains(where: { $0.id == selectedLaunchID }) {
                self.selectedLaunchID = nil
            }
        }
        .searchable(
            text: currentSearch,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: searchSection == .calls ? "搜索模型、账号、请求 ID、报错" : (searchSection == .runtime ? "搜索日志" : "搜索模型、路径或协议")
        )
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if selectedSection == .runtime {
                    Button {
                        Task { await exportRuntimeLogsToFile() }
                    } label: {
                        if isExportingLogs {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    .disabled(isExportingLogs)
                    .accessibilityLabel("导出日志文件")

                    Button {
                        let dump = filteredEntries.reversed().map(\.exportLine).joined(separator: "\n")
                        if dump.isEmpty {
                            showCopied("暂无日志")
                        } else {
                            UIPasteboard.general.string = dump
                            showCopied("已复制 \(filteredEntries.count) 条日志")
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel("复制当前日志")
                }
                if selectedSection != .calls {
                    Button(role: .destructive) {
                        showsClear = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(selectedSection == .runtime ? "清空日志" : "清空请求和响应数据")
                }
            }
        }
        .confirmationDialog(
            selectedSection == .runtime ? "清空所选启动批次的日志？" : "清空请求和响应数据？",
            isPresented: $showsClear, titleVisibility: .visible
        ) {
            Button(selectedSection == .runtime ? "清空日志" : "清空请求和响应数据", role: .destructive) {
                if selectedSection == .runtime {
                    logger.clear(launchID: selectedLaunchID)
                    archive = nil
                } else if selectedSection == .captures {
                    Task { await rawCaptures.clearAll() }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .overlay(alignment: .bottom) {
            if let hint = copiedHint {
                Text(hint.text)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AppTheme.tertiarySurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(AppTheme.strongBorder, lineWidth: 1))
                    .padding(.bottom, 16)
            }
        }
        .dismissMessage($copiedHint)
        .background(AppTheme.background.ignoresSafeArea())
        .sheet(item: $selectedCapture) { RawCaptureDetailSheet(summary: $0).appPresentationTheme() }
        .sheet(item: $exportedLogItem, onDismiss: {
            cleanupExportedLogFile()
        }) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
    }

    @State private var pendingCleanupURL: URL?

    private func cleanupExportedLogFile() {
        if let url = pendingCleanupURL {
            try? FileManager.default.removeItem(at: url)
            pendingCleanupURL = nil
        }
    }

    private func exportRuntimeLogsToFile() async {
        guard !isExportingLogs else { return }
        isExportingLogs = true
        defer { isExportingLogs = false }

        let query = runtimeQuery
        var entries = await logger.archive.exportAll(launchID: query.launchID, filter: query.filter)
        if query.launchID == logger.archive.currentLaunch.id {
            var seen = Set(entries.map(\.id))
            for liveEntry in logger.entries where query.filter.matches(liveEntry) {
                if seen.insert(liveEntry.id).inserted {
                    entries.append(liveEntry)
                }
            }
            entries.sort { $0.id < $1.id }
        }

        guard !entries.isEmpty else {
            showCopied("暂无可导出的日志")
            return
        }

        let content = entries.map(\.exportLine).joined(separator: "\n") + "\n"
        let stamp = Self.exportFilenameStamp.format(Date())
        let filename = "gggateway-logs-\(stamp).txt"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            cleanupExportedLogFile()
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            pendingCleanupURL = fileURL
            exportedLogItem = ExportedLogFile(url: fileURL, count: entries.count)
        } catch {
            showCopied("导出失败：\(error.localizedDescription)")
        }
    }

    fileprivate static let exportFilenameStamp = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
        locale: Locale(identifier: "en_US_POSIX"), timeZone: .autoupdatingCurrent, calendar: Calendar(identifier: .gregorian)
    )

    private struct SectionPicker: View {
        @Environment(\.dismissSearch) private var dismissSearch
        @Environment(\.isSearching) private var isSearching
        @Binding var selection: LogSection
        @Binding var searchSection: LogSection
        @Binding var isClosingSearch: Bool

        var body: some View {
            Picker("视图", selection: $selection) {
                ForEach(LogSection.allCases) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .onChangeCompat(of: selection, initial: true) { section in
                guard searchSection != section, !isClosingSearch else { return }
                if isSearching {
                    isClosingSearch = true
                    dismissSearch()
                } else {
                    searchSection = section
                }
            }
            .onChangeCompat(of: isSearching, initial: true) { searching in
                guard !searching, isClosingSearch else { return }
                searchSection = selection
                isClosingSearch = false
            }
        }
    }

    private var diagnosticsBody: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                if selectedSection == .runtime {
                    if !previousLaunches.isEmpty {
                        Picker("App 启动批次", selection: $selectedLaunchID) {
                            Text("本次启动").tag(nil as UUID?)
                            ForEach(previousLaunches) { launch in
                                Text(launch.startedAt.formatted(date: .abbreviated, time: .standard))
                                    .tag(Optional(launch.id))
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Picker("级别", selection: $selectedLevel) {
                        ForEach(LevelFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                } else {
                    Picker("请求类型", selection: $captureFilter) {
                        ForEach(CaptureFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(AppTheme.background)

            if selectedSection == .runtime {
                runtimeLogsList
            } else {
                rawCapturesView
            }
        }
    }

    @ViewBuilder
    private var runtimeLogsList: some View {
        let entries = filteredEntries
        let state = archive?.query == runtimeQuery ? archive : nil
        if entries.isEmpty && state?.requestID == nil && state?.page.hasMore != true {
            CompatContentUnavailableView("暂无日志", systemImage: "doc.text.magnifyingglass")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.background)
        } else {
            List {
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(entry.formattedTime)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(AppTheme.textMuted)
                            Text(entry.level.rawValue)
                                .font(.system(.caption2, design: .monospaced).weight(.bold))
                                .foregroundStyle(color(for: entry.level))
                            Text(entry.category)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(AppTheme.secondarySurface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        Text(entry.message)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(AppTheme.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .listRowBackground(AppTheme.surface)
                }

                if state?.requestID != nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(AppTheme.surface)
                } else if state?.page.hasMore == true {
                    Button("加载更早的日志") {
                        let query = runtimeQuery
                        Task { await loadArchivedLogs(for: query, older: true) }
                    }
                    .listRowBackground(AppTheme.surface)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(AppTheme.background)
            .refreshable { await loadArchivedLogs(for: runtimeQuery) }
        }
    }

    private func loadArchivedLogs(for query: RuntimeQuery, older: Bool = false) async {
        let requestID = UUID()
        let beforeID: Int64?
        if older {
            guard var state = archive, state.query == query, state.requestID == nil,
                  state.page.hasMore, let oldest = state.page.entries.last else { return }
            beforeID = oldest.id
            state.requestID = requestID
            archive = state
        } else {
            let isCurrentLaunch = query.launchID == logger.archive.currentLaunch.id
            beforeID = isCurrentLaunch ? logger.entries.first?.id : nil
            archive = ArchivedLogs(query: query, liveBoundary: isCurrentLaunch ? (beforeID ?? 1) : nil, requestID: requestID)
        }

        let page = await logger.archive.page(
            launchID: query.launchID, beforeID: beforeID, filter: query.filter, limit: 300
        )
        guard var state = archive, state.requestID == requestID else { return }
        guard !Task.isCancelled else {
            state.requestID = nil
            archive = state
            return
        }
        state.requestID = nil
        state.page.entries.append(contentsOf: page.entries)
        if older { state.entriesToShow += 300 }
        state.page.hasMore = page.hasMore
        archive = state
    }

    private func followLiveBoundary(for query: RuntimeQuery, initialLive: [LogEntry]) async {
        let (snapshots, continuation) = AsyncStream<[LogEntry]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = logger.$entries.sink { continuation.yield($0) }
        defer {
            observation.cancel()
            continuation.finish()
        }

        var previous = initialLive
        for await current in snapshots {
            await fillArchiveGap(for: query, previous: previous, current: current)
            previous = current
        }
    }

    private func fillArchiveGap(for query: RuntimeQuery, previous: [LogEntry], current: [LogEntry]) async {
        guard let state = archive, state.query == query, let oldBoundary = state.liveBoundary,
              let newBoundary = current.first?.id, newBoundary > oldBoundary else { return }

        let missing: [LogEntry]
        var hasUnloadedGap = false
        if container.config.retainRuntimeLogs, let first = previous.first, let last = previous.last,
           first.id <= oldBoundary, last.id >= newBoundary - 1 {
            missing = previous.reversed().filter {
                $0.id >= oldBoundary && $0.id < newBoundary && query.filter.matches($0)
            }
        } else {
            var before = newBoundary
            var pages: [LogEntry] = []
            let limit = state.entriesToShow + 1
            while pages.count < limit, !Task.isCancelled {
                let page = await logger.archive.page(
                    launchID: query.launchID, beforeID: before, afterID: oldBoundary - 1,
                    filter: query.filter, limit: min(300, limit - pages.count)
                )
                guard archive?.generation == state.generation else { return }
                pages.append(contentsOf: page.entries)
                hasUnloadedGap = page.hasMore
                guard page.hasMore, let last = page.entries.last else { break }
                before = last.id
            }
            missing = pages
        }
        guard !Task.isCancelled, var updated = archive, updated.generation == state.generation else { return }
        if hasUnloadedGap {
            updated.page.entries = Array(missing.prefix(updated.entriesToShow))
            updated.page.hasMore = true
            updated.requestID = nil
        } else if !missing.isEmpty {
            let ids = Set(missing.map(\.id))
            updated.page.entries.removeAll { ids.contains($0.id) }
            updated.page.entries.insert(contentsOf: missing, at: 0)
            if updated.requestID == nil, updated.page.entries.count > updated.entriesToShow {
                updated.page.entries.removeLast(updated.page.entries.count - updated.entriesToShow)
                updated.page.hasMore = true
            }
        }
        updated.liveBoundary = newBoundary
        archive = updated
    }

    @ViewBuilder
    private var rawCapturesView: some View {
        if filteredCaptures.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "tray")
                    .font(.largeTitle)
                    .foregroundStyle(AppTheme.textMuted)
                Text(container.config.rawCaptureEnabled ? "当前分类下暂无请求与响应" : "请求与响应保存已关闭")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                Text(container.config.rawCaptureEnabled ? "发送请求后会在这里展示原始报文" : "可在「设置 → 请求与响应」中开启保存。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.background)
        } else {
            let items = filteredCaptures
            let dayGroups = GatewayTime.groupByDay(items, date: \.createdAt)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    HStack {
                        Text("共 \(items.count.formatted()) 条")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                        Spacer()
                        Text("\(ByteCountFormatter.string(fromByteCount: rawCaptures.totalBytes, countStyle: .file)) / \(container.config.rawCaptureMaxStorageMB) MB")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 4)

                    ForEach(dayGroups) { group in
                        Section {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(group.items) { item in
                                    if item.id != group.items.first?.id { Divider().padding(.horizontal, 12) }
                                    Button {
                                        selectedCapture = item
                                    } label: {
                                        rawCaptureRow(item)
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
                                count: group.items.count
                            )
                        }
                    }
                }
                .padding(.bottom, 16)
            }
            .background(AppTheme.background)
        }
    }

    private func rawCaptureRow(_ item: RawCaptureSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                CaptureStatusTagView(code: item.httpStatus)
                Text(item.model.isEmpty ? item.clientPath : item.model)
                    .font(.system(.footnote, design: .monospaced).weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(GatewayTime.clockTime(item.createdAt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize()
            }
            HStack(spacing: 5) {
                GatewayTag(title: item.protocolKind, color: accentColor)
                    .fixedSize()
                if item.category == .chat {
                    GatewayTag(
                        title: item.stream ? "流式" : "非流",
                        color: item.stream ? AppTheme.thinking : AppTheme.tierColor(for: .pro)
                    )
                    .fixedSize()
                } else {
                    GatewayTag(title: "其他", color: AppTheme.textSecondary)
                        .fixedSize()
                }
                if !item.accountLabel.isEmpty {
                    GatewayTag(title: item.accountLabel, color: AppTheme.textSecondary, truncates: true)
                }
            }
            HStack(spacing: 10) {
                Text(GatewayTime.latency(item.durationMs))
                Text(item.formattedSize)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(AppTheme.textMuted)
        }
    }

    private func showCopied(_ msg: String) {
        copiedHint = TransientMessage(text: msg)
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .debug: return AppTheme.textMuted
        case .info: return accentColor
        case .warn: return AppTheme.warning
        case .error: return AppTheme.danger
        }
    }
}

private struct RawCaptureDetailSheet: View {
    let summary: RawCaptureSummary
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            RawCaptureDetailView(summary: summary)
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

private struct CaptureStatusTagView: View {
    let code: Int
    var showsProtocol: Bool = false

    var body: some View {
        let color: Color = switch code {
        case 200..<400: AppTheme.success
        case 429: AppTheme.warning
        case 0, 499: AppTheme.textSecondary
        default: AppTheme.danger
        }
        let label: String = switch code {
        case 499: "取消"
        case 0: "—"
        default: showsProtocol ? "HTTP \(code)" : "\(code)"
        }
        StatusCodeTag(title: label, color: color, fixedThreeDigitSize: !showsProtocol)
    }
}

struct RawCaptureDetailView: View {
    let summary: RawCaptureSummary
    var linksToInvocation = true

    @State private var entry: RawCaptureEntry?
    @State private var selectedTab: DetailTab = .request
    @State private var requestSource: RequestSource = .client
    @State private var upstreamMode: CapturedResponse.Mode = .raw
    @State private var clientMode: CapturedResponse.Mode = .merged
    @State private var selectedUpstreamRound = 1
    @State private var copiedHint: TransientMessage?
    @State private var exportedCaptureItem: ExportedCaptureFile?
    @State private var pendingCleanupURL: URL?

    private struct ExportedCaptureFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    enum DetailTab: String, CaseIterable, Identifiable {
        case request = "请求"
        case upstream = "上游响应"
        case client = "返回客户端"
        var id: String { rawValue }
    }

    enum RequestSource: String, CaseIterable, Identifiable {
        case client = "客户端请求"
        case upstreamWire = "发往上游"
        var id: String { rawValue }
    }

    var body: some View {
        let displayedResponse = entry.flatMap(response(for:))
        let selection = selectedTab == .upstream ? $upstreamMode : $clientMode
        let mode = displayedResponse?.mode(preferred: selection.wrappedValue)
        let rounds = availableRounds(response: displayedResponse, mode: mode)
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    CaptureStatusTagView(code: summary.httpStatus, showsProtocol: true)
                    Text(summary.protocolKind)
                    Spacer()
                    Text(GatewayTime.latency(summary.durationMs))
                    Text(summary.formattedSize)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
                HStack {
                    Text(GatewayTime.fullDateTime(summary.createdAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    if !summary.accountLabel.isEmpty {
                        Text(summary.accountLabel)
                            .font(.caption2)
                            .foregroundStyle(AppTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                if linksToInvocation, let id = summary.invocationID {
                    NavigationLink {
                        InvocationDetailView(id: id, linksToCapture: false)
                    } label: {
                        Label("查看对应调用", systemImage: "list.bullet.rectangle")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                Picker("视图", selection: $selectedTab) {
                    ForEach(DetailTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                if selectedTab == .request, let entry, !entry.upstreamWireBody.isEmpty || entry.upstreamRounds != nil {
                    Picker("请求来源", selection: $requestSource) {
                        ForEach(RequestSource.allCases) { src in
                            Text(src.rawValue).tag(src)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if let response = displayedResponse, let mode, response.modes.count > 1 {
                    Picker("响应视图", selection: Binding(get: { mode }, set: { selection.wrappedValue = $0 })) {
                        ForEach(response.modes, id: \.self) { option in
                            Text(modeLabel(option, fragmentCount: response.fragments.count)).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if rounds.count > 1 {
                    if rounds.count <= 4 {
                        roundPicker(rounds)
                            .pickerStyle(.segmented)
                    } else {
                        roundPicker(rounds)
                            .pickerStyle(.menu)
                    }
                }
            }
            .padding()
            .background(AppTheme.background)

            Divider()

            ScrollView {
                if let entry {
                    if mode == .fragments, let response = displayedResponse {
                        fragmentsContent(response)
                    } else {
                        CaptureCodeText(text: contentText(for: entry, response: displayedResponse, mode: mode, previewRequest: true))
                            .padding()
                    }
                } else {
                    Text("加载中或该记录已被自动清理...")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
            .background(AppTheme.secondarySurface)
        }
        .navigationTitle(summary.model)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if let entry {
                        exportCurrentContentToFile(entry: entry, response: displayedResponse, mode: mode)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(entry == nil)
                .accessibilityLabel("导出当前内容为文件")

                Button {
                    if let entry {
                        UIPasteboard.general.string = contentText(for: entry, response: displayedResponse, mode: mode)
                        copiedHint = TransientMessage(text: "已复制当前内容")
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .disabled(entry == nil)
                .accessibilityLabel("复制当前内容")
            }
        }
        .task(id: summary.id) {
            let loaded = await RawTrafficStore.shared.loadEntry(id: summary.id)
            if !Task.isCancelled { entry = loaded }
        }
        .sheet(item: $exportedCaptureItem, onDismiss: {
            cleanupExportedCaptureFile()
        }) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
        .overlay(alignment: .bottom) {
            if let hint = copiedHint {
                Text(hint.text)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 16)
            }
        }
        .dismissMessage($copiedHint)
    }

    private func cleanupExportedCaptureFile() {
        if let url = pendingCleanupURL {
            try? FileManager.default.removeItem(at: url)
            pendingCleanupURL = nil
        }
    }

    private func exportCurrentContentToFile(
        entry: RawCaptureEntry, response: CapturedResponse?, mode: CapturedResponse.Mode?
    ) {
        let text = contentText(for: entry, response: response, mode: mode, previewRequest: false)
        guard !text.isEmpty else {
            copiedHint = TransientMessage(text: "暂无可导出的内容")
            return
        }
        let rawName = summary.model.isEmpty ? summary.clientPath : summary.model
        let safeChars = rawName.map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")) ? $0 : "-" }
        let trimmed = String(safeChars).trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(32)
        let slug = trimmed.isEmpty ? "capture" : String(trimmed)
        let stamp = LogsView.exportFilenameStamp.format(summary.createdAt)
        let filename = "gggateway-capture-\(slug)-\(stamp).txt"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            cleanupExportedCaptureFile()
            try Data(text.utf8).write(to: fileURL, options: .atomic)
            pendingCleanupURL = fileURL
            exportedCaptureItem = ExportedCaptureFile(url: fileURL)
        } catch {
            copiedHint = TransientMessage(text: "导出失败：\(error.localizedDescription)")
        }
    }

    private func roundPicker(_ rounds: [RawCaptureUpstreamRound]) -> some View {
        Picker("上游轮次", selection: Binding(
            get: { rounds.first(where: { $0.number == selectedUpstreamRound })?.number ?? rounds.first?.number ?? 1 },
            set: { selectedUpstreamRound = $0 }
        )) {
            ForEach(rounds, id: \.number) { round in
                Text("第 \(round.number) 轮").tag(round.number)
            }
        }
    }

    private func modeLabel(_ mode: CapturedResponse.Mode, fragmentCount: Int) -> String {
        switch mode {
        case .merged: return "合并结果"
        case .fragments: return "流式分片 (\(fragmentCount))"
        case .raw: return "原始报文"
        }
    }

    private func response(for entry: RawCaptureEntry) -> CapturedResponse? {
        switch selectedTab {
        case .request:
            return nil
        case .upstream:
            return CapturedResponse(
                merged: entry.upstreamMergedResponse, chunks: entry.upstreamChunks,
                raw: entry.upstreamRawResponse, rounds: entry.upstreamRounds ?? []
            )
        case .client:
            return CapturedResponse(merged: entry.clientMergedResponse, chunks: entry.clientChunks, raw: entry.clientRawResponse)
        }
    }

    private func availableRounds(response: CapturedResponse?, mode: CapturedResponse.Mode?) -> [RawCaptureUpstreamRound] {
        if selectedTab == .request, requestSource == .upstreamWire { return entry?.upstreamRounds ?? [] }
        if mode == .raw { return response?.rawRounds ?? [] }
        return []
    }

    private func fragmentsContent(_ response: CapturedResponse) -> some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(response.fragments.enumerated()), id: \.offset) { index, fragment in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("分片 \(index + 1)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("复制") {
                            UIPasteboard.general.string = fragment
                            copiedHint = TransientMessage(text: "已复制分片 \(index + 1)")
                        }
                        .font(.caption2)
                    }
                    CaptureCodeText(text: fragment, style: .caption2)
                }
                .padding(10)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(AppTheme.hairline, lineWidth: 0.5))
            }
            if response.hasTruncatedFragments {
                Text("部分分片已截断")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private func contentText(
        for entry: RawCaptureEntry, response: CapturedResponse?, mode: CapturedResponse.Mode?, previewRequest: Bool = false
    ) -> String {
        if let response, let mode { return response.text(for: mode, round: selectedUpstreamRound) }
        if selectedTab == .upstream { return "未记录上游响应" }
        if selectedTab == .client { return "未记录客户端响应" }

        func requestText(_ body: String) -> String {
            let previewBytes = 128 * 1024
            guard previewRequest, body.utf8.count > previewBytes else { return body }
            return CaptureText.decodePrefix(body.utf8.prefix(previewBytes)) + "\n\n[仅显示预览，可复制已保存的请求]"
        }

        if requestSource == .upstreamWire {
            let rounds = entry.upstreamRounds ?? []
            let round = rounds.first(where: { $0.number == selectedUpstreamRound }) ?? rounds.first
            let body = round?.wireBody ?? entry.upstreamWireBody
            return body.isEmpty ? "未保存上游请求体" : requestText(body)
        }
        var sections = ["\(entry.method) \(entry.clientPath)"]
        if !entry.clientRequestHeaders.isEmpty {
            sections.append("--- 请求头 ---\n\(entry.clientRequestHeaders)")
        }
        if !entry.clientRequestBody.isEmpty {
            sections.append("--- 请求体 ---\n\(requestText(entry.clientRequestBody))")
        }
        return sections.joined(separator: "\n\n")
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - iOS 16 Compatibility Helpers

struct CompatContentUnavailableView<Label: View, Description: View, Actions: View>: View {
    private let label: Label
    private let description: Description
    private let actions: Actions

    init(
        @ViewBuilder label: () -> Label,
        @ViewBuilder description: () -> Description = { EmptyView() },
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) {
        self.label = label()
        self.description = description()
        self.actions = actions()
    }

    var body: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView(
                label: { label },
                description: { description },
                actions: { actions }
            )
        } else {
            VStack(spacing: 12) {
                label
                    .font(.title2.weight(.semibold))
                    .foregroundColor(.primary)
                description
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                actions
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension CompatContentUnavailableView where Label == SwiftUI.Label<Text, Image>, Description == Text?, Actions == EmptyView {
    init(_ title: String, systemImage: String, description: Text? = nil) {
        self.label = SwiftUI.Label(title, systemImage: systemImage)
        self.description = description
        self.actions = EmptyView()
    }
}

extension View {
    @ViewBuilder
    func onChangeCompat<V: Equatable>(
        of value: V,
        initial: Bool = false,
        _ action: @escaping (V) -> Void
    ) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value, initial: initial) { _, newValue in
                action(newValue)
            }
        } else {
            self
                .onAppear {
                    if initial { action(value) }
                }
                .onChange(of: value, perform: action)
        }
    }

    @ViewBuilder
    func scrollContentMarginsCompat(_ edges: Edge.Set, _ length: CGFloat) -> some View {
        if #available(iOS 17.0, *) {
            self.contentMargins(edges, length, for: .scrollContent)
        } else {
            self
        }
    }

    @ViewBuilder
    func inlineLargeTitleCompat() -> some View {
        if #available(iOS 17.0, *) {
            self.toolbarTitleDisplayMode(.inlineLarge)
        } else {
            self.navigationBarTitleDisplayMode(.large)
        }
    }
}
