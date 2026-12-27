import SwiftUI
import GithubRunnerCore

struct LogsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var logStore: LogStore
    @State private var filterText = ""
    @State private var autoScroll = true

    private let bottomAnchorID = "logs-bottom-anchor"

    private var filteredLogs: [RunnerLogEntry] {
        let logs = logStore.entries
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return logs }
        return logs.filter {
            $0.message.localizedCaseInsensitiveContains(query)
            || $0.source.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        Group {
            if filteredLogs.isEmpty {
                ContentUnavailableView(
                    "No Activity Logs",
                    systemImage: "terminal",
                    description: Text("Runner lifecycle events, sandbox logs, and GitHub Actions job output will appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(filteredLogs) { entry in
                                logRow(entry)
                                Divider()
                                    .opacity(0.35)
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

    private func logRow(_ entry: RunnerLogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(entry.timestamp, format: .dateTime.hour().minute().second())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 72, alignment: .leading)

            Text(entry.source)
                .font(.caption.weight(.semibold))
                .foregroundStyle(levelColor(entry.level))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 140, alignment: .leading)

            Text(entry.message)
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 3)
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
