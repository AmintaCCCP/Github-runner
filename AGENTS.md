# 仓库工程协作与本地校验指南（AGENTS.md）

本文件记录 `GithubRunner` 仓库的本地开发、静态校验、打包签名与 CI 契约规范，供开发者与自动化代理统一遵循。

## 1. 语言与跨平台约束

- **全中文规范**：所有新增或修改的代码注释、SwiftUI 界面文案、日志提示、Git 提交说明、PR 标题与描述均须使用中文。
- **跨平台核心层**：`GithubRunnerCore` 仅可依赖跨平台 Foundation / 标准库 API；macOS 专属能力必须通过 `#if os(macOS)` 或 `#if canImport(Darwin)` 隔离，确保 Linux 环境下 `swift test` 全量通过。
- **Swift 并发与安全惯用法**：
  - 异步休眠统一使用带显式时间单位的 `Task.sleep(for:)`，禁止新增 `Task.sleep(nanoseconds:)`。
  - 互斥锁统一使用 `lock.withLock { ... }`，禁止新增手动 `lock.lock()` / `lock.unlock()`；异步续体恢复必须在锁外执行。
  - 正则匹配统一使用 Swift 原生 `#/.../#` 字面量或 `RegexBuilder`，禁止新增 `NSRegularExpression` 与 `force_try`（`try!`）。

## 2. 本地 CI 对齐命令

在提交代码或发起 Pull Request 前，请在仓库根目录执行与 CI 一致的本地检查：

```bash
# 安装本地预提交钩子（包含 Shell/Python/YAML 语法检查与严格 SwiftLint）
pre-commit install

# 执行全量静态检查（Shell、Python、YAML 含复合动作、严格模式 SwiftLint）
make lint

# 自动格式化 Swift 源码（优先 swift-format，回退 swiftlint --fix）
make format

# 一键执行与 CI 对齐的完整校验（lint + build + test）
make check

# 单独编译与运行核心单元测试
swift build
swift test
```

- 严格 SwiftLint 门禁命令：`swiftlint lint --strict --config .swiftlint.yml`。不得通过放宽 `.swiftlint.yml` 现有规则集或新增 `disabled_rules` 来绕过告警。
- 若本机未安装 `swiftlint`，请先在 macOS 上执行 `brew install swiftlint`。

## 3. 应用打包、Ad-hoc 签名与校验

本应用采用开源本地临时签名（Ad-hoc Signing），不依赖付费 Apple Developer 账号或受限 Entitlements：

```bash
# 仅构建并执行 Ad-hoc 签名的 .app 产物
./scripts/build-app.sh

# 构建 .app 并打包 .dmg 安装镜像（可传可选语义化版本号参数，例如 1.2.0）
./scripts/build-dmg.sh [version]

# 验证应用图标、Info.plist 与深度严格签名完整性
test -s dist/GithubRunner.app/Contents/Resources/AppIcon.icns
plutil -lint dist/GithubRunner.app/Contents/Info.plist
codesign --verify --deep --strict dist/GithubRunner.app
```

## 4. CI/CD 工作流契约与门禁规则

- **本地 Runner 路由契约**：
  - `.github/workflows/ci.yml` 必须保留 `# managed-by: github-local-runner` 注释标记。
  - `resolve-macos-runner` 作业必须严格遵守**零 `uses:` 步骤契约**，仅使用纯 Shell 脚本完成外部 Fork PR 安全拦截与本地自托管 Runner 在线探测，由 `lint` 作业自动校验。
- **复合动作与可复用工作流**：
  - `.github/actions/macos-build-verify/action.yml` 是 macOS 构建、缓存、单元测试注解、严格 SwiftLint、DMG 打包与签名校验的单一事实来源，被 CI 本地作业、云端竞速工作流与 `release.yml` 共同调用。
  - `.github/workflows/ci-macos-cloud-race.yml` 统一封装 `macos-15` 与 `macos-26` 云端并行竞速与检出前兄弟作业检查。
  - 所有第三方与官方 GitHub Actions 必须固定至完整 40 位 Commit SHA，并坚持顶层与作业级最小权限原则。
- **`ci-gate` 汇聚门禁**：
  - 分支保护以 `CI Gate`（`ci-gate`）作为必需状态检查，汇总 `resolve-macos-runner`、`lint` 与三个 macOS 构建路径（`build-and-test-local`、`build-and-test-macos15`、`build-and-test-macos26`）的结果。
  - 当 `use_local == 'true'` 时要求本地路径成功；否则要求至少一个云端竞速分支（`macos-15` 或 `macos-26`）成功。
