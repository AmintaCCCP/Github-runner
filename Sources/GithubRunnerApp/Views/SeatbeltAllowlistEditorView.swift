import AppKit
import SwiftUI
import GithubRunnerCore

/// Seatbelt 读写白名单可视化编辑器，支持 `NSOpenPanel` 多选目录（含隐藏目录）与高危敏感路径二次确认。
struct SeatbeltAllowlistEditorView: View {
    @EnvironmentObject private var appState: AppState
    let compact: Bool

    @State private var pendingRiskyEvaluations: [SeatbeltAllowlistEvaluation] = []
    @State private var pendingAccess: SeatbeltAllowlistAccess = .read

    init(compact: Bool = false) {
        self.compact = compact
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            allowlistGroup(
                title: "额外只读目录白名单",
                subtitle: "允许沙箱内作业额外读取的宿主机目录（例如共享证书或只读资源）。",
                access: .read,
                paths: appState.settings.extraReadPaths,
                tint: .blue
            )

            Divider()

            allowlistGroup(
                title: "额外可写目录白名单",
                subtitle: "允许沙箱内作业额外写入的宿主机目录（建议仅放行构建输出或专用缓存目录）。",
                access: .write,
                paths: appState.settings.extraWritePaths,
                tint: .orange
            )
        }
        .alert(
            "检测到敏感或受保护目录，确认仍要放行？",
            isPresented: Binding(
                get: { !pendingRiskyEvaluations.isEmpty },
                set: { if !$0 { pendingRiskyEvaluations = [] } }
            )
        ) {
            Button("取消", role: .cancel) {
                pendingRiskyEvaluations = []
            }
            Button("仍要放行", role: .destructive) {
                let paths = pendingRiskyEvaluations.map(\.normalizedPath)
                switch pendingAccess {
                case .read:
                    appState.addExtraReadPaths(paths)
                case .write:
                    appState.addExtraWritePaths(paths)
                }
                pendingRiskyEvaluations = []
            }
        } message: {
            Text(riskAlertMessage)
        }
    }

    private var riskAlertMessage: String {
        let lines = pendingRiskyEvaluations.map { eval in
            "• [\(eval.riskLevel.displayTitle)] \(eval.normalizedPath)\n  \(eval.reason)"
        }
        return "以下目录命中了 Seatbelt 敏感路径护栏（\(pendingAccess.displayTitle)）：\n\n\(lines.joined(separator: "\n\n"))\n\n放行后构建脚本将可访问上述路径，请仅在完全信任当前仓库工作流时点击“仍要放行”。"
    }

    private func allowlistGroup(
        title: String,
        subtitle: String,
        access: SeatbeltAllowlistAccess,
        paths: [String],
        tint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button {
                    pickDirectories(for: access)
                } label: {
                    Label("添加目录…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if paths.isEmpty {
                Text("尚未配置\(access.displayTitle)目录。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 2)
            } else {
                VStack(spacing: 6) {
                    ForEach(paths, id: \.self) { path in
                        let evaluation = appState.evaluateAllowlistPath(path, access: access)
                        HStack(spacing: 8) {
                            Image(systemName: evaluation.riskLevel == .highRisk ? "exclamationmark.shield.fill" : "folder")
                                .font(.caption)
                                .foregroundStyle(evaluation.riskLevel == .highRisk ? .red : (evaluation.riskLevel == .caution ? .orange : tint))
                                .accessibilityHidden(true)

                            Text(path)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            Spacer(minLength: 6)

                            if evaluation.requiresConfirmation {
                                StatusPill(
                                    title: evaluation.riskLevel.displayTitle,
                                    tint: evaluation.riskLevel == .highRisk ? .red : .orange
                                )
                            }

                            Button {
                                switch access {
                                case .read:
                                    appState.removeExtraReadPath(path)
                                case .write:
                                    appState.removeExtraWritePath(path)
                                }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("从白名单移除此目录")
                            .accessibilityLabel("移除白名单目录 \(path)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(AppSurface.windowBackground.opacity(0.65))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(AppSurface.border.opacity(0.45), lineWidth: 0.75)
                        )
                    }
                }
            }
        }
    }

    private func pickDirectories(for access: SeatbeltAllowlistAccess) {
        let panel = NSOpenPanel()
        panel.title = access == .read ? "选择额外只读放行目录" : "选择额外可写放行目录"
        panel.prompt = "选择目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK else { return }
        let selectedPaths = panel.urls.map(\.path)
        guard !selectedPaths.isEmpty else { return }

        var safePaths: [String] = []
        var riskyEvaluations: [SeatbeltAllowlistEvaluation] = []

        for path in selectedPaths {
            let evaluation = appState.evaluateAllowlistPath(path, access: access)
            if evaluation.requiresConfirmation {
                riskyEvaluations.append(evaluation)
            } else {
                safePaths.append(evaluation.normalizedPath)
            }
        }

        if !safePaths.isEmpty {
            switch access {
            case .read:
                appState.addExtraReadPaths(safePaths)
            case .write:
                appState.addExtraWritePaths(safePaths)
            }
        }

        if !riskyEvaluations.isEmpty {
            pendingAccess = access
            pendingRiskyEvaluations = riskyEvaluations
        }
    }
}
