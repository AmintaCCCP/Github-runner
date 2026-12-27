# GithubRunner for macOS

A native macOS (SwiftUI + AppKit, macOS 14+) application that lets you run macOS GitHub Actions jobs locally on your Mac when enabled—and seamlessly fall back to GitHub-hosted cloud runners when disabled or when the app exits—without editing repository YAML files again after a one-time takeover PR.

## Features

- **Minimal Authentication**
  - Paste a GitHub Personal Access Token (PAT) with `repo` and `workflow` scopes, validated against `/user` and stored securely in the macOS Keychain.
  - Optional one-click import of local `gh` CLI credentials (`gh auth token`).
- **Repository & macOS Workflow Discovery**
  - Lists your GitHub repositories with search, filtering, and refresh.
  - Scans `.github/workflows/*.yml` and `*.yaml` for macOS jobs (`runs-on: macos-*`, inline arrays, matrix targets, or already-managed dynamic routing).
  - Displays per-workflow status (`Unmanaged`, `PR Pending`, `Managed`) and repository `LOCAL_RUNNER_ENABLED` variable state.
- **One-Time Workflow Takeover PR & Zero-Touch Global Switching**
  - One-click **Take Over / 接管** flow with a colorized unified diff preview that creates a branch, patches the workflow YAML idempotently, and opens a Pull Request.
  - **Global Switch ON**: Automatically downloads and SHA-256 verifies the official macOS `actions/runner` binary (`arm64` or `x64`), sets `LOCAL_RUNNER_ENABLED=true`, requests short-lived registration tokens, and runs ephemeral (`--ephemeral`) runners that automatically recycle after each job.
  - **Global Switch OFF / App Quit**: Gracefully sets `LOCAL_RUNNER_ENABLED=false` across managed repositories and stops/deregisters active local runners (including on `NSApplicationDelegate.applicationShouldTerminate`), so subsequent workflows automatically run on GitHub cloud runners.
- **Sandboxed Execution & Disk Space Cleanup**
  - Isolated per-run ephemeral sandbox directories under `~/Library/Application Support/GithubRunner/Sandboxes/<run-id>`.
  - Isolates `TMPDIR`, `SWIFTPM_CACHE_PATH`, `XDG_CACHE_HOME`, `CLANG_MODULE_CACHE_PATH`, and `DERIVED_DATA_PATH` inside each sandbox.
  - Wraps runner execution with macOS Seatbelt (`sandbox-exec -f profile.sb`) allowing system/Xcode/toolchain reads while restricting writes to the per-run sandbox (with automatic fallback if restricted).
  - Automatic post-job cleanup (on by default) plus a **Storage & Sandbox** view with disk space breakdown and one-click safe cleanup that never disturbs active jobs.
- **Native macOS UI**
  - `NavigationSplitView` main window, `MenuBarExtra` popover for quick ON/OFF toggling and cleanup, and native `Settings` window.

## How Local-First + Cloud-Fallback Switching Works

When you take over a macOS workflow, the one-time PR inserts a lightweight `resolve-macos-runner` job:

1. If `vars.LOCAL_RUNNER_ENABLED != 'true'`, it immediately outputs `use_local=false`.
2. If `vars.LOCAL_RUNNER_ENABLED == 'true'`, it outputs `use_local=true` (and if you optionally configure a `secrets.LOCAL_RUNNER_CHECK_TOKEN` secret, it also verifies via the GitHub API that an online `local-mac-runner` is available, falling back to `false` if offline).
3. Each macOS job's `runs-on:` routes dynamically while preserving the exact original GitHub-hosted label as fallback:
   ```yaml
   runs-on: ${{ needs.resolve-macos-runner.outputs.use_local == 'true' && fromJSON('["self-hosted", "macOS", "local-mac-runner"]') || 'macos-15' }}
   ```
   For matrix jobs (`runs-on: ${{ matrix.os }}`), only `macos*` targets are routed locally while Linux/Windows matrix entries remain untouched.

## Requirements & Setup

- macOS 14.0+ (Sonoma or later)
- Swift 5.10+ / Xcode 15.3+
- GitHub Personal Access Token (classic) with scopes:
  - `repo` (to read repos, set Actions variables, create takeover PRs, and issue runner registration/remove tokens)
  - `workflow` (to update `.github/workflows/*.yml` in takeover PRs)
- Optional: [GitHub CLI (`gh`)](https://cli.github.com/) authenticated via `gh auth login` for one-click credential import.

## Building & Running

### Run with SwiftPM
```bash
swift build
swift test
swift run GithubRunnerApp
```

### Package as a macOS `.app` Bundle
```bash
make bundle
open dist/GithubRunner.app
```

### Open in Xcode
```bash
make open-xcode
```

## Architecture

```text
Package.swift
├── Sources/
│   ├── GithubRunnerCore/        # Cross-platform Foundation core library
│   │   ├── Auth/                # TokenStore protocol, macOS Keychain, gh CLI provider
│   │   ├── GitHub/              # Injectable HTTPClient & GitHub REST API client
│   │   ├── Models/              # GitHub, Workflow, Runner, Sandbox & Storage models
│   │   ├── Runner/              # ProcessRunner, SHA256Hasher, RunnerBinaryManager, RunnerCoordinator
│   │   ├── Sandbox/             # SeatbeltProfileBuilder, SandboxEnvironmentBuilder, StorageManager
│   │   └── Workflow/            # WorkflowAnalyzer, WorkflowPatcher, UnifiedDiffGenerator, WorkflowTakeoverService
│   └── GithubRunnerApp/         # Native macOS SwiftUI + AppKit app
│       ├── GithubRunnerApp.swift # @main App, MenuBarExtra, Settings, AppDelegate termination hook
│       ├── AppState.swift        # @MainActor ObservableObject coordinator bridge
│       └── Views/                # Dashboard, Repositories, TakeoverDiffSheet, StorageSandbox, Logs, MenuBar, Settings
└── Tests/
    └── GithubRunnerCoreTests/   # XCTest unit test suite
```
