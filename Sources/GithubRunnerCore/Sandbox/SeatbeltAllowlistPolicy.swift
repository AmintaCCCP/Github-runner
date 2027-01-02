import Foundation

/// Seatbelt 额外白名单访问权限类型。
public enum SeatbeltAllowlistAccess: String, Codable, Equatable, Sendable {
    case read
    case write

    public var displayTitle: String {
        switch self {
        case .read: return "只读放行"
        case .write: return "可写放行"
        }
    }
}

/// Seatbelt 额外白名单路径风险等级。
public enum SeatbeltAllowlistRiskLevel: String, Codable, Equatable, Sendable {
    case safe
    case caution
    case highRisk

    public var displayTitle: String {
        switch self {
        case .safe: return "安全"
        case .caution: return "需留意"
        case .highRisk: return "高危敏感路径"
        }
    }
}

/// 单条白名单路径的风险评估结果。
public struct SeatbeltAllowlistEvaluation: Equatable, Sendable {
    public let originalPath: String
    public let normalizedPath: String
    public let access: SeatbeltAllowlistAccess
    public let riskLevel: SeatbeltAllowlistRiskLevel
    public let reason: String
    public let matchedProtectedPaths: [String]

    public var requiresConfirmation: Bool {
        riskLevel == .highRisk || riskLevel == .caution
    }

    public init(
        originalPath: String,
        normalizedPath: String,
        access: SeatbeltAllowlistAccess,
        riskLevel: SeatbeltAllowlistRiskLevel,
        reason: String,
        matchedProtectedPaths: [String] = []
    ) {
        self.originalPath = originalPath
        self.normalizedPath = normalizedPath
        self.access = access
        self.riskLevel = riskLevel
        self.reason = reason
        self.matchedProtectedPaths = matchedProtectedPaths
    }
}

/// Seatbelt 读写白名单路径规范化、去重与敏感路径风险评估策略（纯 Foundation，跨平台可测）。
public struct SeatbeltAllowlistPolicy: Sendable {
    /// 高危宿主机敏感凭证子目录（相对于用户主目录）。
    public static let highRiskHomeSubdirectories: [String] = [
        ".ssh",
        ".aws",
        ".gnupg",
        ".kube",
        "Library/Keychains",
        ".config/gh",
        ".docker",
        ".config/git",
        ".config/gcloud",
        ".azure"
    ]

    /// 受保护系统目录。
    public static let protectedSystemDirectories: [String] = [
        "/System",
        "/usr",
        "/bin",
        "/sbin",
        "/Applications",
        "/private/etc",
        "/etc",
        "/opt/homebrew",
        "/usr/local"
    ]

    public init() {}

    /// 规范化单条白名单路径（去除首尾空白、展开 `~`、标准化相对段并移除尾部多余斜杠）。
    public func normalizePath(
        _ rawPath: String,
        hostHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded: String
        if trimmed == "~" {
            expanded = hostHomeDirectory.path
        } else if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            expanded = hostHomeDirectory.appendingPathComponent(suffix).path
        } else {
            expanded = trimmed
        }

