import XCTest
@testable import GithubRunnerCore

final class WorkflowAnalyzerAndPatcherTests: XCTestCase {
    private let analyzer = WorkflowAnalyzer()
    private let patcher = WorkflowPatcher()

    func testDetectsAndPatchesScalarMacOSJobIdempotently() {
        let yaml = """
        name: CI
        on: [push, pull_request]

        jobs:
          lint:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v4

          build-mac:
            needs: lint
            runs-on: macos-15
            steps:
              - uses: actions/checkout@v4
              - run: swift test
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.isAlreadyManaged)
        XCTAssertEqual(analysis.macOSJobs.count, 1)
        XCTAssertEqual(analysis.macOSJobs[0].jobName, "build-mac")
        XCTAssertEqual(analysis.macOSJobs[0].originalRunsOn, "macos-15")
        XCTAssertFalse(analysis.macOSJobs[0].isMatrix)

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/ci.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["build-mac"])
        XCTAssertTrue(patchResult.patchedContent.contains("# managed-by: github-local-runner"))
        XCTAssertTrue(patchResult.patchedContent.contains("resolve-macos-runner:"))
        XCTAssertTrue(patchResult.patchedContent.contains("vars.LOCAL_RUNNER_ENABLED"))
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, lint]"))
        XCTAssertTrue(patchResult.patchedContent.contains("|| 'macos-15'"))
        // Unrelated Linux job remains untouched
        XCTAssertTrue(patchResult.patchedContent.contains("runs-on: ubuntu-latest"))
        XCTAssertTrue(patchResult.diff.contains("--- a/.github/workflows/ci.yml"))
        XCTAssertTrue(patchResult.diff.contains("+++ b/.github/workflows/ci.yml"))

        // Idempotency: patching already-patched YAML yields no changes
        let secondPass = patcher.patch(yaml: patchResult.patchedContent, workflowPath: ".github/workflows/ci.yml")
        XCTAssertFalse(secondPass.changed)
        XCTAssertEqual(secondPass.patchedContent, patchResult.patchedContent)
        XCTAssertEqual(secondPass.diff, "")

        let postAnalysis = analyzer.analyze(yaml: patchResult.patchedContent)
        XCTAssertTrue(postAnalysis.isAlreadyManaged)
    }

    func testDetectsAndPatchesMatrixMacOSWorkflowPreservingNonMacTargets() {
        let yaml = """
        name: Cross-Platform
        on: push
        jobs:
          test:
            strategy:
              matrix:
                os: [ubuntu-latest, macos-14]
            runs-on: ${{ matrix.os }}
            steps:
              - run: echo hello
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertEqual(analysis.macOSJobs.count, 1)
        XCTAssertTrue(analysis.macOSJobs[0].isMatrix)
        XCTAssertEqual(analysis.macOSJobs[0].matrixVariable, "matrix.os")

        let result = patcher.patch(yaml: yaml)
        XCTAssertTrue(result.changed)
        XCTAssertTrue(result.patchedContent.contains("needs: resolve-macos-runner"))
        XCTAssertTrue(result.patchedContent.contains("startsWith(matrix.os, 'macos')"))
        XCTAssertTrue(result.patchedContent.contains("|| matrix.os"))
    }

    func testDetectsInlineArrayMacOSLabel() {
        let yaml = """
        name: Array Runner
        on: push
        jobs:
          mac-job:
            needs: [prep, lint]
            runs-on: [macos-latest]
            steps:
              - run: swift build
        """

        let result = patcher.patch(yaml: yaml)
        XCTAssertTrue(result.changed)
        XCTAssertTrue(result.patchedContent.contains("needs: [resolve-macos-runner, prep, lint]"))
        XCTAssertTrue(result.patchedContent.contains("fromJSON('[\"macos-latest\"]')"))
    }

