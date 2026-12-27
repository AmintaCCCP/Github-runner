import SwiftUI
import GithubRunnerCore

struct LogsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var filterText = ""

    private var filteredLogs: [RunnerLogEntry] {
        let logs = appState.coordinatorSnapshot.logs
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
            } else {
                List(filteredLogs.reversed()) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Text(entry.timestamp, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(entry.source)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(levelColor(entry.level))
                            .frame(width: 140, alignment: .leading)
                            .lineLimit(1)
                        Text(entry.message)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Activity & Logs")
        .searchable(text: $filterText, prompt: "Filter logs...")
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await appState.clearLogs() }
                } label: {
                    Label("Clear Logs", systemImage: "trash")
                }
                .disabled(appState.coordinatorSnapshot.logs.isEmpty)
            }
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
