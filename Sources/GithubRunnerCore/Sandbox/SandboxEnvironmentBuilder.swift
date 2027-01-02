import Foundation
#if canImport(CFNetwork)
import CFNetwork
#endif

/// 单次作业托管持久化缓存解析上下文。
public struct PersistentCacheContext: Equatable, Sendable {
    public let sharedCacheRootURL: URL
    public let settings: PersistentCacheSettings
    public let repositoryIdentifier: String
    public let concurrencySlotIndex: Int

    public init(
        sharedCacheRootURL: URL,
        settings: PersistentCacheSettings,
        repositoryIdentifier: String = "default",
        concurrencySlotIndex: Int = 0
    ) {
        self.sharedCacheRootURL = sharedCacheRootURL
        self.settings = settings
        self.repositoryIdentifier = repositoryIdentifier
        self.concurrencySlotIndex = max(0, concurrencySlotIndex)
    }

    /// 返回某个类别对应的持久化缓存目录 URL（若该类别未启用则返回 `nil`）。
    public func directoryURL(for category: PersistentCacheCategory) -> URL? {
        guard settings.isCategoryEnabled(category) else { return nil }
        let base = sharedCacheRootURL.appendingPathComponent(category.rawValue, isDirectory: true)
        if category.requiresRepositoryAndSlotIsolation {
            let safeRepo = Self.sanitizeIdentifier(repositoryIdentifier)
            return base
                .appendingPathComponent(safeRepo, isDirectory: true)
                .appendingPathComponent("slot-\(concurrencySlotIndex)", isDirectory: true)
        }
        return base
    }

    /// 返回当前作业所有已启用持久化缓存的目录列表（用于创建目录与写入 Seatbelt 放行规则）。
    public func enabledDirectoryURLs() -> [URL] {
        guard settings.isEnabled else { return [] }
        return PersistentCacheCategory.allCases.compactMap { directoryURL(for: $0) }
    }

