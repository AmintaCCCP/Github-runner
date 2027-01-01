import AppKit
import SwiftUI
import GithubRunnerCore

struct StorageSandboxView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openSettings) private var openSettings
    @State private var showSeatbeltPreview = false

    private let breakdownColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                storageOverviewCard

                if let cleanup = appState.lastCleanupResult {
                    cleanupResultBanner(cleanup)
                }

                sandboxesListSection

                finderAutomationCard

                sandboxPolicySummaryCard
            }
            .padding(24)
        }
        .background(AppSurface.windowBackground)
        .transaction { $0.animation = nil }
        .navigationTitle("存储与沙箱")
        .toolbar {
            ToolbarItem {
                Button {
                    appState.refreshStorage()
                    appState.refreshFinderAutomationStatus()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
            ToolbarItem {
                Button {
                    appState.runSafeCleanup(clearLogs: false)
                } label: {
                    if appState.isCleaningStorage {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("清理中…")
                        }
                    } else {
                        Label("清理可回收空间", systemImage: "trash")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.isCleaningStorage || appState.storageBreakdown.reclaimableSandboxesBytes == 0)
            }
        }
        .onAppear {
            appState.refreshStorage()
            appState.refreshFinderAutomationStatus()
        }
    }

    @ViewBuilder
    private func cleanupResultBanner(_ cleanup: CleanupResult) -> some View {
        let formattedReclaimed = StorageManager.formatBytes(cleanup.reclaimedBytes)
        let removedCount = cleanup.removedSandboxIDs.count
        let errorCount = cleanup.errors.count

        if cleanup.errors.isEmpty {
            InlineBanner(
                message: "已释放 \(formattedReclaimed)（清理 \(removedCount) 个沙箱），活跃任务未受影响（跳过 \(cleanup.skippedActiveSandboxIDs.count) 个）。",
                systemImage: "sparkles",
                tint: .green,
                onDismiss: {
                    appState.lastCleanupResult = nil
                }
            )
        } else if removedCount > 0 || cleanup.reclaimedBytes > 0 {
            InlineBanner(
                message: "已释放 \(formattedReclaimed)（清理 \(removedCount) 个沙箱），但有 \(errorCount) 项删除失败。活跃任务未受影响。",
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                actionTitle: "重试清理",
                actionDisabled: appState.isCleaningStorage,
                onAction: {
                    appState.runSafeCleanup(clearLogs: false)
                },
                details: cleanup.errors,
                detailsExpandedByDefault: true,
                onDismiss: {
                    appState.lastCleanupResult = nil
                }
            )
        } else {
            InlineBanner(
                message: "清理失败：共有 \(errorCount) 项未能删除。请检查是否有进程正在占用相关文件后重试。",
                systemImage: "xmark.octagon.fill",
                tint: .red,
                actionTitle: "重试清理",
                actionDisabled: appState.isCleaningStorage,
                onAction: {
                    appState.runSafeCleanup(clearLogs: false)
                },
                details: cleanup.errors,
                detailsExpandedByDefault: true,
                onDismiss: {
                    appState.lastCleanupResult = nil
                }
            )
        }
    }

    private var storageOverviewCard: some View {
        let breakdown = appState.storageBreakdown
        let total = max(breakdown.totalBytes, 1)

        return SurfaceCard(padding: 18) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本地运行器磁盘占用")
                            .font(.headline)
                        Text("包含缓存的运行器组件、独立临时沙箱与诊断日志。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(appState.storageBasePath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Text(StorageManager.formatBytes(breakdown.totalBytes))
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                }

                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let segments: [(Int64, Color)] = [
                        (breakdown.runnerBinariesBytes, .blue),
                        (breakdown.activeSandboxesBytes, .green),
                        (breakdown.reclaimableSandboxesBytes, .orange),
                        (breakdown.logsBytes, .purple)
                    ]

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.35))

                        if breakdown.totalBytes > 0 {
                            HStack(spacing: 2) {
                                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                                    if segment.0 > 0 {
                                        let segWidth = max(width * (Double(segment.0) / Double(total)), 6)
                                        Rectangle()
                                            .fill(segment.1)
                                            .frame(width: segWidth)
                                    }
                                }
                            }
                            .clipShape(Capsule())
                        }
                    }
                }
                .frame(height: 12)

                LazyVGrid(columns: breakdownColumns, spacing: 10) {
                    categoryBreakdownTile(
                        title: "运行器组件",
                        subtitle: "已缓存的发行包",
                        bytes: breakdown.runnerBinariesBytes,
                        tint: .blue
                    )
                    categoryBreakdownTile(
                        title: "活跃沙箱",
                        subtitle: "构建运行期间受保护",
                        bytes: breakdown.activeSandboxesBytes,
                        tint: .green
                    )
                    categoryBreakdownTile(
                        title: "可回收沙箱",
                        subtitle: "随时可安全清理",
                        bytes: breakdown.reclaimableSandboxesBytes,
                        tint: .orange
                    )
                    categoryBreakdownTile(
                        title: "活动日志",
                        subtitle: "运行诊断记录",
                        bytes: breakdown.logsBytes,
                        tint: .purple
                    )
                }

                if breakdown.reclaimableSandboxesBytes > 0 {
                    Divider()
                    Text("当前有 \(StorageManager.formatBytes(breakdown.reclaimableSandboxesBytes)) 空间可安全回收，清理过程不会中断正在执行的本地作业。可点击右上角“清理可回收空间”执行。")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func categoryBreakdownTile(title: String, subtitle: String, bytes: Int64, tint: Color) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(tint)
                .frame(width: 4, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Text(StorageManager.formatBytes(bytes))
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(AppSurface.windowBackground.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AppSurface.border.opacity(0.45), lineWidth: 0.75)
        )
    }

    private var sandboxesListSection: some View {
        let sandboxes = appState.storageBreakdown.sandboxes

        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "单次任务独立沙箱",
                subtitle: "包含工作目录、临时文件、构建缓存与 DerivedData。"
            ) {
                if !sandboxes.isEmpty {
                    StatusPill(
                        title: "磁盘中 \(sandboxes.count) 个",
                        tint: .secondary
                    )
                }
            }

            SurfaceCard(padding: sandboxes.isEmpty ? 20 : 0) {
                if sandboxes.isEmpty {
                    ContentUnavailableView(
                        "磁盘中暂无沙箱目录",
                        systemImage: "checkmark.seal",
                        description: Text("所有临时运行目录均已清理干净。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 140)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(sandboxes.enumerated()), id: \.element.id) { index, sandbox in
                            if index > 0 {
                                Divider()
                                    .padding(.leading, 48)
                            }
                            HStack(spacing: 12) {
                                IconBadge(
                                    systemImage: sandbox.isActive ? "lock.fill" : "folder.fill",
                                    tint: sandbox.isActive ? .green : .orange,
                                    size: 28,
                                    iconSize: 12
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sandbox.runID)
                                        .font(.callout.monospaced().weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(sandbox.url.path)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: 8)

                                StatusPill(
                                    title: sandbox.isActive ? "受保护" : "可回收",
                                    showDot: sandbox.isActive,
                                    tint: sandbox.isActive ? .green : .orange
                                )

                                Text(StorageManager.formatBytes(sandbox.sizeBytes))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .frame(minWidth: 76, alignment: .trailing)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                }
            }
        }
    }

    private var finderAutomationCard: some View {
        let status = appState.finderAutomationStatus

        return SurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "applescript")
                        .foregroundStyle(status.tint)
                    Text("访达自动化权限（磁盘镜像打包）")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        title: status.label,
                        showDot: status.isGranted,
                        tint: status.tint
                    )
                }

                Text(status.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let diagnostic = status.diagnosticDetail {
                    Text(diagnostic)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }

                FinderAutomationActionButtons(
                    status: status,
                    isRequesting: appState.isRequestingFinderAutomation,
                    controlSize: .small,
                    hideWhenGranted: true,
                    onRequestPermission: {
                        appState.requestFinderAutomationPermission()
                    },
                    onOpenSettings: {
                        appState.openAutomationPrivacySettings()
                    }
                )
            }
        }
    }

    private var sandboxPolicySummaryCard: some View {
        SurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(appState.settings.useSandboxExec ? .blue : .secondary)
                    Text("隔离保护与清理策略")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        title: appState.settings.useSandboxExec ? "写入保护已开启" : "写入保护已关闭",
                        tint: appState.settings.useSandboxExec ? .blue : .secondary
                    )
                    StatusPill(
                        title: appState.settings.autoCleanupAfterJob ? "作业后自动清理" : "手动清理",
                        tint: appState.settings.autoCleanupAfterJob ? .green : .secondary
                    )
                    Button("管理设置") {
                        openSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Text(SemanticCopy.sandboxSummaryDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(SemanticCopy.sandboxBoundaryHonestNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                DisclosureGroup(isExpanded: $showSeatbeltPreview) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top) {
                            Text(SemanticCopy.sandboxTechnicalNote)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(appState.sampleSeatbeltProfile, forType: .string)
                            } label: {
                                Label("复制策略", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        ScrollView {
                            Text(appState.sampleSeatbeltProfile)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .textSelection(.enabled)
                        }
                        .frame(height: 210)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(AppSurface.consoleBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(AppSurface.border.opacity(0.6), lineWidth: 1)
                        )
                    }
                    .padding(.top, 10)
                } label: {
                    Text(SemanticCopy.sandboxTechnicalDisclosureTitle)
                        .font(.subheadline.weight(.medium))
                }
            }
        }
    }
}
