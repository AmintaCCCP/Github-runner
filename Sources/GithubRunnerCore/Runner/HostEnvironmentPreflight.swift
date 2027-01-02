import Foundation

/// 宿主机环境预检项标识（按固定展示顺序排列）。
public enum PreflightCheckID: String, CaseIterable, Identifiable, Codable, Sendable {
    case xcodeCLT
    case git
    case githubAPIAndToken
    case runnerBinaryCache
    case diskSpace
    case finderAutomation

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .xcodeCLT: return "Xcode Command Line Tools"
        case .git: return "Git 版本控制工具"
        case .githubAPIAndToken: return "GitHub API 连通性与令牌权限"
        case .runnerBinaryCache: return "本地 actions/runner 二进制缓存"
        case .diskSpace: return "本地存储卷剩余空间"
        case .finderAutomation: return "访达自动化权限"
        }
    }
}

/// 单项环境预检结果状态。
public enum PreflightCheckStatus: String, Codable, Equatable, Sendable {
    case passed
    case warning
    case failed
    case checking

    public var displayTitle: String {
        switch self {
        case .passed: return "通过"
        case .warning: return "建议关注"
        case .failed: return "未通过"
        case .checking: return "检测中"
        }
    }
}

/// 预检异常项提供的快捷修复动作类型。
public enum PreflightActionKind: Equatable, Sendable {
    case none
    case recheck
    case openStorage
    case openAutomationSettings
    case openGitHubTokenPage
    case copyCommand(String)
}

/// 单项宿主机环境预检结果明细。
public struct PreflightCheckItem: Identifiable, Equatable, Sendable {
    public let id: PreflightCheckID
    public let title: String
    public let status: PreflightCheckStatus
    public let summary: String
    public let remediation: String?
    public let actionKind: PreflightActionKind

    public init(
        id: PreflightCheckID,
        title: String? = nil,
        status: PreflightCheckStatus,
        summary: String,
        remediation: String? = nil,
        actionKind: PreflightActionKind = .none
    ) {
        self.id = id
        self.title = title ?? id.displayTitle
        self.status = status
        self.summary = summary
        self.remediation = remediation
        self.actionKind = actionKind
    }
}

/// 访达自动化权限预检摘要（用于跨平台解耦 macOS AppleEvents 实现）。
public enum PreflightAutomationState: String, Equatable, Sendable {
    case authorized
    case notDetermined
    case denied
    case unavailable
}

/// 交互式宿主机环境预检引擎：异步并发检测 6 项核心依赖与权限状态。
public struct HostEnvironmentPreflightEngine: Sendable {
    private let processRunner: any ProcessRunner

    public init(processRunner: any ProcessRunner = FoundationProcessRunner()) {
        self.processRunner = processRunner
    }

    public func runAllChecks(
        apiClient: (any GitHubAPIClient)?,
        representativeRepository: Repository?,
        storageManager: StorageManager,
        minFreeDiskSpaceGB: Double,
        architecture: HostArchitecture = .current,
        finderAutomationProvider: @escaping @Sendable () async -> PreflightAutomationState
    ) async -> [PreflightCheckItem] {
        let minFreeBytes = Int64(max(0, minFreeDiskSpaceGB) * Double(StorageManager.bytesPerGiB))

        var resultsByID: [PreflightCheckID: PreflightCheckItem] = [:]
        await withTaskGroup(of: PreflightCheckItem.self) { group in
            group.addTask {
                await self.checkXcodeCLT()
            }
            group.addTask {
                await self.checkGit()
            }
            group.addTask {
                await self.checkGitHubAPIAndToken(
                    apiClient: apiClient,
                    representativeRepository: representativeRepository
                )
            }
            group.addTask {
                self.checkRunnerBinaryCache(storagePaths: storageManager.paths, architecture: architecture)
            }
            group.addTask {
                self.checkDiskSpace(storageManager: storageManager, minFreeBytes: minFreeBytes)
            }
            group.addTask {
                let state = await finderAutomationProvider()
                return self.evaluateFinderAutomation(state)
            }

            for await item in group {
                resultsByID[item.id] = item
            }
        }

        return PreflightCheckID.allCases.compactMap { resultsByID[$0] }
    }

    // MARK: - 单项检测实现

