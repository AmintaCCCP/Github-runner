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
  - Isolated per-run ephemeral sandbox directories under `~/Library/Caches/GithubRunner/Sandboxes/<run-id>` (space-free path for full compatibility with `actions/runner` and Unix build tools).
  - Always isolates `HOME`, `TMPDIR`, `RUNNER_TEMP`, `CARGO_HOME`, `RUSTUP_HOME`, `PNPM_HOME`, `XDG_*`, `SWIFTPM_CACHE_PATH`, `CLANG_MODULE_CACHE_PATH`, and `DERIVED_DATA_PATH` inside each per-run sandbox so all build state remains isolated and cleanly deletable.
  - Optional opt-in macOS Seatbelt (`sandbox-exec -f profile.sb`) wrapper (disabled by default so `osascript` / Finder AppleEvents used by `create-dmg` and Tauri `bundle_dmg.sh` succeed out of the box). When enabled in **Settings** or **Storage & Sandbox**, applies a permissive blacklist protecting sensitive personal/credential directories (`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.kube`, `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Pictures`, `~/Movies`, `~/Music`) and core OS directories (`/System`, `/usr`, `/bin`, `/sbin`, `/Applications`).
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
- Swift 5.10+ / Xcode Command Line Tools (`xcode-select --install`) or Xcode 15.3+
- **No paid Apple Developer account, Developer ID certificate, Team ID, or Provisioning Profile is required.** The project uses no paid capabilities or entitlements (no iCloud, App Groups, Keychain Access Groups, or Hardened Runtime notarization requirements) and runs cleanly with **Ad-hoc signing / Sign to Run Locally**.
- GitHub Personal Access Token (classic) with scopes:
  - `repo` (to read repos, set Actions variables, create takeover PRs, and issue runner registration/remove tokens)
  - `workflow` (to update `.github/workflows/*.yml` in takeover PRs)
- Optional: [GitHub CLI (`gh`)](https://cli.github.com/) authenticated via `gh auth login` for one-click credential import.

## Zero-Certificate Local Build & Run

### Option 1: Build & Package Runnable `.app` Bundle and `.dmg` Installer (Ad-hoc Signed, Recommended)
Run the included local packaging scripts—they build a release binary (`swift build -c release`), assemble `dist/GithubRunner.app` with `Info.plist`, apply ad-hoc signing (`codesign --force --deep --sign -`), verify the signature, and package a drag-and-drop `dist/GithubRunner-<version>-<arch>.dmg` installer via `hdiutil create`:

```bash
# Build & ad-hoc sign dist/GithubRunner.app
make bundle # or ./scripts/build-app.sh
open dist/GithubRunner.app

# Or build .app and package dist/GithubRunner-<version>-<arch>.dmg installer
make dmg # or ./scripts/build-dmg.sh
open dist/GithubRunner-*.dmg
```

*(You can also run `make app` as an alias for `make bundle`, or download prebuilt `GithubRunner-macOS-dmg` and `GithubRunner-macOS-app` artifacts directly from any GitHub Actions CI run.)*

#### Opening an Ad-hoc Signed App on macOS (Gatekeeper)
Because `GithubRunner.app` is ad-hoc signed with zero paid Apple Developer certificate or notarization, macOS Gatekeeper may show an "unidentified developer" or "cannot be opened" prompt—especially when opening a `.dmg` or `.app` downloaded from GitHub Actions artifacts:

1. **Right-click (or Control-click)** `GithubRunner.app` → choose **Open** → click **Open** (on macOS Sequoia 15+, if blocked, go to **System Settings → Privacy & Security** and click **Open Anyway**).
2. Alternatively, remove the macOS quarantine attribute in Terminal:
   ```bash
   xattr -cr /Applications/GithubRunner.app
   # or, if launching directly from the build folder:
   xattr -cr dist/GithubRunner.app
   ```

### Option 2: Run Directly with SwiftPM
```bash
swift build
swift test
swift run GithubRunnerApp
```

### Option 3: Open in Xcode (Sign to Run Locally)
```bash
make open-xcode
```
In Xcode, select the `GithubRunnerApp` scheme and press **Run (`⌘R`)**. Because this is a pure Swift Package with no Team ID or paid entitlements, Xcode runs it locally with **Sign to Run Locally** automatically.

> **macOS Keychain Note (Ad-hoc Signing):** Your GitHub PAT is stored in the standard default macOS login Keychain (`kSecClassGenericPassword` with `kSecAttrService` / `kSecAttrAccount`, without `kSecAttrAccessGroup` or Data Protection Keychain entitlements). If you rebuild and re-sign the app locally, macOS may prompt once to allow the newly built binary to access the previously saved Keychain item—click **Always Allow**.

#### macOS Automation Permission (DMG Packaging Workflows)
Workflows that build styled `.dmg` installers on macOS (such as `create-dmg` or Tauri's `bundle_dmg.sh`) run AppleScript (`osascript`) to configure the mounted disk image window via **Finder**. Because macOS TCC attributes child-process AppleEvents to `GithubRunner.app`, Finder Automation must be allowed for those workflows to succeed:

1. Open **GithubRunner → Settings** (or the **Storage & Sandbox** view) and check **Finder Automation**.
2. Click **Request Permission** to pre-authorize `GithubRunner → Finder` before running DMG-building workflows, or click **Open Privacy & Security → Automation** and enable **Finder** under **System Settings → Privacy & Security → Automation → GithubRunner**.
3. **Ad-hoc build replacement note:** Because `GithubRunner.app` is ad-hoc signed, replacing it with a newly built `.app` changes its code signature identity. If Finder AppleScript steps later fail with `-10004` (`A privilege violation occurred`) or `-1743`, re-approve the permission or toggle **Finder** off and back on under **System Settings → Privacy & Security → Automation**.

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
