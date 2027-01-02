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

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("此一次性 Pull Request 将为工作流接入“本地优先、云端自动回退”路由机制。合并后，在应用内开关本地运行器无需再修改任何 YAML 文件。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !preview.patchResult.changed {
                        InlineBanner(
                            message: "该工作流已完成接管或未检测到需要修改的 macOS 作业，无需重复创建 Pull Request。",
                            systemImage: "info.circle.fill",
                            tint: .blue
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader("变更差异预览") {
                            if !preview.patchResult.patchedJobNames.isEmpty {
                                StatusPill(
                                    title: "将修改 \(preview.patchResult.patchedJobNames.count) 个作业",
                                    systemImage: "wand.and.stars",
                                    tint: .blue
                                )
                            }
                        }

                        SurfaceCard(padding: 0, fill: AppSurface.consoleBackground) {
                            ScrollView([.horizontal, .vertical]) {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(preview.diffLines.indices, id: \.self) { index in
                                        let line = preview.diffLines[index]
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
                            .frame(minHeight: 280, maxHeight: 400)
                        }
                    }

                    if let error = appState.takeoverError {
                        InlineBanner(
                            message: error,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .red,
                            details: appState.takeoverErrorDetails,
                            onDismiss: {
                                appState.takeoverError = nil
                                appState.takeoverErrorDetails = []
                            }
                        )
                    }

                    if let pr = appState.lastCreatedPR {
                        InlineBanner(
                            message: "已成功创建 Pull Request #\(pr.number)。请在 GitHub 上合并该 PR 以激活本地优先路由。",
                            systemImage: "checkmark.circle.fill",
                            tint: .green
                        )
                    }
                }
                .padding(20)
            }

            Divider()

            sheetFooter
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(.bar)
        }
        .frame(minWidth: 740, minHeight: 560)
        .background(AppSurface.windowBackground)
        .interactiveDismissDisabled(appState.isCreatingPR)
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
                Text("接管工作流：\(preview.workflow.name)")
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
                Text("PR #\(pr.number) 已就绪，等待合并。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Link(destination: pr.htmlURL) {
                    Label("在 GitHub 查看", systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text(
                    preview.patchResult.patchedJobNames.isEmpty
                        ? "无待修改作业"
                        : "涉及作业：\(preview.patchResult.patchedJobNames.joined(separator: "、"))"
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(appState.isCreatingPR)
                Button {
                    Task { await appState.confirmTakeoverPR() }
                } label: {
                    if appState.isCreatingPR {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 10)
                    } else {
                        Label("创建 Pull Request", systemImage: "arrow.triangle.pull")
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
