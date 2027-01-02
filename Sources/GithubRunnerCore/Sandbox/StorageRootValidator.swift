import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 存储根目录校验失败原因分类。
public enum StorageRootValidationIssue: String, Codable, Equatable, Sendable {
    case emptyPath
    case notAbsolutePath
    case containsWhitespace
    case protectedSystemDirectory
    case sensitiveCredentialDirectory
    case externalVolumeNotMounted
    case externalVolumeGhostDirectory
    case notWritable
}

/// 存储根目录校验的结构化结果。
public struct StorageRootValidationResult: Equatable, Sendable {
    public let isValid: Bool
    public let normalizedPath: String
    public let resolvedPath: String?
    public let isExternalVolume: Bool
    public let volumeName: String?
    public let isVolumeMounted: Bool
    public let isWritable: Bool
    public let issue: StorageRootValidationIssue?
    public let message: String

    public init(
        isValid: Bool,
        normalizedPath: String,
        resolvedPath: String? = nil,
        isExternalVolume: Bool = false,
        volumeName: String? = nil,
        isVolumeMounted: Bool = true,
        isWritable: Bool = true,
        issue: StorageRootValidationIssue? = nil,
        message: String
    ) {
        self.isValid = isValid
        self.normalizedPath = normalizedPath
        self.resolvedPath = resolvedPath
        self.isExternalVolume = isExternalVolume
        self.volumeName = volumeName
        self.isVolumeMounted = isVolumeMounted
        self.isWritable = isWritable
        self.issue = issue
        self.message = message
    }
}

/// 外置卷挂载状态判定结果。
public enum ExternalVolumeMountState: Equatable, Sendable {
    case mountedDistinctVolume
    case notMounted
    case ghostDirectoryOnRootVolume
}

/// 统一存储根目录与外置卷安全校验器（纯 Foundation / POSIX，支持 macOS 与 Linux 跨平台测试）。
public struct StorageRootValidator: Sendable {
    /// 禁止直接作为存储根目录或位于其下的受保护系统目录。
    public static let protectedSystemPrefixes: [String] = [
        "/System",
        "/usr",
        "/bin",
        "/sbin",
        "/Applications",
        "/private/etc",
        "/etc"
    ]

    /// 禁止作为存储根目录或位于其下的宿主机敏感凭证目录（相对于用户主目录）。
    public static let sensitiveHomeSubdirectories: [String] = [
        ".ssh",
        "Library/Keychains",
        ".gnupg",
        ".aws",
        ".kube",
        ".config/gh",
        ".config/git",
        ".config/gcloud",
        ".docker",
        ".azure"
    ]

    private let hostHomeDirectory: URL
    private let volumeMountChecker: @Sendable (String) -> ExternalVolumeMountState
    private let writabilityChecker: @Sendable (String) -> Bool

    public init(
        hostHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        volumeMountChecker: (@Sendable (String) -> ExternalVolumeMountState)? = nil,
        writabilityChecker: (@Sendable (String) -> Bool)? = nil
    ) {
        self.hostHomeDirectory = hostHomeDirectory
        self.volumeMountChecker = volumeMountChecker ?? { mountPoint in
            Self.defaultVolumeMountState(atMountPoint: mountPoint)
        }
        self.writabilityChecker = writabilityChecker ?? { path in
            Self.defaultIsWritable(atPath: path)
        }
    }

    /// 提取 `/Volumes/<VolumeName>` 的卷名与挂载点路径；若不位于 `/Volumes/` 下则返回 `nil`。
    public static func externalVolumeInfo(for path: String) -> (volumeName: String, mountPoint: String)? {
        let normalized = stripTrailingSlash(path)
        guard normalized == "/Volumes" || normalized.hasPrefix("/Volumes/") else {
            return nil
        }
        let remainder = normalized.dropFirst("/Volumes".count)
        guard remainder.hasPrefix("/") else {
            return nil
        }
        let components = remainder.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = components.first, !first.isEmpty else {
            return nil
        }
        let volumeName = String(first)
        return (volumeName: volumeName, mountPoint: "/Volumes/\(volumeName)")
    }

