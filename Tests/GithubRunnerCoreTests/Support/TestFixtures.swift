import Foundation
@testable import GithubRunnerCore

/// 跨测试套件共享的夹具工厂，统一构建仓库模型与临时存储目录。
enum TestFixtures {
    static func makeRepository(
        id: Int = 1,
        owner: String = "acme",
        name: String = "demo",
        isPrivate: Bool = false,
        defaultBranch: String = "main"
    ) -> Repository {
        Repository(
            id: id,
            name: name,
            fullName: "\(owner)/\(name)",
            owner: RepositoryOwner(login: owner),
            isPrivate: isPrivate,
            defaultBranch: defaultBranch,
            htmlURL: URL(string: "https://github.com/\(owner)/\(name)")!
        )
    }

    static func makeTempDirectory(prefix: String = "GithubRunnerTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeStorageManager(baseURL: URL) -> StorageManager {
        StorageManager(paths: AppStoragePaths(baseURL: baseURL))
    }

    static func fakeToken(prefix: String, suffix: String) -> String {
        "\(prefix)_\(suffix)"
    }
}
