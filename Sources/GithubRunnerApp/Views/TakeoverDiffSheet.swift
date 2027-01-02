import SwiftUI
import GithubRunnerCore

struct TakeoverDiffSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let preview: TakeoverPreviewContext
    @State private var selectedIDs: Set<String> = []
    @State private var activeItemID: String = ""

    private var activeItem: WorkflowDiffPreviewItem? {
        preview.items.first { $0.id == activeItemID } ?? preview.items.first
    }

    private var selectedChangedItems: [WorkflowDiffPreviewItem] {
        preview.items.filter { selectedIDs.contains($0.id) && $0.patchResult.changed }
    }

    private var modeTitle: String {
        switch preview.kind {
        case .takeover:
            return preview.items.count > 1 ? "批量接管工作流" : "接管工作流：\(preview.workflow.name)"
        case .rollback:
            return preview.items.count > 1 ? "批量回滚工作流" : "回滚工作流：\(preview.workflow.name)"
        case .labelSync:
            return "同步运行器标签"
        }
    }

    private var modeIcon: String {
        switch preview.kind {
        case .takeover: return "arrow.triangle.pull"
        case .rollback: return "arrow.uturn.backward.circle"
        case .labelSync: return "tag.fill"
        }
    }

    private var modeTint: Color {
        switch preview.kind {
        case .takeover: return .indigo
        case .rollback: return .orange
        case .labelSync: return .blue
        }
    }

    private var modeDescription: String {
        switch preview.kind {
        case .takeover:
            return "此一次性 Pull Request 将为所选工作流接入“本地优先、云端自动回退”路由机制。合并后，在应用内开关本地运行器无需再修改任何 YAML 文件。"
        case .rollback:
            return "此回滚 Pull Request 将还原 GithubRunner 注入的 resolve-macos-runner 路由与 runs-on 表达式，恢复原始云端 macOS 运行器配置。若存在手工修改的作业，将保守跳过并在下方提示。"
        case .labelSync:
            let label = preview.targetRunnerLabel ?? appState.settings.runnerLabel
            return "此同步 Pull Request 将把所选工作流中的目标本地运行器标签更新为“\(label)”，保持既有云端回退与作业依赖结构不变。"
        }
    }

    private var submitButtonTitle: String {
        let count = selectedChangedItems.count
        switch preview.kind {
        case .takeover:
            return count > 1 ? "创建批量接管 PR（\(count) 个文件）" : "创建接管 PR"
        case .rollback:
            return count > 1 ? "创建批量回滚 PR（\(count) 个文件）" : "创建回滚 PR"
        case .labelSync:
            return count > 1 ? "创建标签同步 PR（\(count) 个文件）" : "创建标签同步 PR"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetHeader
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(modeDescription)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !preview.hasAnyChanges {
                        InlineBanner(
                            message: "所选工作流未检测到需要修改的作业，无需创建 Pull Request。",
                            systemImage: "info.circle.fill",
                            tint: .blue
                        )
                    }

                    if preview.items.count > 1 {
                        VStack(alignment: .leading, spacing: 8) {
                            SectionHeader("待提交的工作流文件（共 \(preview.items.count) 个）") {
                                StatusPill(
                                    title: "已勾选 \(selectedChangedItems.count) 个",
                                    tint: modeTint
                                )
                            }

                            SurfaceCard(padding: 0) {
                                VStack(spacing: 0) {
                                    ForEach(Array(preview.items.enumerated()), id: \.element.id) { index, item in
                                        if index > 0 {
                                            Divider().padding(.leading, 12)
                                        }
                                        HStack(spacing: 10) {
                                            Toggle("", isOn: Binding(
                                                get: { selectedIDs.contains(item.id) },
                                                set: { isOn in
                                                    if isOn {
                                                        selectedIDs.insert(item.id)
                                                    } else {
                                                        selectedIDs.remove(item.id)
                                                    }
                                                }
                                            ))
                                            .labelsHidden()
                                            .toggleStyle(.checkbox)
                                            .disabled(!item.patchResult.changed)

                                            Button {
                                                activeItemID = item.id
                                            } label: {
                                                HStack(spacing: 8) {
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        Text(item.workflow.name)
                                                            .font(.subheadline.weight(activeItemID == item.id ? .semibold : .regular))
                                                            .foregroundStyle(.primary)
                                                        Text(item.workflow.path)
                                                            .font(.caption2.monospaced())
                                                            .foregroundStyle(.secondary)
                                                    }
                                                    Spacer()
                                                    if !item.patchResult.skippedJobs.isEmpty {
                                                        StatusPill(
                                                            title: "跳过 \(item.patchResult.skippedJobs.count) 个",
                                                            tint: .orange
                                                        )
                                                    }
                                                    if item.patchResult.changed {
                                                        StatusPill(
                                                            title: "修改 \(item.patchResult.patchedJobNames.count) 个作业",
                                                            tint: modeTint
                                                        )
                                                    } else {
                                                        StatusPill(title: "无变更", tint: .secondary)
                                                    }
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(activeItemID == item.id ? Color.accentColor.opacity(0.08) : Color.clear)
                                    }
                                }
                            }
                        }
                    }

                    if let item = activeItem {
                        if !item.patchResult.skippedJobs.isEmpty {
                            let details = item.patchResult.skippedJobs
                                .sorted { $0.key < $1.key }
                                .map { "\($0.key)：\($0.value)" }
                            InlineBanner(
                                message: "工作流 \(item.workflow.name) 有 \(item.patchResult.skippedJobs.count) 个作业因结构被手工修改而保守跳过，请核对下方说明。",
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .orange,
                                details: details
                            )
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            SectionHeader("变更差异预览：\(item.workflow.path)") {
                                if !item.patchResult.patchedJobNames.isEmpty {
                                    StatusPill(
                                        title: "将修改 \(item.patchResult.patchedJobNames.count) 个作业",
                                        systemImage: "wand.and.stars",
                                        tint: modeTint
                                    )
                                }
                            }

                            SurfaceCard(padding: 0, fill: AppSurface.consoleBackground) {
                                ScrollView([.horizontal, .vertical]) {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(item.diffLines.indices, id: \.self) { index in
                                            let line = item.diffLines[index]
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
                                .frame(minHeight: 260, maxHeight: 380)
                            }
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
                            message: "已成功创建 Pull Request #\(pr.number)。请在 GitHub 上核对并合并该 PR。",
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
        .frame(minWidth: 760, minHeight: 580)
        .background(AppSurface.windowBackground)
        .interactiveDismissDisabled(appState.isCreatingPR)
        .onAppear {
            let changedIDs = preview.items.filter { $0.patchResult.changed }.map(\.id)
            selectedIDs = Set(changedIDs)
            activeItemID = changedIDs.first ?? preview.items.first?.id ?? ""
        }
    }

    private var sheetHeader: some View {
        HStack(spacing: 12) {
            IconBadge(
                systemImage: modeIcon,
                tint: modeTint,
                size: 38,
                iconSize: 17
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(modeTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(preview.repository.fullName) • \(preview.items.count) 个工作流文件")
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
                Button {
                    appState.openSafeGitHubURL(pr.htmlURL)
                } label: {
                    Label("在 GitHub 查看", systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
            } else {
                let totalJobs = selectedChangedItems.reduce(0) { $0 + $1.patchResult.patchedJobNames.count }
                Text(
                    totalJobs == 0
                        ? "未选择待修改的作业"
                        : "已选择 \(selectedChangedItems.count) 个文件，共涉及 \(totalJobs) 个作业"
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
                    Task { await appState.confirmTakeoverPR(selectedWorkflowIDs: selectedIDs) }
                } label: {
                    if appState.isCreatingPR {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 10)
                    } else {
                        Label(submitButtonTitle, systemImage: modeIcon)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(appState.isCreatingPR || selectedChangedItems.isEmpty)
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