    /// 确保当前作业已启用的持久化缓存目录均已创建。
    @discardableResult
    public func ensureEnabledDirectoriesExist() throws -> [URL] {
        let urls = enabledDirectoryURLs()
        let fm = FileManager.default
        for url in urls {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            if url.lastPathComponent == PersistentCacheCategory.cargo.rawValue {
                try fm.createDirectory(
                    at: url.appendingPathComponent("bin", isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
        }
        return urls
    }

    /// 将仓库名规范化为单段安全目录名（仅保留字母、数字、点、下划线、连字符）。
    public static func sanitizeIdentifier(_ raw: String) -> String {
        let replaced = raw.replacingOccurrences(of: "/", with: "__")
        let filtered = replaced.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isAllowed = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "."
                || scalar == "_"
                || scalar == "-"
            return isAllowed ? Character(scalar) : "_"
        }
        let result = String(filtered).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        return result.isEmpty ? "default" : String(result.prefix(80))
    }
}

public struct SandboxLayout: Equatable, Sendable {
    public let runID: String
    public let rootURL: URL
    public let binURL: URL
    public let homeURL: URL
    public let workURL: URL
    public let tmpURL: URL
    public let xdgCacheHomeURL: URL
    public let xdgDataHomeURL: URL
    public let xdgConfigHomeURL: URL
    public let pnpmHomeURL: URL
    public let npmCacheURL: URL
    public let cargoHomeURL: URL
    public let rustupHomeURL: URL
    public let runnerToolCacheURL: URL
    public let swiftPMCacheURL: URL
    public let clangModuleCacheURL: URL
    public let derivedDataURL: URL
    public let runnerWorkingURL: URL
    public let seatbeltProfileURL: URL

    public init(rootURL: URL, runID: String) {
        self.runID = runID
        self.rootURL = rootURL
        self.binURL = rootURL.appendingPathComponent("bin", isDirectory: true)
        self.homeURL = rootURL.appendingPathComponent("home", isDirectory: true)
        self.workURL = rootURL.appendingPathComponent("work", isDirectory: true)
        self.tmpURL = rootURL.appendingPathComponent("tmp", isDirectory: true)
        self.xdgCacheHomeURL = homeURL.appendingPathComponent(".cache", isDirectory: true)
        self.xdgDataHomeURL = homeURL.appendingPathComponent(".local/share", isDirectory: true)
        self.xdgConfigHomeURL = homeURL.appendingPathComponent(".config", isDirectory: true)
        self.pnpmHomeURL = xdgDataHomeURL.appendingPathComponent("pnpm", isDirectory: true)
        self.npmCacheURL = homeURL.appendingPathComponent(".npm", isDirectory: true)
        self.cargoHomeURL = homeURL.appendingPathComponent(".cargo", isDirectory: true)
        self.rustupHomeURL = homeURL.appendingPathComponent(".rustup", isDirectory: true)
        self.runnerToolCacheURL = rootURL.appendingPathComponent("tool-cache", isDirectory: true)
        let cachesURL = rootURL.appendingPathComponent("caches", isDirectory: true)
        self.swiftPMCacheURL = cachesURL.appendingPathComponent("swiftpm", isDirectory: true)
        self.clangModuleCacheURL = cachesURL.appendingPathComponent("clang", isDirectory: true)
        self.derivedDataURL = cachesURL.appendingPathComponent("derived-data", isDirectory: true)
        self.runnerWorkingURL = rootURL.appendingPathComponent("runner", isDirectory: true)
        self.seatbeltProfileURL = rootURL.appendingPathComponent("profile.sb", isDirectory: false)
    }

    public var allDirectories: [URL] {
        [
            rootURL,
            binURL,
            homeURL,
            workURL,
            tmpURL,
            xdgCacheHomeURL,
            xdgDataHomeURL,
            xdgConfigHomeURL,
            pnpmHomeURL,
            npmCacheURL,
            cargoHomeURL,
            cargoHomeURL.appendingPathComponent("bin", isDirectory: true),
            rustupHomeURL,
            runnerToolCacheURL,
            swiftPMCacheURL,
            clangModuleCacheURL,
            derivedDataURL,
            runnerWorkingURL
        ]
    }
}

public struct SandboxEnvironmentBuilder: Sendable {
    public init() {}

    static let hdiutilShimScript = """
    #!/bin/sh
    REAL_HDIUTIL="${GITHUB_RUNNER_REAL_HDIUTIL:-/usr/bin/hdiutil}"

    if [ "${1:-}" != "detach" ]; then
      exec "$REAL_HDIUTIL" "$@"
    fi

    tmp_base="${TMPDIR:-/tmp}"
    tmp_base="${tmp_base%/}"
    err_file="$(mktemp "${tmp_base}/hdiutil-detach.XXXXXX" 2>/dev/null)" || err_file=""
    if [ -n "$err_file" ]; then
      trap 'rm -f "$err_file"' EXIT HUP INT TERM
    fi

    run_detach() {
      if [ -n "$err_file" ]; then
        "$REAL_HDIUTIL" "$@" 2>"$err_file"
        rc=$?
        cat "$err_file" >&2
      else
        "$REAL_HDIUTIL" "$@"
        rc=$?
      fi
      return "$rc"
    }

    is_resource_busy() {
      if [ "$1" -eq 16 ]; then
        return 0
      fi
      if [ -n "$err_file" ] && grep -qi "Resource busy" "$err_file"; then
        return 0
      fi
      return 1
    }

    run_detach "$@"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      exit 0
    fi

    for arg in "$@"; do
      if [ "$arg" = "-force" ]; then
        exit "$rc"
      fi
    done

    if ! is_resource_busy "$rc"; then
      exit "$rc"
    fi

    sleep 1
    run_detach "$@"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      exit 0
    fi

    if ! is_resource_busy "$rc"; then
      exit "$rc"
    fi

    sleep 1
    if [ -n "$err_file" ]; then
      rm -f "$err_file"
    fi
    exec "$REAL_HDIUTIL" "$@" -force
    """

    public func createSandbox(under sandboxesBaseURL: URL, runID: String) throws -> SandboxLayout {
        let rootURL = try StorageManager.resolvedPath(
            forRunID: runID,
            under: sandboxesBaseURL,
            isDirectory: true
        )
        let layout = SandboxLayout(rootURL: rootURL, runID: runID)
        let fm = FileManager.default
        for directory in layout.allDirectories {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let hdiutilShimURL = layout.binURL.appendingPathComponent("hdiutil", isDirectory: false)
        try Data((Self.hdiutilShimScript + "\n").utf8).write(to: hdiutilShimURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hdiutilShimURL.path)
        return layout
    }

    /// 允许透传到沙箱的基础宿主机环境变量白名单（严禁包含 SSH_AUTH_SOCK、云凭据、各类 Token 或 DYLD_*）。
    public static let allowedBaseEnvironmentKeys: Set<String> = [
        "USER",
        "LOGNAME",
        "SHELL",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "TERM",
        "COLORTERM",
        "DEVELOPER_DIR",
        "SDKROOT",
        "TOOLCHAIN_DIR",
        "MACOSX_DEPLOYMENT_TARGET",
        "XPC_FLAGS",
        "XPC_SERVICE_NAME",
        "__CF_USER_TEXT_ENCODING",
        "COMMAND_MODE",
        "TZ",
        "CI"
    ]

    /// 允许透传到沙箱的安全开发工具链与自定义证书环境变量白名单（不含云凭据、Token 或动态库注入变量）。
    public static let allowedToolchainEnvironmentKeys: Set<String> = [
        "JAVA_HOME",
        "ANDROID_HOME",
        "ANDROID_SDK_ROOT",
        "GRADLE_HOME",
        "GRADLE_USER_HOME",
        "NODE_EXTRA_CA_CERTS",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "REQUESTS_CA_BUNDLE",
        "CURL_CA_BUNDLE",
        "GOPATH",
        "GOROOT",
        "NVM_DIR",
        "PYENV_ROOT",
        "RBENV_ROOT"
    ]

    /// 禁止被自定义环境变量覆盖的受保护沙箱与安全变量名（大小写不敏感匹配）。
    public static let protectedEnvironmentKeys: Set<String> = [
        "HOME",
        "TMPDIR",
        "TEMP",
        "TMP",
        "RUNNER_TEMP",
        "ACTIONS_RUNNER_EPHEMERAL_SANDBOX",
        "PATH",
        "ACTIONS_RUNNER_INPUT_TOKEN",
        "GITHUB_TOKEN",
        "SSH_AUTH_SOCK"
    ]

    /// 受保护的安全变量前缀（严禁动态库注入类变量）。
    public static let protectedEnvironmentPrefixes: [String] = [
        "DYLD_",
        "LD_"
    ]

    /// 判断环境变量名是否属于受保护的沙箱/安全变量。
    public static func isProtectedEnvironmentKey(_ rawKey: String) -> Bool {
        let upper = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if protectedEnvironmentKeys.contains(upper) {
            return true
        }
        return protectedEnvironmentPrefixes.contains { upper.hasPrefix($0) }
    }

    /// 校验自定义环境变量名是否合法；合法返回 `nil`，否则返回面向用户的中文错误提示。
    public static func validateCustomEnvironmentKey(_ rawKey: String) -> String? {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "环境变量名不能为空。"
        }
        if rawKey != trimmed {
            return "环境变量名首尾不能包含空白字符。"
        }
        guard let first = trimmed.unicodeScalars.first else {
            return "环境变量名不能为空。"
        }
        let isValidFirst = (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard isValidFirst else {
            return "环境变量名必须以英文字母或下划线（_）开头。"
        }
        for scalar in trimmed.unicodeScalars.dropFirst() {
            let valid = (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "_"
            if !valid {
                return "环境变量名仅允许包含英文字母、数字与下划线（_）。"
            }
        }
        if isProtectedEnvironmentKey(trimmed) {
            return "变量“\(trimmed)”属于受保护的沙箱或系统安全变量，禁止自定义覆盖。"
        }
        return nil
    }

    public func buildEnvironment(
        for layout: SandboxLayout,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        persistentCache: PersistentCacheContext? = nil,
        proxyConfiguration: ProxyConfiguration = ProxyConfiguration(),
        proxyPassword: String? = nil,
        customEnvironmentVariables: [CustomEnvironmentEntry] = [],
        secretValues: [UUID: String] = [:]
    ) -> [String: String] {
        var env: [String: String] = [:]

        // 1. 基础白名单宿主机环境变量
        for key in Self.allowedBaseEnvironmentKeys {
            if let value = baseEnvironment[key], !value.isEmpty {
                env[key] = value
            }
        }

        // 2. 安全工具链与证书环境变量透传
        for key in Self.allowedToolchainEnvironmentKeys {
            if let value = baseEnvironment[key], !value.isEmpty {
                env[key] = value
            }
        }

        let originalHome = baseEnvironment["HOME"]

        // 3. 沙箱隔离与托管型持久化缓存目录映射
        // 隔离 HOME，防止 actions（如 pnpm/action-setup）或 CLI 写入宿主 /Users/<user>
        env["HOME"] = layout.homeURL.path

        // 隔离临时目录
        env["TMPDIR"] = layout.tmpURL.path
        env["TEMP"] = layout.tmpURL.path
        env["TMP"] = layout.tmpURL.path
        env["RUNNER_TEMP"] = layout.tmpURL.path

        let toolCacheURL = persistentCache?.directoryURL(for: .toolCache) ?? layout.runnerToolCacheURL
        let swiftPMURL = persistentCache?.directoryURL(for: .swiftPM) ?? layout.swiftPMCacheURL
        let cargoURL = persistentCache?.directoryURL(for: .cargo) ?? layout.cargoHomeURL
        let rustupURL = persistentCache?.directoryURL(for: .rustup) ?? layout.rustupHomeURL
        let npmURL = persistentCache?.directoryURL(for: .npm) ?? layout.npmCacheURL
        let pnpmURL = persistentCache?.directoryURL(for: .pnpm) ?? layout.pnpmHomeURL
        let xdgCacheURL = persistentCache?.directoryURL(for: .xdgCache) ?? layout.xdgCacheHomeURL
        let clangURL = persistentCache?.directoryURL(for: .clang) ?? layout.clangModuleCacheURL
        let derivedDataURL = persistentCache?.directoryURL(for: .derivedData) ?? layout.derivedDataURL

        env["RUNNER_TOOL_CACHE"] = toolCacheURL.path
        env["AGENT_TOOLSDIRECTORY"] = toolCacheURL.path

        env["XDG_CACHE_HOME"] = xdgCacheURL.path
        env["XDG_DATA_HOME"] = layout.xdgDataHomeURL.path
        env["XDG_CONFIG_HOME"] = layout.xdgConfigHomeURL.path
        env["PNPM_HOME"] = pnpmURL.path
        env["npm_config_cache"] = npmURL.path

        env["CARGO_HOME"] = cargoURL.path
        env["RUSTUP_HOME"] = rustupURL.path

        env["SWIFTPM_CACHE_PATH"] = swiftPMURL.path
        env["CLANG_MODULE_CACHE_PATH"] = clangURL.path
        env["DERIVED_DATA_PATH"] = derivedDataURL.path
        env["OBJROOT"] = derivedDataURL.appendingPathComponent("obj", isDirectory: true).path
        env["SYMROOT"] = derivedDataURL.appendingPathComponent("sym", isDirectory: true).path
        env["ACTIONS_RUNNER_EPHEMERAL_SANDBOX"] = layout.rootURL.path

        // 构造 PATH：沙箱工具目录与当前生效的 pnpm/cargo bin 优先，随后追加原有 PATH 与宿主预装工具目录
        env["PATH"] = buildPath(
            for: layout,
            pnpmHomeURL: pnpmURL,
            cargoHomeURL: cargoURL,
            existingPath: baseEnvironment["PATH"],
            originalHome: originalHome
        )

        // 4. 代理配置（大小写完整注入 HTTP_PROXY/http_proxy、HTTPS_PROXY/https_proxy、NO_PROXY/no_proxy）
        applyProxyEnvironment(
            to: &env,
            configuration: proxyConfiguration,
            proxyPassword: proxyPassword,
            baseEnvironment: baseEnvironment
        )

        // 5. 自定义环境变量（严格拦截受保护沙箱/安全变量覆盖）
        for entry in customEnvironmentVariables where entry.isEnabled {
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.validateCustomEnvironmentKey(key) == nil else {
                continue
            }
            let resolvedValue: String?
            if entry.isSecret {
                resolvedValue = secretValues[entry.id]
            } else {
                resolvedValue = entry.value
            }
            if let resolvedValue {
                env[key] = resolvedValue
            }
        }

        return env
    }

    private func applyProxyEnvironment(
        to env: inout [String: String],
        configuration: ProxyConfiguration,
        proxyPassword: String?,
        baseEnvironment: [String: String]
    ) {
        let allProxyKeys = ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy"]
        for key in allProxyKeys {
            env.removeValue(forKey: key)
        }

        switch configuration.mode {
        case .direct:
            return
        case .manual:
            if let httpURL = ProxyConfiguration.buildProxyURLString(
                raw: configuration.httpProxy,
                username: configuration.username,
                password: proxyPassword
            ) {
                env["HTTP_PROXY"] = httpURL
                env["http_proxy"] = httpURL
            }
            if let httpsURL = ProxyConfiguration.buildProxyURLString(
                raw: configuration.httpsProxy,
                username: configuration.username,
                password: proxyPassword
            ) {
                env["HTTPS_PROXY"] = httpsURL
                env["https_proxy"] = httpsURL
            }
            let cleanNoProxy = configuration.noProxy.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanNoProxy.isEmpty {
                env["NO_PROXY"] = cleanNoProxy
                env["no_proxy"] = cleanNoProxy
            }
        case .system:
            if let systemProxies = Self.readSystemProxyVariables() {
                if let http = systemProxies.http, !http.isEmpty {
                    env["HTTP_PROXY"] = http
                    env["http_proxy"] = http
                }
                if let https = systemProxies.https, !https.isEmpty {
                    env["HTTPS_PROXY"] = https
                    env["https_proxy"] = https
                }
                if let noProxy = systemProxies.noProxy, !noProxy.isEmpty {
                    env["NO_PROXY"] = noProxy
                    env["no_proxy"] = noProxy
                }
            }
            // 若系统代理未配置对应项，则透传宿主机已有的代理环境变量（保持大小写完整）
            if env["HTTP_PROXY"] == nil,
               let hostHTTP = firstNonEmpty(baseEnvironment["HTTP_PROXY"], baseEnvironment["http_proxy"]) {
                env["HTTP_PROXY"] = hostHTTP
                env["http_proxy"] = hostHTTP
            }
            if env["HTTPS_PROXY"] == nil,
               let hostHTTPS = firstNonEmpty(baseEnvironment["HTTPS_PROXY"], baseEnvironment["https_proxy"]) {
                env["HTTPS_PROXY"] = hostHTTPS
                env["https_proxy"] = hostHTTPS
            }
            if env["NO_PROXY"] == nil,
               let hostNoProxy = firstNonEmpty(baseEnvironment["NO_PROXY"], baseEnvironment["no_proxy"]) {
                env["NO_PROXY"] = hostNoProxy
                env["no_proxy"] = hostNoProxy
            }
        }
    }

    private func firstNonEmpty(_ first: String?, _ second: String?) -> String? {
        if let first, !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return first
        }
        if let second, !second.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return second
        }
        return nil
    }

    private static func readSystemProxyVariables() -> (http: String?, https: String?, noProxy: String?)? {
        #if os(macOS) && canImport(CFNetwork)
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        var http: String?
        if let enabled = settings[kCFNetworkProxiesHTTPEnable as String] as? NSNumber, enabled.boolValue,
           let host = settings[kCFNetworkProxiesHTTPProxy as String] as? String, !host.isEmpty {
            if let port = settings[kCFNetworkProxiesHTTPPort as String] as? NSNumber, port.intValue > 0 {
                http = "http://\(host):\(port.intValue)"
            } else {
                http = "http://\(host)"
            }
        }
        var https: String?
        if let enabled = settings[kCFNetworkProxiesHTTPSEnable as String] as? NSNumber, enabled.boolValue,
           let host = settings[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty {
            if let port = settings[kCFNetworkProxiesHTTPSPort as String] as? NSNumber, port.intValue > 0 {
                https = "http://\(host):\(port.intValue)"
            } else {
                https = "http://\(host)"
            }
        }
        var noProxy: String?
        if let exceptions = settings[kCFNetworkProxiesExceptionsList as String] as? [String], !exceptions.isEmpty {
            noProxy = exceptions.joined(separator: ",")
        }
        guard http != nil || https != nil || noProxy != nil else { return nil }
        return (http, https, noProxy)
        #else
        return nil
        #endif
    }

    private func buildPath(
        for layout: SandboxLayout,
        pnpmHomeURL: URL,
        cargoHomeURL: URL,
        existingPath: String?,
        originalHome: String?
    ) -> String {
        let fm = FileManager.default
        var ordered: [String] = []
        var seen: Set<String> = []

        func appendIfNeeded(_ entry: String) {
            guard !entry.isEmpty, !seen.contains(entry) else { return }
            seen.insert(entry)
            ordered.append(entry)
        }

        appendIfNeeded(layout.binURL.path)
        appendIfNeeded(pnpmHomeURL.path)
        appendIfNeeded(cargoHomeURL.appendingPathComponent("bin", isDirectory: true).path)
        appendIfNeeded(layout.pnpmHomeURL.path)
        appendIfNeeded(layout.cargoHomeURL.appendingPathComponent("bin", isDirectory: true).path)

        if let existingPath, !existingPath.isEmpty {
            for component in existingPath.split(separator: ":").map(String.init) {
                appendIfNeeded(component)
            }
        } else {
            for fallback in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
                appendIfNeeded(fallback)
            }
        }

        if let originalHome, !originalHome.isEmpty {
            let userCargoBin = URL(fileURLWithPath: originalHome)
                .appendingPathComponent(".cargo/bin", isDirectory: true).path
            if fm.fileExists(atPath: userCargoBin) {
                appendIfNeeded(userCargoBin)
            }
        }

        for systemToolDir in ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"] {
            if fm.fileExists(atPath: systemToolDir) {
                appendIfNeeded(systemToolDir)
            }
        }

        return ordered.joined(separator: ":")
    }
}
