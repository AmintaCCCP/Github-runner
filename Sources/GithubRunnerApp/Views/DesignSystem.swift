import AppKit
import SwiftUI
import GithubRunnerCore

enum AppSurface {
    static let cardFill = Color(nsColor: .controlBackgroundColor)
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let consoleBackground = Color(nsColor: .textBackgroundColor)
    static let border = Color(nsColor: .separatorColor)
}

// MARK: - 共享状态颜色映射

extension FinderAutomationStatus {
    var tint: Color {
        switch self {
        case .granted:
            return .green
        case .notRequested:
            return .orange
        case .denied:
            return .red
        case .unknown, .unavailable:
            return .secondary
        }
    }
}

extension RunnerSessionState {
    /// 仪表盘与菜单栏共用的 5 色会话状态映射，确保圆点与徽章配色完全一致。
    var statusTint: Color {
        switch self {
        case .runningJob:
            return .orange
        case .listening:
            return .green
        case .failed:
            return .red
        case .preparing, .registering, .cleaningUp, .stopping:
            return .blue
        case .stopped:
            return .secondary
        }
    }
}

// MARK: - 基础表面与徽章组件

struct SurfaceCard<Content: View>: View {
    var padding: CGFloat = 16
    var fill: Color = AppSurface.cardFill
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AppSurface.border.opacity(0.65), lineWidth: 1)
            )
    }
}

struct StatusPill: View {
    let title: String
    var systemImage: String? = nil
    var showDot: Bool = false
    let tint: Color
    var monospaced: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if showDot {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(monospaced ? .caption2.monospaced().weight(.medium) : .caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.24), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }
}

struct SectionHeader<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let accessory: () -> Accessory

    init(_ title: String, subtitle: String? = nil, @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            accessory()
        }
    }
}

extension SectionHeader where Accessory == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = { EmptyView() }
    }
}

// MARK: - 可操作内联横幅（支持重试/跳转、可展开明细与关闭）

struct InlineBanner: View {
    let message: String
    let systemImage: String
    let tint: Color
    var actionTitle: String?
    var actionDisabled: Bool
    var onAction: (() -> Void)?
    var details: [String]
    var onDismiss: (() -> Void)?
    var compact: Bool

    @State private var isShowingDetails: Bool

    init(
        message: String,
        systemImage: String,
        tint: Color,
        actionTitle: String? = nil,
        actionDisabled: Bool = false,
        onAction: (() -> Void)? = nil,
        details: [String] = [],
        detailsExpandedByDefault: Bool = false,
        onDismiss: (() -> Void)? = nil,
        compact: Bool = false
    ) {
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
        self.actionTitle = actionTitle
        self.actionDisabled = actionDisabled
        self.onAction = onAction
        self.details = details
        self.onDismiss = onDismiss
        self.compact = compact
        self._isShowingDetails = State(initialValue: detailsExpandedByDefault)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            HStack(alignment: .top, spacing: compact ? 8 : 10) {
                Image(systemName: systemImage)
                    .font((compact ? Font.caption : Font.callout).weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Text(message)
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                if !compact, let actionTitle, let onAction {
                    Button(actionTitle, action: onAction)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(actionDisabled)
                }

                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: compact ? 10 : 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("关闭提示")
                    .accessibilityLabel("关闭提示")
                }
            }

            if compact, let actionTitle, let onAction {
                HStack(spacing: 8) {
                    Button(actionTitle, action: onAction)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(actionDisabled)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 20)
            }

            if !details.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if isShowingDetails {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(details.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.primary.opacity(0.85))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(10)
                        }
                        .frame(maxHeight: 160)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(AppSurface.cardFill.opacity(0.75))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(tint.opacity(0.20), lineWidth: 0.75)
                        )
                    }

                    Button {
                        isShowingDetails.toggle()
                    } label: {
                        Text(isShowingDetails ? "收起详情" : "展开详情（\(details.count) 项）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(tint)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, compact ? 10 : 12)
        .padding(.vertical, compact ? 8 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
    }
}

// MARK: - 共享磁盘清理结果横幅

struct CleanupResultBanner: View {
    let cleanup: CleanupResult
    let isCleaning: Bool
    var detailsExpandedByDefault: Bool = false
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        let formattedReclaimed = StorageManager.formatBytes(cleanup.reclaimedBytes)
        let removedCount = cleanup.removedSandboxIDs.count
        let errorCount = cleanup.errors.count
        let localizedErrors = cleanup.errors.map { SemanticCopy.formatCleanupError($0) }

        if cleanup.errors.isEmpty {
            InlineBanner(
                message: "已释放 \(formattedReclaimed)（清理 \(removedCount) 个沙箱），活跃作业未受影响（跳过 \(cleanup.skippedActiveSandboxIDs.count) 个）。",
                systemImage: "sparkles",
                tint: .green,
                onDismiss: onDismiss
            )
        } else if removedCount > 0 || cleanup.reclaimedBytes > 0 {
            InlineBanner(
                message: "已释放 \(formattedReclaimed)（清理 \(removedCount) 个沙箱），但有 \(errorCount) 项删除失败。活跃作业未受影响。",
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                actionTitle: "重试清理",
                actionDisabled: isCleaning,
                onAction: onRetry,
                details: localizedErrors,
                detailsExpandedByDefault: detailsExpandedByDefault,
                onDismiss: onDismiss
            )
        } else {
            InlineBanner(
                message: "清理失败：共有 \(errorCount) 项未能删除。请检查是否有进程正在占用相关文件后重试。",
                systemImage: "xmark.octagon.fill",
                tint: .red,
                actionTitle: "重试清理",
                actionDisabled: isCleaning,
                onAction: onRetry,
                details: localizedErrors,
                detailsExpandedByDefault: detailsExpandedByDefault,
                onDismiss: onDismiss
            )
        }
    }
}

// MARK: - 共享访达自动化权限操作按钮组

struct FinderAutomationActionButtons: View {
    let status: FinderAutomationStatus
    let isRequesting: Bool
    var controlSize: ControlSize = .regular
    var hideWhenGranted: Bool = false
    let onRequestPermission: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        if !(hideWhenGranted && status.isGranted) {
            HStack(spacing: 10) {
                Button(action: onRequestPermission) {
                    if isRequesting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("申请权限")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(controlSize)
                .disabled(isRequesting || status.isGranted)

                Button("打开隐私与安全性 → 自动化", action: onOpenSettings)
                    .buttonStyle(.bordered)
                    .controlSize(controlSize)
            }
        }
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    var subtitle: String? = nil
    let systemImage: String
    let tint: Color
    var onTap: (() -> Void)? = nil

    var body: some View {
        Group {
            if let onTap {
                Button(action: onTap) {
                    tileContent
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            } else {
                tileContent
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(subtitle.map { "\(title)：\(value)，\($0)" } ?? "\(title)：\(value)")
        .accessibilityAddTraits(onTap != nil ? .isButton : [])
    }

    private var tileContent: some View {
        SurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: systemImage)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(tint)
                        .frame(width: 26, height: 26)
                        .background(
                            tint.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if onTap != nil {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(value)
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }
}

struct IconBadge: View {
    let systemImage: String
    let tint: Color
    var size: CGFloat = 40
    var iconSize: CGFloat = 18

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(tint.opacity(0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
            )
            .accessibilityHidden(true)
    }
}
