import SwiftUI
import GithubRunnerCore

struct LogsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var logStore: LogStore
    @State private var filterText = ""
    @State private var selectedLevel: LevelFilter = .all
    @State private var autoScroll = true

    private let bottomAnchorID = "logs-bottom-anchor"

    private enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case runner = "Runner"
        case info = "Info"
        case warning = "Warning"
        case error = "Error"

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

    private var filteredLogs: [RunnerLogEntry] {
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
        VStack(spacing: 0) {
            consoleFilterBar

            Divider()

            Group {
                if filteredLogs.isEmpty {
                    ContentUnavailableView(
                        "No Activity Logs",
                        systemImage: "terminal",
                        description: Text("Runner lifecycle events, sandbox logs, and GitHub Actions job output will appear here.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SurfaceCard(padding: 0, fill: AppSurface.consoleBackground) {
                        VStack(spacing: 0) {
                            consoleColumnHeader
                            Divider()
                            ScrollViewReader { proxy in
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(filteredLogs) { entry in
                                            logRow(entry)
                                            Divider()
                                                .opacity(0.28)
                                        }
                                        Color.clear
                                            .frame(height: 1)
                                            .id(bottomAnchorID)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                }
                                .transaction { $0.animation = nil }
                                .onAppear {
                                    scrollToBottomWithoutAnimation(using: proxy)
                                }
                                .onChange(of: filteredLogs.last?.id) { _, newID in
                                    guard autoScroll, newID != nil else { return }
                                    scrollToBottomWithoutAnimation(using: proxy)
                                }
                                .onChange(of: autoScroll) { _, isEnabled in
                                    guard isEnabled else { return }
                                    scrollToBottomWithoutAnimation(using: proxy)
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
        .navigationTitle("Activity & Logs")
        .searchable(text: $filterText, prompt: "Filter logs...")
        .toolbar {
            ToolbarItem {
                Toggle("Auto-scroll", isOn: $autoScroll)
                    .toggleStyle(.checkbox)
            }
            ToolbarItem {
                Button {
                    Task { await appState.clearLogs() }
                } label: {
                    Label("Clear Logs", systemImage: "trash")
                }
                .disabled(logStore.entries.isEmpty)
            }
        }
    }

    private var consoleFilterBar: some View {
        HStack(spacing: 12) {
            Picker("Level", selection: $selectedLevel) {
                ForEach(LevelFilter.allCases) { level in
                    Text(level.rawValue).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 340)

            Spacer(minLength: 8)

            Text("\(filteredLogs.count) lines")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(minWidth: 68, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var consoleColumnHeader: some View {
        HStack(spacing: 10) {
            Text("TIME")
                .frame(width: 72, alignment: .leading)
            Text("SOURCE")
                .frame(width: 148, alignment: .leading)
            Text("MESSAGE")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption2.weight(.semibold).monospaced())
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
                .frame(width: 72, alignment: .leading)

            HStack(spacing: 6) {
                Circle()
                    .fill(levelColor(entry.level))
                    .frame(width: 6, height: 6)
                Text(entry.source)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(levelColor(entry.level))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: 148, alignment: .leading)

            Text(entry.message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(entry.level == .error ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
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
