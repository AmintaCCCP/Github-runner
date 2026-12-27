import Foundation

public struct SandboxLayout: Equatable, Sendable {
    public let runID: String
    public let rootURL: URL
    public let workURL: URL
    public let tmpURL: URL
    public let swiftPMCacheURL: URL
    public let clangModuleCacheURL: URL
    public let derivedDataURL: URL
    public let runnerWorkingURL: URL
    public let seatbeltProfileURL: URL

    public init(rootURL: URL, runID: String) {
        self.runID = runID
        self.rootURL = rootURL
        self.workURL = rootURL.appendingPathComponent("work", isDirectory: true)
        self.tmpURL = rootURL.appendingPathComponent("tmp", isDirectory: true)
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
            workURL,
            tmpURL,
            swiftPMCacheURL,
            clangModuleCacheURL,
            derivedDataURL,
            runnerWorkingURL
        ]
    }
}

public struct SandboxEnvironmentBuilder: Sendable {
    public init() {}

    public func createSandbox(under sandboxesBaseURL: URL, runID: String) throws -> SandboxLayout {
        let rootURL = sandboxesBaseURL.appendingPathComponent(runID, isDirectory: true)
        let layout = SandboxLayout(rootURL: rootURL, runID: runID)
        let fm = FileManager.default
        for directory in layout.allDirectories {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return layout
    }

    public func buildEnvironment(
        for layout: SandboxLayout,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = baseEnvironment
        env["TMPDIR"] = layout.tmpURL.path
        env["TEMP"] = layout.tmpURL.path
        env["TMP"] = layout.tmpURL.path
        env["SWIFTPM_CACHE_PATH"] = layout.swiftPMCacheURL.path
        env["XDG_CACHE_HOME"] = layout.rootURL.appendingPathComponent("caches", isDirectory: true).path
        env["CLANG_MODULE_CACHE_PATH"] = layout.clangModuleCacheURL.path
        env["DERIVED_DATA_PATH"] = layout.derivedDataURL.path
        env["OBJROOT"] = layout.derivedDataURL.appendingPathComponent("obj", isDirectory: true).path
        env["SYMROOT"] = layout.derivedDataURL.appendingPathComponent("sym", isDirectory: true).path
        env["ACTIONS_RUNNER_EPHEMERAL_SANDBOX"] = layout.rootURL.path
        return env
    }
}
