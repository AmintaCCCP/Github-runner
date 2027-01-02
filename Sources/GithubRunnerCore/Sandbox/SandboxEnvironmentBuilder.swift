import Foundation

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

    public func buildEnvironment(
        for layout: SandboxLayout,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in Self.allowedBaseEnvironmentKeys {
            if let value = baseEnvironment[key], !value.isEmpty {
                env[key] = value
            }
        }
        let originalHome = baseEnvironment["HOME"]

        // Isolate HOME so actions (e.g. pnpm/action-setup defaulting to ~/setup-pnpm)
        // and CLI tools write inside the per-run Seatbelt sandbox instead of /Users/<user>.
        env["HOME"] = layout.homeURL.path

        // Isolate temporary directories
        env["TMPDIR"] = layout.tmpURL.path
        env["TEMP"] = layout.tmpURL.path
        env["TMP"] = layout.tmpURL.path

        // Isolate GitHub Actions runner temp and tool cache directories
        env["RUNNER_TEMP"] = layout.tmpURL.path
        env["RUNNER_TOOL_CACHE"] = layout.runnerToolCacheURL.path
        env["AGENT_TOOLSDIRECTORY"] = layout.runnerToolCacheURL.path

        // Isolate XDG and JS package manager caches/configs inside the per-run home
        env["XDG_CACHE_HOME"] = layout.xdgCacheHomeURL.path
        env["XDG_DATA_HOME"] = layout.xdgDataHomeURL.path
        env["XDG_CONFIG_HOME"] = layout.xdgConfigHomeURL.path
        env["PNPM_HOME"] = layout.pnpmHomeURL.path
        env["npm_config_cache"] = layout.npmCacheURL.path

        // Isolate Rust/Cargo writable homes inside the sandbox while keeping pre-installed
        // toolchain binaries (e.g. ~/.cargo/bin, Homebrew) discoverable on PATH.
        env["CARGO_HOME"] = layout.cargoHomeURL.path
        env["RUSTUP_HOME"] = layout.rustupHomeURL.path

        // Isolate Swift/Xcode build caches
        env["SWIFTPM_CACHE_PATH"] = layout.swiftPMCacheURL.path
        env["CLANG_MODULE_CACHE_PATH"] = layout.clangModuleCacheURL.path
        env["DERIVED_DATA_PATH"] = layout.derivedDataURL.path
        env["OBJROOT"] = layout.derivedDataURL.appendingPathComponent("obj", isDirectory: true).path
        env["SYMROOT"] = layout.derivedDataURL.appendingPathComponent("sym", isDirectory: true).path
        env["ACTIONS_RUNNER_EPHEMERAL_SANDBOX"] = layout.rootURL.path

        // Construct PATH: sandbox-local tool bins first, then existing PATH, then any
        // pre-installed user cargo/Homebrew bin directories that exist on disk.
        env["PATH"] = buildPath(
            for: layout,
            existingPath: baseEnvironment["PATH"],
            originalHome: originalHome
        )

        return env
    }

    private func buildPath(
        for layout: SandboxLayout,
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
