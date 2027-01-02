import AppKit
import SwiftUI
import UniformTypeIdentifiers
import GithubRunnerCore

struct LogsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var logStore: LogStore
    @State private var filterText = ""
    @State private var isSearchPresented = false
    @State private var selectedLevel: LevelFilter = .all
    @State private var autoScroll = true
    @State private var isPinnedToBottom = true
    @State private var showClearConfirmation = false
    @State private var copiedFeedback = false
    @State private var exportedFeedback = false
    @State private var exportErrorMessage: String?
    @State private var sessionLogText = ""
    @State private var isLoadingSessionLog = false
    @State private var sessionLogIsPersistedFile = true

    @ScaledMetric(relativeTo: .caption) private var timeColumnWidth: CGFloat = 76
    @ScaledMetric(relativeTo: .caption) private var sourceColumnWidth: CGFloat = 156

    private let bottomAnchorID = "logs-bottom-anchor"

    private enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case runner = "运行器"
        case info = "信息"
        case warning = "警告"
        case error = "错误"

        var id: String { rawValue }

        func matches(_ level: LogLevel) -> Bool {
            switch self {
            case .all: return true
            case .runner: return level == .runner
            case .info: return level == .info
            case .warning: return level == .warning
            case .error: return level == .error
            }
        }
    }

    private func computeFilteredLogs() -> [RunnerLogEntry] {
        let logs = logStore.entries
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return logs.filter { entry in
            guard selectedLevel.matches(entry.level) else { return false }
            guard !query.isEmpty else { return true }
            return entry.message.localizedCaseInsensitiveContains(query)
                || entry.source.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        // 单次渲染仅计算 1 次过滤结果，避免四重 O(N) 扫描。
        let visibleLogs = computeFilteredLogs()
        let hasActiveFilter = selectedLevel != .all || !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(spacing: 0) {
            consoleFilterBar(visibleCount: visibleLogs.count, totalCount: logStore.entries.count)

            Divider()

            if let exportErrorMessage {
                InlineBanner(
                    message: exportErrorMessage,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .red,
                    onDismiss: {
                        self.exportErrorMessage = nil
                    },
                    compact: true
                )
                .padding(.horizontal, 16)
                .padding(.top, 10)
            }

            Group {
                if let selectedRunID = appState.selectedLogRunID {
                    historicalSessionLogContent(runID: selectedRunID)
                } else if logStore.entries.isEmpty {
                    ContentUnavailableView(
                        "暂无活动日志",
                        systemImage: "terminal",
                        description: Text("运行器生命周期事件、沙箱隔离日志与 GitHub Actions 作业输出将在此实时显示。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visibleLogs.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的日志", systemImage: "line.3.horizontal.decrease.circle")
                    } description: {
                        Text("当前共有 \(logStore.entries.count) 条日志，但没有符合当前筛选条件的内容。")
                    } actions: {
                        if hasActiveFilter {
                            Button("清除筛选条件") {
                                filterText = ""
                                selectedLevel = .all
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SurfaceCard(padding: 0, fill: AppSurface.consoleBackground) {
                        VStack(spacing: 0) {
                            consoleColumnHeader
                            Divider()
                            ScrollViewReader { proxy in
                                ZStack(alignment: .bottomTrailing) {
                                    ScrollView {
                                        LazyVStack(alignment: .leading, spacing: 0) {
                                            ForEach(visibleLogs) { entry in
                                                logRow(entry)
                                                Divider()
                                                    .opacity(0.28)
                                            }
                                            Color.clear
                                                .frame(height: 1)
                                                .id(bottomAnchorID)
                                                .onAppear {
                                                    isPinnedToBottom = true
                                                }
                                                .onDisappear {
                                                    isPinnedToBottom = false
                                                }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                    }
                                    .transaction { $0.animation = nil }
                                    .onAppear {
                                        if autoScroll {
                                            isPinnedToBottom = true
                                            scrollToBottomWithoutAnimation(using: proxy)
                                        }
                                    }
                                    .onChange(of: visibleLogs.last?.id) { _, newID in
                                        guard autoScroll, isPinnedToBottom, newID != nil else { return }
                                        scrollToBottomWithoutAnimation(using: proxy)
                                    }
                                    .onChange(of: autoScroll) { _, isEnabled in
                                        guard isEnabled else { return }
                                        isPinnedToBottom = true
                                        scrollToBottomWithoutAnimation(using: proxy)
                                    }

                                    if !isPinnedToBottom {
                                        Button {
                                            isPinnedToBottom = true
                                            scrollToBottomWithoutAnimation(using: proxy)
                                        } label: {
                                            Label("跳至最新", systemImage: "arrow.down.to.line")
                                                .font(.caption.weight(.medium))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .padding(12)
                                        .accessibilityLabel("滚动到最新日志")
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(AppSurface.windowBackground)
        .transaction { $0.animation = nil }
        .navigationTitle(appState.selectedLogRunID == nil ? "活动日志" : "历史会话日志")
        .searchable(text: $filterText, isPresented: $isSearchPresented, prompt: "搜索日志来源或内容…（⌘F）")
        .toolbar {
            ToolbarItem {
                Toggle("自动滚底", isOn: $autoScroll)
                    .toggleStyle(.checkbox)
                    .disabled(appState.selectedLogRunID != nil)
            }
            ToolbarItem {
                Button {
                    if appState.selectedLogRunID != nil {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(sessionLogText, forType: .string)
                        copiedFeedback = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedFeedback = false
                        }
                    } else {
                        copyLogsToPasteboard(visibleLogs)
                    }
                } label: {
                    Label(copiedFeedback ? "已复制" : "复制日志", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                }
                .disabled(appState.selectedLogRunID == nil ? visibleLogs.isEmpty : sessionLogText.isEmpty)
                .help("复制当前显示的全部日志行")
            }
            ToolbarItem {
                Button {
                    if let runID = appState.selectedLogRunID {
                        exportRawTextToFile(sessionLogText, defaultFilename: "\(runID).log")
                    } else {
                        exportLogsToFile(visibleLogs)
                    }
                } label: {
                    Label(exportedFeedback ? "已导出" : "导出日志", systemImage: exportedFeedback ? "checkmark" : "square.and.arrow.up")
                }
                .disabled(appState.selectedLogRunID == nil ? visibleLogs.isEmpty : sessionLogText.isEmpty)
                .help("将当前显示的日志导出为 .log 文件")
            }
            ToolbarItem {
                Button(role: .destructive) {
                    showClearConfirmation = true
                } label: {
                    Label("清空日志", systemImage: "trash")
                }
                .disabled(logStore.entries.isEmpty || appState.selectedLogRunID != nil)
                .help("清空活动日志（⌘K）")
            }
        }
        .alert("确认清空活动日志？", isPresented: $showClearConfirmation) {
            Button("取消", role: .cancel) {}
            Button("清空日志", role: .destructive) {
                Task { await logStore.requestClear() }
            }
        } message: {
            Text("将清空当前共 \(logStore.entries.count) 条运行器与作业活动日志，此操作不可撤销。")
        }
        .onAppear {
            consumePendingFilter()
            if let runID = appState.selectedLogRunID {
                loadHistoricalSessionLog(runID: runID)
            }
        }
        .onChange(of: logStore.pendingFilter) { _, _ in
            consumePendingFilter()
        }
        .onChange(of: appState.selectedLogRunID) { _, newRunID in
            if let newRunID {
                loadHistoricalSessionLog(runID: newRunID)
            } else {
                sessionLogText = ""
                sessionLogIsPersistedFile = true
            }
        }
        .onChange(of: appState.searchFocusRequestCount) { _, _ in
            if appState.selectedSection == .logs {
                isSearchPresented = true
            }
        }
        .onChange(of: appState.clearLogsRequestCount) { _, _ in
            if appState.selectedSection == .logs && !logStore.entries.isEmpty && appState.selectedLogRunID == nil {
                showClearConfirmation = true
            }
        }
    }

    private func consumePendingFilter() {
        guard let pending = logStore.pendingFilter else { return }
        filterText = pending
        logStore.pendingFilter = nil
    }

    private func consoleFilterBar(visibleCount: Int, totalCount: Int) -> some View {
        HStack(spacing: 12) {
            Picker("日志来源", selection: Binding(
                get: { appState.selectedLogRunID ?? "" },
                set: { newValue in
                    appState.selectedLogRunID = newValue.isEmpty ? nil : newValue
                }
            )) {
                Text("实时全局日志").tag("")
                ForEach(appState.coordinatorSnapshot.completedJobs.prefix(20)) { record in
                    Text("\(record.repositoryFullName) • \(record.runID)").tag(record.runID)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 230)

            if appState.selectedLogRunID == nil {
                Picker("日志级别", selection: $selectedLevel) {
                    ForEach(LevelFilter.allCases) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("按日志级别筛选")
                .frame(maxWidth: 300)

                Toggle("仅看错误日志", isOn: Binding(
                    get: { selectedLevel == .error },
                    set: { onlyError in
                        selectedLevel = onlyError ? .error : .all
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)
            } else {
                Button("返回实时日志") {
                    appState.selectedLogRunID = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Spacer(minLength: 8)

            if appState.selectedLogRunID == nil {
                if !isPinnedToBottom && autoScroll && visibleCount > 0 {
                    Text("已暂停自动滚底")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                Text(visibleCount == totalCount ? "共 \(visibleCount) 行" : "显示 \(visibleCount) / \(totalCount) 行")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(minWidth: 88, alignment: .trailing)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private func historicalSessionLogContent(runID: String) -> some View {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLines = sessionLogText.isEmpty ? [] : sessionLogText.components(separatedBy: .newlines)
        let filteredLines = query.isEmpty
            ? rawLines
            : rawLines.filter { $0.localizedCaseInsensitiveContains(query) }

        VStack(alignment: .leading, spacing: 10) {
            if !sessionLogIsPersistedFile {
                InlineBanner(
                    message: "该会话（\(runID)）的落盘日志文件已被轮转清理，当前展示内存残留缓冲内容（可能不完整）。",
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange,
                    compact: true
                )
            }

            if isLoadingSessionLog {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在从磁盘加载会话日志…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredLines.isEmpty {
                ContentUnavailableView(
                    sessionLogText.isEmpty ? "该会话暂无可用日志" : "没有匹配的日志行",
                    systemImage: "doc.text",
                    description: Text(
                        sessionLogText.isEmpty
                            ? "日志文件可能已被轮转或尚未写入内容。"
                            : "请调整搜索关键词查看完整会话日志。"
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SurfaceCard(padding: 0, fill: AppSurface.consoleBackground) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(filteredLines.enumerated()), id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(12)
                    }
                }
            }
        }
        .padding(16)
    }

    private func loadHistoricalSessionLog(runID: String) {
        isLoadingSessionLog = true
        Task {
            let loaded = await appState.loadSessionLogs(forRunID: runID)
            guard appState.selectedLogRunID == runID else { return }
            sessionLogText = loaded.text
            sessionLogIsPersistedFile = loaded.isPersistedFile
            isLoadingSessionLog = false
        }
    }

    private func exportRawTextToFile(_ text: String, defaultFilename: String) {
        exportErrorMessage = nil
        let panel = NSSavePanel()
        panel.title = "导出会话日志"
        panel.nameFieldStringValue = defaultFilename
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                exportedFeedback = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    exportedFeedback = false
                }
            } catch {
                exportErrorMessage = "导出日志到 \(url.lastPathComponent) 失败：\(error.localizedDescription)"
            }
        }
    }

    private var consoleColumnHeader: some View {
        HStack(spacing: 10) {
            Text("时间")
                .frame(width: timeColumnWidth, alignment: .leading)
            Text("来源与级别")
                .frame(width: sourceColumnWidth, alignment: .leading)
            Text("内容")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AppSurface.cardFill)
    }

    private func logRow(_ entry: RunnerLogEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(entry.timestamp, format: .dateTime.hour().minute().second())
                .font(.system(.caption, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: timeColumnWidth, alignment: .leading)

            HStack(spacing: 5) {
                Text(levelBadgeText(entry.level))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(levelColor(entry.level))
                    .fixedSize()
                Text(entry.source)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(levelColor(entry.level))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: sourceColumnWidth, alignment: .leading)
            .help("\(levelLabel(entry.level)) • \(entry.source)")

            Text(entry.message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(entry.level == .error ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(levelLabel(entry.level))，来源 \(entry.source)：\(entry.message)")
    }

    private func copyLogsToPasteboard(_ entries: [RunnerLogEntry]) {
        let formatted = SemanticCopy.formatLogsForExport(entries)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formatted, forType: .string)
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copiedFeedback = false
        }
    }

    private func exportLogsToFile(_ entries: [RunnerLogEntry]) {
        exportErrorMessage = nil
        let formatted = SemanticCopy.formatLogsForExport(entries)
        let panel = NSSavePanel()
        panel.title = "导出活动日志"
        panel.nameFieldStringValue = "github-runner-logs.log"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try formatted.write(to: url, atomically: true, encoding: .utf8)
                exportedFeedback = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    exportedFeedback = false
                }
            } catch {
                exportErrorMessage = "导出日志到 \(url.lastPathComponent) 失败：\(error.localizedDescription)"
            }
        }
    }

    private func levelBadgeText(_ level: LogLevel) -> String {
        switch level {
        case .info: return "[信息]"
        case .warning: return "[警告]"
        case .error: return "[错误]"
        case .runner: return "[运行]"
        }
    }

    private func levelLabel(_ level: LogLevel) -> String {
        switch level {
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        case .runner: return "运行器"
        }
    }

    private func scrollToBottomWithoutAnimation(using proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(bottomAnchorID, anchor: .bottom)
        }
    }

    private func levelColor(_ level: LogLevel) -> Color {
        switch level {
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        case .runner: return .green
        }
    }
}