    /// 依次校验存储根目录路径的合法性、空白字符、系统/敏感目录护栏、外置卷挂载真实性与可写权限。
    public func validate(_ rawPath: String) -> StorageRootValidationResult {
        guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: "",
                isVolumeMounted: false,
                isWritable: false,
                issue: .emptyPath,
                message: "存储根目录路径不能为空。"
            )
        }

        // 1. 先检查原始路径是否包含空白字符（空格、制表符、换行符等）
        if containsWhitespace(rawPath) {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: rawPath,
                isWritable: false,
                issue: .containsWhitespace,
                message: "存储根目录路径不能包含空格、制表符或换行符，否则 actions/runner 与部分构建脚本可能异常失败。"
            )
        }

        // 2. 必须为绝对路径
        guard rawPath.hasPrefix("/") else {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: rawPath,
                isWritable: false,
                issue: .notAbsolutePath,
                message: "存储根目录必须是以“/”开头的绝对路径。"
            )
        }

        let normalized = Self.stripTrailingSlash(URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL.path)
        let resolved = resolveDeepestExistingRealPath(for: normalized)

        // 3. 解析符号链接后的真实路径同样严禁包含空白字符
        if containsWhitespace(resolved) {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: normalized,
                resolvedPath: resolved,
                isWritable: false,
                issue: .containsWhitespace,
                message: "存储根目录解析符号链接后的真实路径（\(resolved)）包含空白字符，已拒绝使用。"
            )
        }

        // 4. 禁止落入受保护系统目录
        let candidatePaths = uniqueCandidates(normalized: normalized, resolved: resolved)
        if candidatePaths.contains(where: isProtectedSystemPath(_:)) {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: normalized,
                resolvedPath: resolved,
                isWritable: false,
                issue: .protectedSystemDirectory,
                message: "不能将系统受保护目录（如 /、/System、/usr、/Applications 等）设为运行器存储根目录。"
            )
        }

        // 5. 禁止落入宿主机敏感凭证目录
        if candidatePaths.contains(where: isSensitiveCredentialPath(_:)) {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: normalized,
                resolvedPath: resolved,
                isWritable: false,
                issue: .sensitiveCredentialDirectory,
                message: "不能将宿主机敏感凭证目录（如 ~/.ssh、~/Library/Keychains 等）设为运行器存储根目录。"
            )
        }

        // 6. 外置卷（/Volumes/<VolumeName>）挂载状态与独立卷校验
        let externalInfo = Self.externalVolumeInfo(for: normalized) ?? Self.externalVolumeInfo(for: resolved)
        if normalized == "/Volumes" || resolved == "/Volumes" {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: normalized,
                resolvedPath: resolved,
                isExternalVolume: true,
                isVolumeMounted: false,
                isWritable: false,
                issue: .externalVolumeNotMounted,
                message: "请选择 /Volumes 下已挂载的具体外置卷子目录，不能直接使用 /Volumes 根目录。"
            )
        }

        var boundaryPath: String?
        if let externalInfo {
            boundaryPath = externalInfo.mountPoint
            let mountState = volumeMountChecker(externalInfo.mountPoint)
            switch mountState {
            case .notMounted:
                return StorageRootValidationResult(
                    isValid: false,
                    normalizedPath: normalized,
                    resolvedPath: resolved,
                    isExternalVolume: true,
                    volumeName: externalInfo.volumeName,
                    isVolumeMounted: false,
                    isWritable: false,
                    issue: .externalVolumeNotMounted,
                    message: "外置卷“\(externalInfo.volumeName)”当前未挂载，请重新接入磁盘卷或切换回默认本地路径。"
                )
            case .ghostDirectoryOnRootVolume:
                return StorageRootValidationResult(
                    isValid: false,
                    normalizedPath: normalized,
                    resolvedPath: resolved,
                    isExternalVolume: true,
                    volumeName: externalInfo.volumeName,
                    isVolumeMounted: false,
                    isWritable: false,
                    issue: .externalVolumeGhostDirectory,
                    message: "检测到 /Volumes/\(externalInfo.volumeName) 属于系统盘上的残留空目录而非独立挂载的外置卷，已阻止写入以防占满系统盘。"
                )
            case .mountedDistinctVolume:
                break
            }
        }

        // 7. 校验目标目录或最近已存在父目录是否可写（外置卷场景不越过挂载点向上回溯）
        guard let probeDir = nearestExistingDirectory(for: normalized, stopAt: boundaryPath),
              writabilityChecker(probeDir) else {
            return StorageRootValidationResult(
                isValid: false,
                normalizedPath: normalized,
                resolvedPath: resolved,
                isExternalVolume: externalInfo != nil,
                volumeName: externalInfo?.volumeName,
                isVolumeMounted: true,
                isWritable: false,
                issue: .notWritable,
                message: "当前用户对目录“\(normalized)”或其父目录没有写入权限，请检查磁盘权限设置。"
            )
        }

        let okMessage: String
        if let volumeName = externalInfo?.volumeName {
            okMessage = "外置卷“\(volumeName)”已挂载且目录可写。"
        } else {
            okMessage = "存储根目录校验通过。"
        }

        return StorageRootValidationResult(
            isValid: true,
            normalizedPath: normalized,
            resolvedPath: resolved,
            isExternalVolume: externalInfo != nil,
            volumeName: externalInfo?.volumeName,
            isVolumeMounted: true,
            isWritable: true,
            issue: nil,
            message: okMessage
        )
    }

    /// 默认基于 POSIX `stat` 对比设备号（`st_dev`）检测 `/Volumes/<VolumeName>` 是否为独立挂载卷。
    public static func defaultVolumeMountState(atMountPoint mountPoint: String) -> ExternalVolumeMountState {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: mountPoint, isDirectory: &isDir), isDir.boolValue else {
            return .notMounted
        }

        #if canImport(Darwin) || canImport(Glibc)
        var mountStat = stat()
        guard stat(mountPoint, &mountStat) == 0 else {
            return .notMounted
        }

        var parentStat = stat()
        let parentPath = URL(fileURLWithPath: mountPoint).deletingLastPathComponent().path
        if stat(parentPath, &parentStat) == 0 {
            if mountStat.st_dev == parentStat.st_dev {
                // 在 macOS 上，如果该挂载点与 /Volumes 处于同一设备，说明它只是系统盘上的幽灵空目录（除非是指向根卷的符号链接）
                var rootStat = stat()
                if stat("/", &rootStat) == 0, mountStat.st_dev == rootStat.st_dev {
                    return .ghostDirectoryOnRootVolume
                }
            }
            return .mountedDistinctVolume
        }
        return .mountedDistinctVolume
        #else
        return .mountedDistinctVolume
        #endif
    }

    public static func defaultIsWritable(atPath path: String) -> Bool {
        FileManager.default.isWritableFile(atPath: path)
    }

    // MARK: - 内部辅助方法

    private func containsWhitespace(_ path: String) -> Bool {
        path.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    private func uniqueCandidates(normalized: String, resolved: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for path in [normalized, resolved] {
            for variant in SandboxPathNormalizer.canonicalPrefixes(for: path) where seen.insert(variant).inserted {
                result.append(variant)
            }
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    private func isProtectedSystemPath(_ path: String) -> Bool {
        let clean = Self.stripTrailingSlash(path)
        if clean == "/" {
            return true
        }
        for prefix in Self.protectedSystemPrefixes {
            if clean == prefix || clean.hasPrefix(prefix + "/") {
                return true
            }
        }
        return false
    }

    private func isSensitiveCredentialPath(_ path: String) -> Bool {
        let clean = Self.stripTrailingSlash(path)
        let homeBases = SandboxPathNormalizer.standardizedAndResolvedPaths(for: hostHomeDirectory)
        for base in homeBases {
            let baseURL = URL(fileURLWithPath: base, isDirectory: true)
            for rel in Self.sensitiveHomeSubdirectories {
                let target = Self.stripTrailingSlash(baseURL.appendingPathComponent(rel, isDirectory: true).standardizedFileURL.path)
                if clean == target || clean.hasPrefix(target + "/") {
                    return true
                }
            }
        }
        return false
    }

    /// 针对尚未创建的子目录，沿父目录向上解析最深已存在路径的 `realpath`，再拼接剩余子路径，准确识别符号链接中的空格或敏感目标。
    private func resolveDeepestExistingRealPath(for normalizedPath: String) -> String {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: normalizedPath, isDirectory: true)
        var tailComponents: [String] = []

        while !fm.fileExists(atPath: current.path) {
            let name = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            tailComponents.append(name)
            current = parent
        }

        var resolvedBase = current.resolvingSymlinksInPath().standardizedFileURL.path
        #if canImport(Darwin) || canImport(Glibc)
        if let realCPath = realpath(current.path, nil) {
            defer { free(realCPath) }
            resolvedBase = String(cString: realCPath)
        }
        #endif

        var resultURL = URL(fileURLWithPath: resolvedBase, isDirectory: true)
        for component in tailComponents.reversed() {
            resultURL.appendPathComponent(component, isDirectory: true)
        }
        return Self.stripTrailingSlash(resultURL.standardizedFileURL.path)
    }

    private func nearestExistingDirectory(for normalizedPath: String, stopAt boundaryPath: String?) -> String? {
        let fm = FileManager.default
        let normalizedBoundary = boundaryPath.map(Self.stripTrailingSlash)
        var current = URL(fileURLWithPath: normalizedPath, isDirectory: true)

        while true {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: current.path, isDirectory: &isDir) {
                return isDir.boolValue ? current.path : nil
            }
            let currentClean = Self.stripTrailingSlash(current.path)
            if let normalizedBoundary, currentClean == normalizedBoundary {
                return nil
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return nil
            }
            current = parent
        }
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