    private func checkXcodeCLT() async -> PreflightCheckItem {
        #if os(macOS)
        do {
            let result = try await processRunner.run(
                executablePath: "/usr/bin/xcode-select",
                arguments: ["-p"],
                workingDirectory: nil,
                environment: nil
            )
            let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.isSuccess && !path.isEmpty {
                return PreflightCheckItem(
                    id: .xcodeCLT,
                    status: .passed,
                    summary: "已就绪（\(path)）"
                )
            }
        } catch {
            // 下方统一返回未安装提示
        }
        return PreflightCheckItem(
            id: .xcodeCLT,
            status: .failed,
            summary: "未检测到 Xcode Command Line Tools。",
            remediation: "请在终端运行 xcode-select --install 完成安装后点击复检。",
            actionKind: .copyCommand("xcode-select --install")
        )
        #else
        return PreflightCheckItem(
            id: .xcodeCLT,
            status: .passed,
            summary: "非 macOS 环境，跳过 Xcode CLT 检测。"
        )
        #endif
    }

    private func checkGit() async -> PreflightCheckItem {
        let candidates = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            if let result = try? await processRunner.run(
                executablePath: path,
                arguments: ["--version"],
                workingDirectory: nil,
                environment: nil
            ), result.isSuccess {
                let version = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                return PreflightCheckItem(
                    id: .git,
                    status: .passed,
                    summary: version.isEmpty ? "已就绪（\(path)）" : version
                )
            }
        }
        return PreflightCheckItem(
            id: .git,
            status: .failed,
            summary: "未检测到可用的 git 可执行文件。",
            remediation: "请安装 Xcode Command Line Tools 或通过 Homebrew 安装 git 后复检。",
            actionKind: .copyCommand("xcode-select --install")
        )
    }

    private func checkGitHubAPIAndToken(
        apiClient: (any GitHubAPIClient)?,
        representativeRepository: Repository?
    ) async -> PreflightCheckItem {
        guard let apiClient else {
            return PreflightCheckItem(
                id: .githubAPIAndToken,
                status: .failed,
                summary: "尚未连接 GitHub 账号。",
                remediation: "请先完成 GitHub 登录认证。",
                actionKind: .recheck
            )
        }

        do {
            let validation = try await apiClient.validateTokenWithScopes()
            if !validation.missingRequiredScopes.isEmpty {
                let missingText = validation.missingRequiredScopes.joined(separator: "、")
                return PreflightCheckItem(
                    id: .githubAPIAndToken,
                    status: .failed,
                    summary: "@\(validation.user.login)（\(validation.tokenKind.displayTitle)）缺少必需权限：\(missingText)。",
                    remediation: "请重新生成包含 repo 与 workflow 权限的令牌，或改用 OAuth 浏览器登录。",
                    actionKind: .openGitHubTokenPage
                )
            }

            if validation.tokenKind == .fineGrainedPAT, let repo = representativeRepository {
                let probe = await apiClient.probeFineGrainedTokenPermissions(
                    owner: repo.owner.login,
                    repo: repo.name
                )
                if probe.hasPermissionGaps {
                    let gaps = probe.missingPermissions.joined(separator: "、")
                    return PreflightCheckItem(
                        id: .githubAPIAndToken,
                        status: .warning,
                        summary: "细粒度 PAT 在 \(repo.fullName) 探测到权限缺口：\(gaps)。",
                        remediation: "请在 GitHub Fine-Grained PAT 设置中为目标仓库授予 Variables 与 Administration 读写权限。",
                        actionKind: .openGitHubTokenPage
                    )
                }
                return PreflightCheckItem(
                    id: .githubAPIAndToken,
                    status: .passed,
                    summary: "已连通（@\(validation.user.login)，\(validation.tokenKind.displayTitle)，代表仓库只读权限探测通过）。"
                )
            }

            let scopeSummary: String
            if let scopes = validation.scopes, !scopes.isEmpty {
                scopeSummary = "权限：\(scopes.sorted().joined(separator: ", "))"
            } else {
                scopeSummary = validation.tokenKind.displayTitle
            }
            return PreflightCheckItem(
                id: .githubAPIAndToken,
                status: .passed,
                summary: "已连通（@\(validation.user.login)，\(scopeSummary)）。"
            )
        } catch {
            return PreflightCheckItem(
                id: .githubAPIAndToken,
                status: .failed,
                summary: "GitHub API 连通性或令牌校验失败：\(error.localizedDescription)",
                remediation: "请检查网络连接、代理配置或重新验证 GitHub 令牌。",
                actionKind: .recheck
            )
        }
    }

    private func checkRunnerBinaryCache(
        storagePaths: AppStoragePaths,
        architecture: HostArchitecture
    ) -> PreflightCheckItem {
        let fm = FileManager.default
        let suffix = architecture.actionsRunnerAssetSuffix
        guard let entries = try? fm.contentsOfDirectory(
            at: storagePaths.binariesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return PreflightCheckItem(
                id: .runnerBinaryCache,
                status: .warning,
                summary: "尚未缓存本地 actions/runner 二进制包。",
                remediation: "首次开启本地运行器时将自动从 GitHub 官方发布页下载并校验 SHA-256。",
                actionKind: .none
            )
        }

        let matchingDirs = entries.filter { dir in
            dir.lastPathComponent.contains(suffix)
                && fm.isExecutableFile(atPath: dir.appendingPathComponent("run.sh").path)
                && fm.isExecutableFile(atPath: dir.appendingPathComponent("config.sh").path)
        }

        if let latest = matchingDirs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).first {
            return PreflightCheckItem(
                id: .runnerBinaryCache,
                status: .passed,
                summary: "已缓存可用版本（\(latest.lastPathComponent)）。"
            )
        }

        return PreflightCheckItem(
            id: .runnerBinaryCache,
            status: .warning,
            summary: "尚未缓存适配 \(architecture.rawValue) 架构的 actions/runner。",
            remediation: "首次开启本地运行器总开关时将自动下载安装，无需手动操作。",
            actionKind: .none
        )
    }

    private func checkDiskSpace(
        storageManager: StorageManager,
        minFreeBytes: Int64
    ) -> PreflightCheckItem {
        if storageManager.isTargetVolumeOffline() {
            return PreflightCheckItem(
                id: .diskSpace,
                status: .failed,
                summary: "自定义外置存储卷当前已离线或未挂载。",
                remediation: "请重新连接外置磁盘，或前往“存储与沙箱”恢复默认本地存储路径。",
                actionKind: .openStorage
            )
        }

        guard let available = storageManager.volumeAvailableBytes() else {
            return PreflightCheckItem(
                id: .diskSpace,
                status: .warning,
                summary: "未能读取当前存储卷的剩余空间。",
                remediation: "请前往“存储与沙箱”检查存储根目录权限与挂载状态。",
                actionKind: .openStorage
            )
        }

        let availableText = StorageManager.formatBytes(available)
        let requiredText = StorageManager.formatBytes(minFreeBytes)
        if available < minFreeBytes {
            return PreflightCheckItem(
                id: .diskSpace,
                status: .failed,
                summary: "当前可用空间仅 \(availableText)，低于最低预留阈值 \(requiredText)。",
                remediation: "请前往“存储与沙箱”清理闲置沙箱或更换至更大容量的磁盘卷。",
                actionKind: .openStorage
            )
        }
        return PreflightCheckItem(
            id: .diskSpace,
            status: .passed,
            summary: "所在卷剩余 \(availableText)（高于阈值 \(requiredText)）。"
        )
    }

    private func evaluateFinderAutomation(_ state: PreflightAutomationState) -> PreflightCheckItem {
        switch state {
        case .authorized:
            return PreflightCheckItem(
                id: .finderAutomation,
                status: .passed,
                summary: "已授予访达自动化控制权限（DMG 镜像打包可用）。"
            )
        case .notDetermined:
            return PreflightCheckItem(
                id: .finderAutomation,
                status: .warning,
                summary: "尚未申请访达自动化权限（普通编译与测试不受影响）。",
                remediation: "如工作流包含 create-dmg 等镜像美化脚本，建议前往“设置”或系统隐私设置预先授权。",
                actionKind: .openAutomationSettings
            )
        case .denied:
            return PreflightCheckItem(
                id: .finderAutomation,
                status: .warning,
                summary: "访达自动化权限被拒绝（可能导致 DMG 窗口布局脚本报错 -10004）。",
                remediation: "请前往“系统设置 -> 隐私与安全性 -> 自动化”为 GithubRunner 勾选访达权限。",
                actionKind: .openAutomationSettings
            )
        case .unavailable:
            return PreflightCheckItem(
                id: .finderAutomation,
                status: .passed,
                summary: "当前环境无需访达自动化权限。"
            )
        }
    }
}
