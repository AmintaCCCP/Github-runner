import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 模块内部共享的沙箱路径规范化工具，统一处理末尾斜杠裁剪、符号链接与 `realpath` 解析以及 macOS `/private` 别名双向展开。
enum SandboxPathNormalizer {
    /// 返回给定文件 URL 的标准化路径、符号链接解析路径、`realpath` 真实路径及对应的 `/private` 别名，按插入顺序去重。
    static func standardizedAndResolvedPaths(for url: URL) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []

        func appendWithPrivateAlias(_ rawPath: String) {
            let trimmed = rawPath.count > 1 && rawPath.hasSuffix("/")
                ? String(rawPath.dropLast())
                : rawPath
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }

            // macOS Foundation 的 resolvingSymlinksInPath() 会移除 /var、/tmp、/etc 的 /private 前缀，
            // 但 Seatbelt 内核与进程路径校验按真实 vnode 路径（/private/var 等）匹配，必须同时生成两种形式。
            for prefix in ["/var", "/tmp", "/etc"] {
                if trimmed == prefix || trimmed.hasPrefix(prefix + "/") {
                    let privateVariant = "/private" + trimmed
                    if seen.insert(privateVariant).inserted {
                        result.append(privateVariant)
                    }
                } else if trimmed == "/private" + prefix || trimmed.hasPrefix("/private" + prefix + "/") {
                    let shortVariant = String(trimmed.dropFirst("/private".count))
                    if seen.insert(shortVariant).inserted {
                        result.append(shortVariant)
                    }
                }
            }
        }

        let standardized = url.standardizedFileURL.path
        appendWithPrivateAlias(standardized)

        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        appendWithPrivateAlias(resolved)

        #if canImport(Darwin) || canImport(Glibc)
        if let realCPath = realpath(standardized, nil) {
            defer { free(realCPath) }
            appendWithPrivateAlias(String(cString: realCPath))
        }
        #endif

        return result
    }

    /// 将原始目录路径字符串规范化为可用于前缀匹配的候选路径列表；空字符串直接返回空数组。
    static func canonicalPrefixes(for rawPath: String) -> [String] {
        guard !rawPath.isEmpty else { return [] }
        let url = URL(fileURLWithPath: rawPath, isDirectory: true)
        return standardizedAndResolvedPaths(for: url)
    }
}
