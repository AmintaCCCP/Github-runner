import SwiftUI
import GithubRunnerCore

struct TakeoverDiffSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let preview: TakeoverPreviewContext

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Take Over Workflow: \(preview.workflow.name)")
                        .font(.title3.weight(.semibold))
                    Text("\(preview.repository.fullName) • \(preview.workflow.path)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }
            }

            Text("This one-time Pull Request adds local-first runner routing with automatic GitHub cloud fallback via `vars.LOCAL_RUNNER_ENABLED`. After merging, switching local mode ON/OFF requires zero YAML changes.")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox("Unified Diff Preview") {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(preview.patchResult.diff.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(diffLineBackground(line))
                                .foregroundStyle(diffLineForeground(line))
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: 320, maxHeight: 420)
            }

            if let error = appState.takeoverError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let pr = appState.lastCreatedPR {
                HStack {
                    Label("Pull Request #\(pr.number) created!", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Link("Open on GitHub", destination: pr.htmlURL)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                HStack {
                    Text("Patched jobs: \(preview.patchResult.patchedJobNames.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { dismiss() }
                    Button {
                        Task { await appState.confirmTakeoverPR() }
                    } label: {
                        if appState.isCreatingPR {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.horizontal, 8)
                        } else {
                            Label("Create Pull Request", systemImage: "arrow.triangle.pull")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appState.isCreatingPR || !preview.patchResult.changed)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 720, minHeight: 540)
    }

    private func diffLineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green.opacity(0.14)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red.opacity(0.14)
        }
        if line.hasPrefix("@@") {
            return .blue.opacity(0.10)
        }
        return .clear
    }

    private func diffLineForeground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red
        }
        if line.hasPrefix("@@") {
            return .blue
        }
        return .primary
    }
}