    func testIgnoresLinuxOnlyWorkflow() {
        let yaml = """
        name: Linux Only
        on: push
        jobs:
          test:
            runs-on: ubuntu-latest
            steps:
              - run: echo ok
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.hasMacOSJobs)
        let result = patcher.patch(yaml: yaml)
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.patchedContent, yaml)
    }

    func testDetectsAndPatchesPaprDynamicMatrixWithMacOSAndXcodeTargets() {
        let yaml = """
        name: Build
        on: [push, pull_request]

        jobs:
          plan:
            runs-on: ubuntu-latest
            outputs:
              macos_targets: ${{ steps.plan.outputs.macos_targets }}
              linux_targets: ${{ steps.plan.outputs.linux_targets }}
            steps:
              - id: plan
                run: |
                  echo 'macos_targets=["macos-15","macos-26","macos-15-intel","macos-26-intel","xcode-27"]' >> "$GITHUB_OUTPUT"
                  echo 'linux_targets=["ubuntu-latest"]' >> "$GITHUB_OUTPUT"

          select-macos-runner:
            needs: plan
            uses: ./.github/workflows/macos-runner-probe.yml
            with:
              candidates: ${{ needs.plan.outputs.macos_targets }}

          build-linux:
            needs: plan
            strategy:
              matrix:
                include: ${{ fromJSON(needs.plan.outputs.linux_targets) }}
            runs-on: ${{ matrix.platform }}
            steps:
              - run: echo linux

          build-macos:
            needs: [plan, select-macos-runner]
            strategy:
              fail-fast: false
              matrix:
                include: ${{ fromJSON(needs.select-macos-runner.outputs.macos) }}
            runs-on: ${{ matrix.platform }}
            steps:
              - uses: actions/checkout@v4
              - run: swift build

          release-macos:
            needs:
              - plan
              - select-macos-runner
            strategy:
              matrix:
                include: ${{ fromJSON(needs.select-macos-runner.outputs.macos) }}
            runs-on: ${{ matrix.platform }}
            steps:
              - run: swift build -c release
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.isAlreadyManaged)
        XCTAssertEqual(analysis.macOSJobs.map(\.jobName), ["build-macos", "release-macos"])
        XCTAssertTrue(analysis.macOSJobs.allSatisfy { $0.isMatrix && $0.matrixVariable == "matrix.platform" })

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/build.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["build-macos", "release-macos"])
        XCTAssertTrue(patchResult.patchedContent.contains("resolve-macos-runner:"))
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, plan, select-macos-runner]"))
        XCTAssertTrue(patchResult.patchedContent.contains("      - resolve-macos-runner\n      - plan\n      - select-macos-runner"))
        XCTAssertTrue(
            patchResult.patchedContent.contains(
                "(startsWith(matrix.platform, 'macos') || startsWith(matrix.platform, 'xcode'))"
            )
        )
        XCTAssertTrue(patchResult.patchedContent.contains("|| matrix.platform }}"))
        // Linux dynamic matrix job remains untouched
        XCTAssertTrue(patchResult.patchedContent.contains("  build-linux:\n    needs: plan\n    strategy:\n      matrix:\n        include: ${{ fromJSON(needs.plan.outputs.linux_targets) }}\n    runs-on: ${{ matrix.platform }}"))

        // Idempotency
        let secondPass = patcher.patch(yaml: patchResult.patchedContent, workflowPath: ".github/workflows/build.yml")
        XCTAssertFalse(secondPass.changed)
        XCTAssertEqual(secondPass.patchedContent, patchResult.patchedContent)
        XCTAssertEqual(secondPass.diff, "")

        let postAnalysis = analyzer.analyze(yaml: patchResult.patchedContent)
        XCTAssertTrue(postAnalysis.isAlreadyManaged)
    }

    func testIgnoresReusableProbeWorkflowWithInputsRunner() {
        let yaml = """
        name: macOS Runner Probe
        on:
          workflow_call:
            inputs:
              runner:
                required: true
                type: string
            outputs:
              macos:
                value: ${{ jobs.probe-macos.outputs.available }}

        jobs:
          probe-macos:
            runs-on: ${{ inputs.runner }}
            steps:
              - run: echo "runner available"
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.hasMacOSJobs)
        XCTAssertTrue(analysis.macOSJobs.isEmpty)

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/macos-runner-probe.yml")
        XCTAssertFalse(patchResult.changed)
        XCTAssertEqual(patchResult.patchedContent, yaml)
        XCTAssertTrue(patchResult.patchedJobNames.isEmpty)
    }

    func testDetectsAndPatchesGithubStarsManagerNeedsOutputAndPreservesFallbackJob() {
        let yaml = """
        name: Build Desktop
        on: [push, pull_request]

        jobs:
          scope:
            runs-on: ubuntu-latest
            outputs:
              macos_primary: ${{ steps.scope.outputs.macos_primary }}
              macos_fallback: ${{ steps.scope.outputs.macos_fallback }}
            steps:
              - id: scope
                run: |
                  echo "macos_primary=macos-15" >> "$GITHUB_OUTPUT"
                  echo "macos_fallback=macos-14" >> "$GITHUB_OUTPUT"

          build-macos:
            needs: scope
            continue-on-error: true
            runs-on: ${{ needs.scope.outputs.macos_primary }}
            steps:
              - uses: actions/checkout@v4
              - run: swift build

          build-macos-fallback:
            needs: [scope, build-macos]
            if: needs.build-macos.outcome == 'failure'
            runs-on: ${{ needs.scope.outputs.macos_fallback }}
            steps:
              - uses: actions/checkout@v4
              - run: swift build
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.isAlreadyManaged)
        XCTAssertEqual(analysis.macOSJobs.count, 1)
        XCTAssertEqual(analysis.macOSJobs[0].jobName, "build-macos")
        XCTAssertFalse(analysis.macOSJobs[0].isMatrix)
        XCTAssertEqual(analysis.macOSJobs[0].needsOutputExpression, "needs.scope.outputs.macos_primary")

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/build-desktop.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["build-macos"])
        XCTAssertTrue(patchResult.patchedContent.contains("resolve-macos-runner:"))
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, scope]"))
        XCTAssertTrue(
            patchResult.patchedContent.contains(
                "runs-on: ${{ needs.resolve-macos-runner.outputs.use_local == 'true' && fromJSON('[\"self-hosted\", \"macOS\", \"local-mac-runner\"]') || needs.scope.outputs.macos_primary }}"
            )
        )
        // Fallback job must remain untouched as a cloud-fallback safety net
        XCTAssertTrue(
            patchResult.patchedContent.contains(
                "  build-macos-fallback:\n    needs: [scope, build-macos]\n    if: needs.build-macos.outcome == 'failure'\n    runs-on: ${{ needs.scope.outputs.macos_fallback }}"
            )
        )

        // Idempotency
        let secondPass = patcher.patch(yaml: patchResult.patchedContent, workflowPath: ".github/workflows/build-desktop.yml")
        XCTAssertFalse(secondPass.changed)
        XCTAssertEqual(secondPass.patchedContent, patchResult.patchedContent)
        XCTAssertEqual(secondPass.diff, "")

        let postAnalysis = analyzer.analyze(yaml: patchResult.patchedContent)
        XCTAssertTrue(postAnalysis.isAlreadyManaged)
        XCTAssertEqual(postAnalysis.macOSJobs.map(\.jobName), ["build-macos"])
    }

    func testRealWorkflowFixturePaprBuildLeavesLinuxWindowsBuildUntouchedAndPatchesOnlyBuildMacOS() {
        let yaml = """
        name: Build
        on:
          push:
            branches: ["**", "!stitch/pr-assets"]
          workflow_dispatch:

        jobs:
          frontend:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

          plan:
            runs-on: ubuntu-latest
            outputs:
              matrix: ${{ steps.pick.outputs.matrix }}
              macos_targets: ${{ steps.pick.outputs.macos_targets }}
            steps:
              - id: pick
                run: |
                  mac='[{"target":"aarch64-apple-darwin","candidates":["macos-15","macos-26","xcode-27"]}]'
                  non_mac='[{"platform":"ubuntu-22.04"},{"platform":"windows-latest"}]'
                  echo "matrix=$non_mac" >> "$GITHUB_OUTPUT"
                  echo "macos_targets=$mac" >> "$GITHUB_OUTPUT"

          build:
            needs: [plan, frontend]
            if: needs.plan.outputs.matrix != '[]'
            strategy:
              fail-fast: false
              matrix:
                include: ${{ fromJSON(needs.plan.outputs.matrix) }}
            runs-on: ${{ matrix.platform }}
            steps: &desktop-steps
              - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

          select-macos-runner:
            needs: [plan]
            if: needs.plan.outputs.macos_targets != '[]'
            runs-on: ubuntu-latest
            outputs:
              macos: ${{ steps.select.outputs.macos }}
            steps:
              - id: select
                run: echo "macos=[]" >> "$GITHUB_OUTPUT"

          build-macos:
            needs: [select-macos-runner, frontend]
            if: needs.select-macos-runner.outputs.macos != '' && needs.select-macos-runner.outputs.macos != '[]'
            strategy:
              fail-fast: false
              matrix:
                include: ${{ fromJSON(needs.select-macos-runner.outputs.macos) }}
            runs-on: ${{ matrix.platform }}
            steps: *desktop-steps
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.isAlreadyManaged)
        XCTAssertEqual(analysis.macOSJobs.map(\.jobName), ["build-macos"])

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/build.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["build-macos"])
        // Linux/Windows `build` job must remain completely untouched
        XCTAssertTrue(
            patchResult.patchedContent.contains(
                "  build:\n    needs: [plan, frontend]\n    if: needs.plan.outputs.matrix != '[]'\n    strategy:\n      fail-fast: false\n      matrix:\n        include: ${{ fromJSON(needs.plan.outputs.matrix) }}\n    runs-on: ${{ matrix.platform }}"
            )
        )
        // `build-macos` gets resolve-macos-runner wired cleanly while keeping its `if:` and `*desktop-steps`
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, select-macos-runner, frontend]"))
        XCTAssertTrue(patchResult.patchedContent.contains("if: needs.select-macos-runner.outputs.macos != '' && needs.select-macos-runner.outputs.macos != '[]'"))
        XCTAssertTrue(patchResult.patchedContent.contains("steps: *desktop-steps"))
        XCTAssertFalse(resolverJobSnippet(from: patchResult.patchedContent).contains("uses:"))

        let secondPass = patcher.patch(yaml: patchResult.patchedContent, workflowPath: ".github/workflows/build.yml")
        XCTAssertFalse(secondPass.changed)
    }

    func testRealWorkflowFixturePaprReleasePreservesDownstreamNeedsAndPinning() {
        let yaml = """
        name: Release
        on:
          push:
            tags: ["v*"]

        jobs:
          frontend:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

          release:
            needs: frontend
            strategy:
              matrix:
                include:
                  - platform: ubuntu-22.04
                    os: linux
                  - platform: windows-latest
                    os: windows
            runs-on: ${{ matrix.platform }}
            steps:
              - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

          select-macos-runner:
            runs-on: ubuntu-latest
            outputs:
              macos: ${{ steps.select.outputs.macos }}
            steps:
              - id: select
                run: echo "macos=[]" >> "$GITHUB_OUTPUT"

          release-macos:
            needs: [frontend, select-macos-runner]
            if: needs.select-macos-runner.outputs.macos != '' && needs.select-macos-runner.outputs.macos != '[]'
            strategy:
              matrix:
                include: ${{ fromJSON(needs.select-macos-runner.outputs.macos) }}
            runs-on: ${{ matrix.platform }}
            steps:
              - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

          finalize-appimage:
            needs: [frontend, release, release-macos]
            runs-on: ubuntu-22.04
            steps:
              - run: echo finalize

          publish-integrity:
            needs: [frontend, finalize-appimage]
            runs-on: ubuntu-latest
            steps:
              - run: echo publish
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertEqual(analysis.macOSJobs.map(\.jobName), ["release-macos"])

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/release.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["release-macos"])
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, frontend, select-macos-runner]"))
        XCTAssertTrue(patchResult.patchedContent.contains("  finalize-appimage:\n    needs: [frontend, release, release-macos]"))
        XCTAssertTrue(patchResult.patchedContent.contains("  publish-integrity:\n    needs: [frontend, finalize-appimage]"))
        XCTAssertFalse(resolverJobSnippet(from: patchResult.patchedContent).contains("uses:"))
    }

    func testRealWorkflowFixturePaprMacOSRunnerProbeNotDetectedOrModified() {
        let yaml = """
        name: macOS Runner Pool Probe
        on:
          workflow_dispatch:
            inputs:
              runner:
                required: true
                type: choice
                options:
                  - macos-15
                  - macos-26
                  - xcode-27
                  - macos-15-intel
                  - macos-26-intel

        jobs:
          probe:
            name: Probe ${{ inputs.runner }}
            runs-on: ${{ inputs.runner }}
            timeout-minutes: 5
            steps:
              - run: uname -a
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.hasMacOSJobs)
        XCTAssertTrue(analysis.macOSJobs.isEmpty)

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/macos-runner-probe.yml")
        XCTAssertFalse(patchResult.changed)
        XCTAssertEqual(patchResult.patchedContent, yaml)
    }

    func testRealWorkflowFixtureGithubStarsManagerBuildDesktopPreservesFallbackAndGates() {
        let yaml = """
        name: Build Desktop
        on: [push, pull_request]

        jobs:
          scope:
            runs-on: ubuntu-24.04
            outputs:
              desktop: ${{ steps.scope.outputs.desktop }}
              macos_primary: ${{ steps.scope.outputs.macos_primary }}
              macos_fallback: ${{ steps.scope.outputs.macos_fallback }}
            steps:
              - id: scope
                run: echo "desktop=true" >> "$GITHUB_OUTPUT"

          web:
            needs: scope
            if: needs.scope.outputs.desktop == 'true'
            runs-on: ubuntu-24.04
            steps:
              - run: echo web

          build:
            needs: scope
            if: needs.scope.outputs.desktop == 'true'
            strategy:
              matrix:
                os: [ubuntu-24.04, windows-latest]
            runs-on: ${{ matrix.os }}
            steps:
              - run: echo desktop

          build-macos:
            needs: scope
            if: needs.scope.outputs.desktop == 'true'
            runs-on: ${{ needs.scope.outputs.macos_primary }}
            continue-on-error: true
            outputs:
              succeeded: ${{ steps.status.outputs.succeeded }}
            steps:
              - id: status
                run: echo "succeeded=true" >> "$GITHUB_OUTPUT"

          build-macos-fallback:
            needs: [scope, web, build-macos]
            if: >-
              always()
              && !cancelled()
              && needs.scope.outputs.desktop == 'true'
              && needs.web.result == 'success'
              && needs.build-macos.outputs.succeeded != 'true'
              && needs.scope.outputs.macos_fallback != ''
            runs-on: ${{ needs.scope.outputs.macos_fallback }}
            continue-on-error: false
            steps:
              - run: echo fallback

          desktop-status:
            needs: [scope, web, build, build-macos, build-macos-fallback]
            if: always() && !cancelled()
            runs-on: ubuntu-24.04
            steps:
              - run: echo gate

          release:
            needs: [scope, web, build, build-macos, build-macos-fallback]
            if: always() && !cancelled() && startsWith(github.ref, 'refs/tags/v') && needs.scope.result == 'success' && needs.web.result == 'success'
            runs-on: ubuntu-24.04
            steps:
              - run: echo release
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertEqual(analysis.macOSJobs.map(\.jobName), ["build-macos"])

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/build-desktop.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["build-macos"])
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, scope]"))
        XCTAssertTrue(patchResult.patchedContent.contains("runs-on: ${{ needs.resolve-macos-runner.outputs.use_local == 'true' && fromJSON('[\"self-hosted\", \"macOS\", \"local-mac-runner\"]') || needs.scope.outputs.macos_primary }}"))
        XCTAssertTrue(patchResult.patchedContent.contains("  build-macos-fallback:\n    needs: [scope, web, build-macos]\n    if: >-\n      always()\n      && !cancelled()\n      && needs.scope.outputs.desktop == 'true'\n      && needs.web.result == 'success'\n      && needs.build-macos.outputs.succeeded != 'true'\n      && needs.scope.outputs.macos_fallback != ''\n    runs-on: ${{ needs.scope.outputs.macos_fallback }}"))
        XCTAssertTrue(patchResult.patchedContent.contains("  desktop-status:\n    needs: [scope, web, build, build-macos, build-macos-fallback]\n    if: always() && !cancelled()"))
        XCTAssertTrue(patchResult.patchedContent.contains("  release:\n    needs: [scope, web, build, build-macos, build-macos-fallback]"))
        XCTAssertFalse(resolverJobSnippet(from: patchResult.patchedContent).contains("uses:"))
    }

    private func resolverJobSnippet(from yaml: String) -> String {
        let lines = yaml.components(separatedBy: .newlines)
        guard let start = lines.firstIndex(where: { $0.contains("resolve-macos-runner:") }) else {
            return ""
        }
        var snippet: [String] = [lines[start]]
        for line in lines[(start + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") && line.hasPrefix("  ") && !line.hasPrefix("    ") && trimmed.hasSuffix(":") {
                break
            }
            snippet.append(line)
        }
        return snippet.joined(separator: "\n")
    }

    func testWorkflowTakeoverServiceCreatesBranchCommitsAndOpensPR() async throws {
        let repo = Repository(
            id: 1,
            name: "demo",
            fullName: "acme/demo",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/demo")!
        )
        let workflowYAML = """
        name: Mac CI
        on: push
        jobs:
          build:
            runs-on: macos-15
            steps:
              - run: swift test
        """
        let workflow = DiscoveredWorkflow(
            repositoryFullName: "acme/demo",
            name: "mac-ci.yml",
            path: ".github/workflows/mac-ci.yml",
            sha: "blobsha123",
            content: workflowYAML,
            macOSJobs: [MacOSJobMatch(jobName: "build", originalRunsOn: "macos-15")],
            status: .unmanaged
        )

        let fakeAPI = FakeGitHubAPIClient()
        let service = WorkflowTakeoverService(apiClient: fakeAPI)
        let pr = try await service.createTakeoverPullRequest(repository: repo, workflow: workflow)

        XCTAssertEqual(pr.number, 99)
        XCTAssertEqual(fakeAPI.createdBranches, ["local-runner/enable-mac-ci"])
        XCTAssertEqual(fakeAPI.updatedFiles.count, 1)
        XCTAssertTrue(fakeAPI.updatedFiles[0].content.contains("resolve-macos-runner:"))
    }
}