        guard expanded.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        return Self.stripTrailingSlash(standardized)
    }

    /// 批量规范化并按顺序去重。
    public func deduplicateAndNormalize(
        _ rawPaths: [String],
        hostHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawPaths {
            guard let normalized = normalizePath(raw, hostHomeDirectory: hostHomeDirectory) else { continue }
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    /// 评估一条路径在指定读写模式下的风险等级与具体告警说明，支持父子目录包含关系检测。
    public func evaluate(
        path rawPath: String,
        access: SeatbeltAllowlistAccess,
        hostHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        appStorageRoot: URL? = nil
    ) -> SeatbeltAllowlistEvaluation {
        guard let normalized = normalizePath(rawPath, hostHomeDirectory: hostHomeDirectory) else {
            return SeatbeltAllowlistEvaluation(
                originalPath: rawPath,
                normalizedPath: rawPath,
                access: access,
                riskLevel: .highRisk,
                reason: "路径格式无效，请提供以“/”开头的绝对目录路径。"
            )
        }

        let candidates = candidatePaths(for: normalized)
        let homeBases = SandboxPathNormalizer.standardizedAndResolvedPaths(for: hostHomeDirectory)
            .map(Self.stripTrailingSlash)

        // 1. 根目录 `/`
        if candidates.contains("/") {
            return SeatbeltAllowlistEvaluation(
                originalPath: rawPath,
                normalizedPath: normalized,
                access: access,
                riskLevel: .highRisk,
                reason: "放行系统根目录“/”将几乎完全绕过 Seatbelt 文件系统隔离，使构建作业能够访问全盘敏感数据。",
                matchedProtectedPaths: ["/"]
            )
        }

        // 2. 用户主目录 `~`
        if candidates.contains(where: { homeBases.contains($0) }) {
            return SeatbeltAllowlistEvaluation(
                originalPath: rawPath,
                normalizedPath: normalized,
                access: access,
                riskLevel: .highRisk,
                reason: "放行整个用户主目录（\(normalized)）将覆盖 .ssh、.aws、Library/Keychains 等所有个人敏感凭证目录，存在极高泄露风险。",
                matchedProtectedPaths: [normalized]
            )
        }

        // 3. 高危敏感凭证目录及其父子包含关系
        var matchedSensitive: [String] = []
        for homeBase in homeBases {
            let homeURL = URL(fileURLWithPath: homeBase, isDirectory: true)
            for rel in Self.highRiskHomeSubdirectories {
                let protected = Self.stripTrailingSlash(
                    homeURL.appendingPathComponent(rel, isDirectory: true).standardizedFileURL.path
                )
                if candidates.contains(where: { isSameOrContains($0, protected) || isSameOrContains(protected, $0) }) {
                    if !matchedSensitive.contains(rel) {
                        matchedSensitive.append(rel)
                    }
                }
            }
        }
        if !matchedSensitive.isEmpty {
            let listText = matchedSensitive.joined(separator: "、")
            return SeatbeltAllowlistEvaluation(
                originalPath: rawPath,
                normalizedPath: normalized,
                access: access,
                riskLevel: .highRisk,
                reason: "该路径与宿主机高危敏感凭证目录（\(listText)）重叠或存在父子包含关系，\(access.displayTitle)可能导致私钥、云凭据或钥匙串泄露。",
                matchedProtectedPaths: matchedSensitive
            )
        }

        // 4. 应用统一存储根目录（防止跨沙箱读取/篡改日志、清单与 Runner 二进制）
        if let appStorageRoot {
            let storageBases = SandboxPathNormalizer.standardizedAndResolvedPaths(for: appStorageRoot)
                .map(Self.stripTrailingSlash)
            for storageBase in storageBases {
                if candidates.contains(where: { isSameOrContains($0, storageBase) || isSameOrContains(storageBase, $0) }) {
                    return SeatbeltAllowlistEvaluation(
                        originalPath: rawPath,
                        normalizedPath: normalized,
                        access: access,
                        riskLevel: .highRisk,
                        reason: "该路径与应用存储根目录（\(storageBase)）重叠或存在包含关系，放行后作业可能访问其他并发沙箱、日志文件或篡改运行器组件。",
                        matchedProtectedPaths: [storageBase]
                    )
                }
            }
        }

        // 5. 受保护系统目录
        var matchedSystem: [String] = []
        for sysDir in Self.protectedSystemDirectories {
            if candidates.contains(where: { isSameOrContains($0, sysDir) || isSameOrContains(sysDir, $0) }) {
                if !matchedSystem.contains(sysDir) {
                    matchedSystem.append(sysDir)
                }
            }
        }
        if !matchedSystem.isEmpty {
            let listText = matchedSystem.joined(separator: "、")
            let riskLevel: SeatbeltAllowlistRiskLevel = access == .write ? .highRisk : .caution
            let reason = access == .write
                ? "对受保护系统目录（\(listText)）开放写入权限可能破坏系统工具链或植入持久化恶意文件。"
                : "该路径位于受保护系统目录（\(listText)）范围内，通常系统已默认放行必要只读权限，建议确认是否确有必要额外添加。"
            return SeatbeltAllowlistEvaluation(
                originalPath: rawPath,
                normalizedPath: normalized,
                access: access,
                riskLevel: riskLevel,
                reason: reason,
                matchedProtectedPaths: matchedSystem
            )
        }

        // 6. 个人文档类目录提示
        let personalDirs = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music"]
        var matchedPersonal: [String] = []
        for homeBase in homeBases {
            let homeURL = URL(fileURLWithPath: homeBase, isDirectory: true)
            for rel in personalDirs {
                let protected = Self.stripTrailingSlash(
                    homeURL.appendingPathComponent(rel, isDirectory: true).standardizedFileURL.path
                )
                if candidates.contains(where: { isSameOrContains($0, protected) || isSameOrContains(protected, $0) }) {
                    if !matchedPersonal.contains(rel) {
                        matchedPersonal.append(rel)
                    }
                }
            }
        }
        if !matchedPersonal.isEmpty {
            let listText = matchedPersonal.joined(separator: "、")
            return SeatbeltAllowlistEvaluation(
                originalPath: rawPath,
                normalizedPath: normalized,
                access: access,
                riskLevel: .caution,
                reason: "该路径涉及用户个人资料目录（\(listText)），请确认构建任务确实需要\(access.displayTitle)此目录。",
                matchedProtectedPaths: matchedPersonal
            )
        }

        return SeatbeltAllowlistEvaluation(
            originalPath: rawPath,
            normalizedPath: normalized,
            access: access,
            riskLevel: .safe,
            reason: "路径未命中高危敏感目录，可安全加入白名单。"
        )
    }

    private func candidatePaths(for normalized: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for variant in SandboxPathNormalizer.canonicalPrefixes(for: normalized) {
            let clean = Self.stripTrailingSlash(variant)
            if seen.insert(clean).inserted {
                result.append(clean)
            }
        }
        if seen.insert(normalized).inserted {
            result.append(normalized)
        }
        return result
    }

    /// 判断 `parent` 是否等于 `child` 或是其祖先目录。
    private func isSameOrContains(_ parent: String, _ child: String) -> Bool {
        if parent == child { return true }
        if parent == "/" { return child.hasPrefix("/") }
        return child.hasPrefix(parent + "/")
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
