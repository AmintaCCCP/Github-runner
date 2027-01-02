import AppKit
import SwiftUI
import GithubRunnerCore

struct StorageSandboxView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openSettings) private var openSettings
    @State private var showSeatbeltPreview = false
    @State private var showFinderTechnicalDetails = false
    @State private var clearLogsWhenCleaning = false
    @State private var sandboxPendingDeletion: SandboxDirectoryInfo?
    @State private var copiedPolicyFeedback = false

    private let breakdownColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                storageOverviewCard

                if let cleanup = appState.lastCleanupResult {
                    CleanupResultBanner(
                        cleanup: cleanup,
                        isCleaning: appState.isCleaningStorage,
                        detailsExpandedByDefault: false,
                        onRetry: {
                            appState.runSafeCleanup(clearLogs: clearLogsWhenCleaning)
                        },
                        onDismiss: {
                            appState.lastCleanupResult = nil
                        }
                    )
                }

                persistentCacheCard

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
                    appState.runSafeCleanup(clearLogs: clearLogsWhenCleaning)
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
                .disabled(
                    appState.isCleaningStorage ||
                    (appState.storageBreakdown.reclaimableSandboxesBytes == 0 && !(clearLogsWhenCleaning && appState.storageBreakdown.logsBytes > 0))
                )
            }
        }
        .onAppear {
            appState.refreshStorage()
            appState.refreshFinderAutomationStatus()
        }
        .alert("确认删除此沙箱目录？", isPresented: Binding(
            get: { sandboxPendingDeletion != nil },
            set: { if !$0 { sandboxPendingDeletion = nil } }
        )) {
            Button("取消", role: .cancel) {
                sandboxPendingDeletion = nil
            }
            Button("删除沙箱", role: .destructive) {
                if let target = sandboxPendingDeletion {
                    appState.removeSandbox(runID: target.runID)
                }
                sandboxPendingDeletion = nil
            }
        } message: {
            if let target = sandboxPendingDeletion {
                Text("将永久删除非活跃沙箱“\(target.runID)”（占用 \(StorageManager.formatBytes(target.sizeBytes))），此操作不可撤销。")
            }
        }
    }

    private var storageOverviewCard: some View {
        let breakdown = appState.storageBreakdown
        let total = max(breakdown.totalBytes, 1)
        let isLowVolumeSpace = (breakdown.volumeAvailableBytes ?? Int64.max) < StorageManager.defaultMinFreeDiskSpaceBytes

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
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(StorageManager.formatBytes(breakdown.totalBytes))
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                        if appState.isExternalVolumeOffline {
                            Text("目标卷未挂载")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.red)
                        } else if let available = breakdown.volumeAvailableBytes {
                            Text("卷剩余 \(StorageManager.formatBytes(available))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(isLowVolumeSpace ? Color.red : Color.secondary)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        pickCustomStorageRoot()
                    } label: {
                        Label("更改存储位置…", systemImage: "externaldrive.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.coordinatorSnapshot.activeSessions.isEmpty)

                    if appState.isUsingCustomStorageRoot {
                        Button("恢复默认本地路径") {
                            Task { await appState.resetStorageRootToDefault() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.coordinatorSnapshot.activeSessions.isEmpty)
                    }

                    Button {
                        appState.recheckStorageVolumeStatus()
                    } label: {
                        Label("重新检测卷状态", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()
                }

                if appState.isExternalVolumeOffline {
                    InlineBanner(
                        message: "当前配置的外置磁盘卷未挂载或已离线。为防止误写入系统盘根目录，已自动阻断新作业启动与存储写入。",
                        systemImage: "externaldrive.badge.xmark",
                        tint: .red,
                        actionTitle: "恢复默认本地路径",
                        onAction: {
                            Task { await appState.resetStorageRootToDefault() }
                        },
                        compact: true
                    )
                } else if isLowVolumeSpace, let available = breakdown.volumeAvailableBytes {
                    InlineBanner(
                        message: "当前磁盘卷可用空间仅剩 \(StorageManager.formatBytes(available))（低于 5 GB 安全阈值），建议立即清理非活跃沙箱，否则新建作业可能启动失败。",
                        systemImage: "externaldrive.badge.exclamationmark",
                        tint: .red,
                        compact: true
                    )
                }

                if let switchError = appState.storageSwitchError {
                    InlineBanner(
                        message: switchError,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .orange,
                        onDismiss: {
                            appState.storageSwitchError = nil
                        },
                        compact: true
                    )
                }

                GeometryReader { geo in
                    let nonZeroSegments: [(Int64, Color)] = [
                        (breakdown.runnerBinariesBytes, .blue),
                        (breakdown.activeSandboxesBytes, .green),
                        (breakdown.reclaimableSandboxesBytes, .orange),
                        (breakdown.persistentCacheBytes, .teal),
                        (breakdown.logsBytes, .purple)
                    ].filter { $0.0 > 0 }
                    let spacingTotal = CGFloat(max(0, nonZeroSegments.count - 1)) * 2
                    let usableWidth = max(geo.size.width - spacingTotal, 1)

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.35))

                        if breakdown.totalBytes > 0 && !nonZeroSegments.isEmpty {
                            let rawWidths = nonZeroSegments.map { max(usableWidth * (Double($0.0) / Double(total)), 6) }
                            let rawSum = rawWidths.reduce(0, +)
                            let scale = rawSum > usableWidth ? usableWidth / rawSum : 1.0

                            HStack(spacing: 2) {
                                ForEach(Array(nonZeroSegments.enumerated()), id: \.offset) { idx, segment in
                                    Rectangle()
                                        .fill(segment.1)
                                        .frame(width: rawWidths[idx] * scale)
                                }
                            }
                            .clipShape(Capsule())
                        }
                    }
                }
                .frame(height: 12)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(AccessibilityCopyFormatter.storageDistributionSummary(breakdown: breakdown))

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
                        title: "持久化缓存",
                        subtitle: "跨作业复用的依赖与工具",
                        bytes: breakdown.persistentCacheBytes,
                        tint: .teal
                    )
                    categoryBreakdownTile(
                        title: "活动日志",
                        subtitle: "运行诊断记录",
                        bytes: breakdown.logsBytes,
                        tint: .purple
                    )
                }

                Divider()
                HStack {
                    Toggle("清理时一并移除非活跃日志文件", isOn: $clearLogsWhenCleaning)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Spacer()
                    if breakdown.reclaimableSandboxesBytes > 0 {
                        Text("可安全回收 \(StorageManager.formatBytes(breakdown.reclaimableSandboxesBytes))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func categoryBreakdownTile(title: String, subtitle: String, bytes: Int64, tint: Color) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(tint)
                .frame(width: 4, height: 30)
                .accessibilityHidden(true)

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
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(subtitle)")
        .accessibilityValue(
            AccessibilityCopyFormatter.storageCategoryAccessibilityValue(
                title: title,
                bytes: bytes,
                totalBytes: appState.storageBreakdown.totalBytes
            )
        )
    }

    private var persistentCacheCard: some View {
        let breakdown = appState.storageBreakdown
        let usageByCategory = Dictionary(
            uniqueKeysWithValues: breakdown.persistentCacheCategories.map { ($0.category, $0) }
        )

        return SurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "archivebox.fill")
                        .foregroundStyle(.teal)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("托管型持久化构建与工具缓存")
                            .font(.headline)
                        Text("在单次作业沙箱之外独立治理，跨作业复用依赖与工具缓存，按独立配额与保留天数自动 LRU 回收。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    StatusPill(
                        title: "\(StorageManager.formatBytes(breakdown.persistentCacheBytes)) / \(Int(appState.settings.persistentCache.maxCacheBudgetGB)) GB",
                        tint: .teal
                    )
                }

                Toggle("启用持久化构建与工具缓存", isOn: $appState.settings.persistentCache.isEnabled)
                    .font(.callout)

                if let result = appState.lastPersistentCacheCleanupResult {
                    let message: String = {
                        var parts = ["已回收持久化缓存 \(StorageManager.formatBytes(result.reclaimedBytes))"]
                        if !result.skippedActivePaths.isEmpty {
                            parts.append("跳过 \(result.skippedActivePaths.count) 个活跃作业正在使用的缓存目录")
                        }
                        if !result.errors.isEmpty {
                            parts.append("出现 \(result.errors.count) 项清理异常")
                        }
                        return parts.joined(separator: "；") + "。"
                    }()
                    InlineBanner(
                        message: message,
                        systemImage: result.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: result.errors.isEmpty ? .teal : .orange,
                        details: result.errors,
                        onDismiss: {
                            appState.lastPersistentCacheCleanupResult = nil
                        },
                        compact: true
                    )
                }

                VStack(spacing: 6) {
                    ForEach(PersistentCacheCategory.allCases) { category in
                        let usage = usageByCategory[category]
                        let sizeBytes = usage?.sizeBytes ?? 0
                        let isInUse = usage?.isInUse ?? false

                        HStack(spacing: 10) {
                            Toggle(isOn: Binding(
                                get: { appState.settings.persistentCache.enabledCategories.contains(category) },
                                set: { enabled in
                                    appState.settings.persistentCache.setCategory(category, enabled: enabled)
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(category.displayName)
                                        .font(.callout.weight(.medium))
                                    Text(category.summaryDescription)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(!appState.settings.persistentCache.isEnabled)

                            Spacer(minLength: 8)

                            if isInUse {
                                StatusPill(title: "使用中", showDot: true, tint: .green)
                            }

                            Text(StorageManager.formatBytes(sizeBytes))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 68, alignment: .trailing)

                            Button {
                                appState.clearPersistentCache(categories: [category])
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(sizeBytes > 0 && !isInUse ? Color.red : Color.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("清理“\(category.displayName)”缓存")
                            .accessibilityLabel("清理 \(category.displayName)")
                            .disabled(appState.isCleaningPersistentCache || isInUse || sizeBytes == 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(AppSurface.windowBackground.opacity(0.65))
                        )
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    Text("独立配额 \(Int(appState.settings.persistentCache.maxCacheBudgetGB)) GB • 保留 \(appState.settings.persistentCache.retentionDays) 天")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("按配额回收旧缓存") {
                        appState.reclaimPersistentCacheNow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isCleaningPersistentCache || breakdown.persistentCacheBytes == 0)

                    Button("清空全部缓存", role: .destructive) {
                        appState.clearPersistentCache()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isCleaningPersistentCache || breakdown.persistentCacheBytes == 0)
                }
            }
        }
    }

    private func pickCustomStorageRoot() {
        let panel = NSOpenPanel()
        panel.title = "选择统一本地存储根目录"
        panel.prompt = "设为存储根目录"
        panel.message = "路径不可包含空格或换行符，且不可选择系统目录或敏感凭据目录。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            _ = await appState.switchStorageRoot(to: url.path)
        }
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
                    LazyVStack(spacing: 0) {
                        ForEach(sandboxes) { sandbox in
                            if sandbox.id != sandboxes.first?.id {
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
                                    HStack(spacing: 6) {
                                        Text(sandbox.runID)
                                            .font(.callout.monospaced().weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if let modifiedAt = sandbox.modifiedAt {
                                            Text("•")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                            Text(modifiedAt, style: .relative)
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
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
                                    .frame(minWidth: 72, alignment: .trailing)

                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([sandbox.url])
                                } label: {
                                    Image(systemName: "folder")
                                }
                                .buttonStyle(.borderless)
                                .help("在访达中显示沙箱目录")
                                .accessibilityLabel("在访达中显示 \(sandbox.runID)")

                                if !sandbox.isActive {
                                    Button(role: .destructive) {
                                        sandboxPendingDeletion = sandbox
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(.red)
                                    }
                                    .buttonStyle(.borderless)
                                    .help("删除此非活跃沙箱")
                                    .accessibilityLabel("删除沙箱 \(sandbox.runID)")
                                    .disabled(appState.isCleaningStorage)
                                }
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
                        .accessibilityHidden(true)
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
                    DisclosureGroup("技术详情", isExpanded: $showFinderTechnicalDetails) {
                        Text(diagnostic)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    .font(.caption)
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield")
                            .foregroundStyle(appState.settings.useSandboxExec ? .blue : .secondary)
                            .accessibilityHidden(true)
                        Text("隔离保护与清理策略")
                            .font(.headline)
                        Spacer()
                        Button("管理设置") {
                            openSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        StatusPill(
                            title: appState.settings.useSandboxExec ? "写入保护已开启" : "写入保护已关闭",
                            tint: appState.settings.useSandboxExec ? .blue : .secondary
                        )
                        StatusPill(
                            title: appState.settings.autoCleanupAfterJob ? "作业后自动清理" : "手动清理",
                            tint: appState.settings.autoCleanupAfterJob ? .green : .secondary
                        )
                        StatusPill(
                            title: "配额 \(Int(appState.settings.maxStorageBudgetGB)) GB / 保留 \(appState.settings.sandboxRetentionDays) 天",
                            tint: .indigo
                        )
                        StatusPill(
                            title: "白名单 \(appState.configuredAllowlistCount) 项",
                            tint: appState.configuredAllowlistCount > 0 ? .teal : .secondary
                        )
                    }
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

                SeatbeltAllowlistEditorView(compact: true)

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
                                copiedPolicyFeedback = true
                                Task { @MainActor in
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedPolicyFeedback = false
                                }
                            } label: {
                                Label(copiedPolicyFeedback ? "已复制" : "复制策略", systemImage: copiedPolicyFeedback ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isLoadingSampleSeatbeltProfile || appState.sampleSeatbeltProfile.isEmpty)
                        }

                        Group {
                            if appState.isLoadingSampleSeatbeltProfile && appState.sampleSeatbeltProfile.isEmpty {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("正在生成隔离策略预览…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                ScrollView {
                                    Text(appState.sampleSeatbeltProfile)
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .textSelection(.enabled)
                                }
                            }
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
                .onChange(of: showSeatbeltPreview) { _, isExpanded in
                    if isExpanded {
                        appState.refreshSampleSeatbeltProfileIfNeeded()
                    }
                }
            }
        }
    }
}