final class FakeGitHubAPIClient: GitHubAPIClient, @unchecked Sendable {
    var variables: [String: String] = [:]
    var createdBranches: [String] = []
    var updatedFiles: [(path: String, content: String, branch: String)] = []
    var registrationTokenRequests = 0
    var removeTokenRequests = 0
    var deletedRunnerIDs: [Int] = []

    func validateToken() async throws -> GitHubUser {
        GitHubUser(id: 1, login: "acme")
    }

    func listRepositories(page: Int, perPage: Int) async throws -> [Repository] { [] }
    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] { [] }
    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem {
        GitHubContentItem(name: "ci.yml", path: path, sha: "abc", type: "file")
    }
    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] { [] }

    func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable? {
        guard let val = variables["\(owner)/\(repo):\(name)"] else { return nil }
        return ActionsVariable(name: name, value: val)
    }

    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws {
        variables["\(owner)/\(repo):\(name)"] = value
    }

    func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String {
        "basesha123"
    }

    func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws {
        createdBranches.append(branchName)
    }

    func updateFile(
        owner: String,
        repo: String,
        path: String,
        content: String,
        sha: String,
        branch: String,
        message: String
    ) async throws {
        updatedFiles.append((path, content, branch))
    }

    func createPullRequest(
        owner: String,
        repo: String,
        title: String,
        body: String,
        head: String,
        base: String
    ) async throws -> PullRequestSummary {
        PullRequestSummary(
            id: 99,
            number: 99,
            title: title,
            state: "open",
            htmlURL: URL(string: "https://github.com/\(owner)/\(repo)/pull/99")!,
            head: PullRequestRef(ref: head, sha: "headsha"),
            base: PullRequestRef(ref: base, sha: "basesha123")
        )
    }

    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        registrationTokenRequests += 1
        return RunnerTokenResponse(token: "REG_TOKEN_\(registrationTokenRequests)")
    }

    func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        removeTokenRequests += 1
        return RunnerTokenResponse(token: "REM_TOKEN_\(removeTokenRequests)")
    }

    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] {
        []
    }

    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws {
        deletedRunnerIDs.append(runnerID)
    }

    func latestActionsRunnerRelease() async throws -> GitHubRelease {
        GitHubRelease(
            tagName: "v2.321.0",
            assets: [
                GitHubReleaseAsset(
                    name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/arm64.tar.gz")!,
                    size: 1024
                ),
                GitHubReleaseAsset(
                    name: "actions-runner-osx-x64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/x64.tar.gz")!,
                    size: 1024
                )
            ]
        )
    }
}
