import SwiftUI
import GithubRunnerCore

struct TakeoverDiffSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let preview: TakeoverPreviewContext

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetHeader
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                Text("This one-time Pull Request adds local-first runner routing with automatic GitHub cloud fallback via `vars.LOCAL_RUNNER_ENABLED`. After merging, switching local mode ON or OFF requires zero YAML edits.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader("Unified Diff Preview") {
                        if !preview.patchResult.patchedJobNames.isEmpty {
                            StatusPill(
                                title: "\(preview.patchResult.patchedJobNames.count) job(s) patched",
                                systemImage: "wand.and.stars",
                                tint: .blue
                            )
                        }
                    }

                    SurfaceCard(padding: 0, fill: AppSurface.consoleBackground) {
                        ScrollView([.horizontal, .vertical]) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(preview.patchResult.diff.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                                    Text(line.isEmpty ? " " : line)
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 2)
                                        .background(diffLineBackground(line))
                                        .foregroundStyle(diffLineForeground(line))
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        .frame(minHeight: 300, maxHeight: 420)
                    }
                }

                if let error = appState.takeoverError {
                    InlineBanner(
                        message: error,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .red
                    )
                }

                if let pr = appState.lastCreatedPR {
                    InlineBanner(
                        message: "Pull Request #\(pr.number) created successfully. Merge it on GitHub to activate local-first routing.",
                        systemImage: "checkmark.circle.fill",
                        tint: .green
                    )
                }
            }
            .padding(20)

            Divider()

            sheetFooter
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(.bar)
        }
        .frame(minWidth: 740, minHeight: 560)
        .background(AppSurface.windowBackground)
    }

    private var sheetHeader: some View {
        HStack(spacing: 12) {
            IconBadge(
                systemImage: "arrow.triangle.pull",
                tint: .indigo,
                size: 38,
                iconSize: 17
            )

            VStack(alignment: .leading, spacing: 2) {
                Text("Take Over Workflow: \(preview.workflow.name)")
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(preview.repository.fullName) • \(preview.workflow.path)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)
        }
    }

    private var sheetFooter: some View {
        HStack(spacing: 10) {
            if let pr = appState.lastCreatedPR {
                Text("PR #\(pr.number) is ready for review.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Link(destination: pr.htmlURL) {
                    Label("Open on GitHub", systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text("Patched jobs: \(preview.patchResult.patchedJobNames.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    Task { await appState.confirmTakeoverPR() }
                } label: {
                    if appState.isCreatingPR {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 10)
                    } else {
                        Label("Create Pull Request", systemImage: "arrow.triangle.pull")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(appState.isCreatingPR || !preview.patchResult.changed)
            }
        }
    }

    private func diffLineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green.opacity(0.14)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red.opacity(0.14)
        }
        if line.hasPrefix("@@") {
            return .secondary.opacity(0.10)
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
        if line.hasPrefix("@@") || line.hasPrefix("---") || line.hasPrefix("+++") {
            return .secondary
        }
        return .primary
    }
}
