// swift-tools-version: 5.10
import PackageDescription

var products: [Product] = [
    .library(
        name: "GithubRunnerCore",
        targets: ["GithubRunnerCore"]
    )
]

var targets: [Target] = [
    .target(
        name: "GithubRunnerCore",
        path: "Sources/GithubRunnerCore"
    ),
    .testTarget(
        name: "GithubRunnerCoreTests",
        dependencies: ["GithubRunnerCore"],
        path: "Tests/GithubRunnerCoreTests"
    )
]

#if os(macOS)
products.append(
    .executable(
        name: "GithubRunnerApp",
        targets: ["GithubRunnerApp"]
    )
)
targets.append(
    .executableTarget(
        name: "GithubRunnerApp",
        dependencies: ["GithubRunnerCore"],
        path: "Sources/GithubRunnerApp"
    )
)
#endif

let package = Package(
    name: "GithubRunner",
    platforms: [
        .macOS(.v14)
    ],
    products: products,
    targets: targets
)
