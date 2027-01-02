import Foundation

public struct WorkflowPatchResult: Equatable, Sendable {
    public let originalContent: String
    public let patchedContent: String
    public let changed: Bool
    public let patchedJobNames: [String]
    public let skippedJobs: [String: String]
    public let diff: String

    public init(
        originalContent: String,
        patchedContent: String,
        changed: Bool,
        patchedJobNames: [String],
        skippedJobs: [String: String] = [:],
        diff: String
    ) {
        self.originalContent = originalContent
        self.patchedContent = patchedContent
        self.changed = changed
        self.patchedJobNames = patchedJobNames
        self.skippedJobs = skippedJobs
        self.diff = diff
    }
}

public struct WorkflowPatcher: Sendable {
    private let analyzer: WorkflowAnalyzer

    public init(analyzer: WorkflowAnalyzer = WorkflowAnalyzer()) {
        self.analyzer = analyzer
    }

    public func patch(
        yaml: String,
        workflowPath: String = ".github/workflows/ci.yml",
        runnerLabel: String = AppSettings.defaultRunnerLabel,
        includeDiff: Bool = true
    ) -> WorkflowPatchResult {
        // 单次解析并复用行数组与作业块结构，消除二次切行与重复块扫描
        let parsed = analyzer.analyzeWithStructure(yaml: yaml)
        let analysis = parsed.analysis
        let targetJobs = analysis.unmanagedMacOSJobs
        guard !analysis.isAlreadyManaged, !targetJobs.isEmpty, let jobsHeaderIndex = parsed.jobsHeaderIndex else {
            return WorkflowPatchResult(
                originalContent: yaml,
                patchedContent: yaml,
                changed: false,
                patchedJobNames: [],
                diff: ""
            )
        }

        let hasTrailingNewline = parsed.hasTrailingNewline
        var lines = parsed.lines

        // 入口强制校验运行器标签，非法值安全回退为默认标签
        let safeRunnerLabel = RunnerLabelPolicy.sanitizedOrDefault(runnerLabel)

        let jobBlocks = parsed.jobBlocks
        let matchedByName = Dictionary(targetJobs.map { ($0.jobName, $0) }, uniquingKeysWith: { first, _ in first })
        let jobIndent = jobBlocks.first?.jobIndent ?? 2

        // Apply edits bottom-to-top so line indices remain valid
        var patchedJobNames: [String] = []
        for block in jobBlocks.reversed() {
            guard let match = matchedByName[block.name] else { continue }
            if patchJobBlock(block: block, match: match, runnerLabel: safeRunnerLabel, lines: &lines) {
                patchedJobNames.insert(block.name, at: 0)
            }
        }

        // 若所有候选作业均因不安全回退标签被安全跳过，则保持原工作流不变
        guard !patchedJobNames.isEmpty else {
            return WorkflowPatchResult(
                originalContent: yaml,
                patchedContent: yaml,
                changed: false,
                patchedJobNames: [],
                diff: ""
            )
        }

        // 仅当工作流尚未包含 resolve-macos-runner 时才插入解析作业，支持增量接管新增任务
        if !analysis.hasResolverJob {
            let resolverLines = buildResolverJobLines(indent: jobIndent, runnerLabel: safeRunnerLabel)
            lines.insert(contentsOf: resolverLines, at: jobsHeaderIndex + 1)
        }

        var patched = lines.joined(separator: "\n")
        if hasTrailingNewline {
            patched += "\n"
        }

        let diff = includeDiff
            ? UnifiedDiffGenerator.generate(
                original: yaml,
                modified: patched,
                path: workflowPath
            )
            : ""

        return WorkflowPatchResult(
            originalContent: yaml,
            patchedContent: patched,
            changed: patched != yaml,
            patchedJobNames: patchedJobNames,
            diff: diff
        )
    }

    /// 幂等回滚已接管的工作流：还原 `runs-on` 原始回退标签、仅移除 `resolve-macos-runner` 依赖，
    /// 对已被手动修改的作业保守跳过并在 `skippedJobs` 中说明原因。
    public func unpatch(
        yaml: String,
        workflowPath: String = ".github/workflows/ci.yml",
        includeDiff: Bool = true
    ) -> WorkflowPatchResult {
        let parsed = analyzer.analyzeWithStructure(yaml: yaml)
        let hasManagedTraces = parsed.analysis.isAlreadyManaged
            || parsed.analysis.hasResolverJob
            || yaml.contains(WorkflowAnalyzer.managedMarker)
            || parsed.analysis.macOSJobs.contains(where: \.isManaged)

        guard hasManagedTraces else {
            return WorkflowPatchResult(
                originalContent: yaml,
                patchedContent: yaml,
                changed: false,
                patchedJobNames: [],
                skippedJobs: [:],
                diff: ""
            )
        }

        var lines = parsed.lines
        let hasTrailingNewline = parsed.hasTrailingNewline
        var unpatchedJobNames: [String] = []
        var skippedJobs: [String: String] = [:]

        // 从底部向上回滚作业，确保行号索引保持有效
        for block in parsed.jobBlocks.reversed() {
            if block.name == WorkflowAnalyzer.resolverJobName {
                continue
            }
            switch unpatchJobBlock(block: block, lines: &lines) {
            case .unpatched:
                unpatchedJobNames.insert(block.name, at: 0)
            case .skipped(let reason):
                skippedJobs[block.name] = reason
            case .notManaged:
                break
            }
        }

        // 若没有任何剩余作业仍引用 resolve-macos-runner，则移除预检作业块及托管标记注释
        let resolverStillReferenced = isResolverStillReferenced(in: lines)
        if !resolverStillReferenced {
            removeResolverJobBlock(from: &lines)
        }

        var restored = lines.joined(separator: "\n")
        if hasTrailingNewline && !restored.isEmpty {
            restored += "\n"
        }

        let changed = restored != yaml
        let diff = (includeDiff && changed)
            ? UnifiedDiffGenerator.generate(
                original: yaml,
                modified: restored,
                path: workflowPath
            )
            : ""

        return WorkflowPatchResult(
            originalContent: yaml,
            patchedContent: restored,
            changed: changed,
            patchedJobNames: unpatchedJobNames,
            skippedJobs: skippedJobs,
            diff: diff
        )
    }

    /// 同步更新已接管工作流中的运行器自定义标签，不改动 `needs` 或原始云端回退标签。
    public func updateRunnerLabel(
        yaml: String,
        workflowPath: String = ".github/workflows/ci.yml",
        newRunnerLabel: String,
        includeDiff: Bool = true
    ) -> WorkflowPatchResult {
        let safeLabel = RunnerLabelPolicy.sanitizedOrDefault(newRunnerLabel)
        let parsed = analyzer.analyzeWithStructure(yaml: yaml)
        let hasManagedTraces = parsed.analysis.hasResolverJob
            || parsed.analysis.macOSJobs.contains(where: \.isManaged)

        guard hasManagedTraces else {
            return WorkflowPatchResult(
                originalContent: yaml,
                patchedContent: yaml,
                changed: false,
                patchedJobNames: [],
                skippedJobs: [:],
                diff: ""
            )
        }

        var lines = parsed.lines
        let hasTrailingNewline = parsed.hasTrailingNewline
        var updatedJobNames: [String] = []
        let localJSONPattern = #/fromJSON\('\["self-hosted",\s*"macOS",\s*"[^"]+"\]'\)/#
        let replacementJSON = "fromJSON('[\"self-hosted\", \"macOS\", \"\(safeLabel)\"]')"

        for block in parsed.jobBlocks {
            if block.name == WorkflowAnalyzer.resolverJobName {
                for idx in block.startLineIndex..<block.endLineIndex {
                    let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("RUNNER_LABEL:") {
                        let indent = String(repeating: " ", count: analyzer.leadingSpaces(lines[idx]))
                        lines[idx] = "\(indent)RUNNER_LABEL: \(safeLabel)"
                    }
                }
                continue
            }

            var jobModified = false
            for idx in block.startLineIndex..<block.endLineIndex {
                guard analyzer.leadingSpaces(lines[idx]) == block.propertyIndent else { continue }
                let cleaned = analyzer.stripComment(lines[idx]).trimmingCharacters(in: .whitespaces)
                guard cleaned.hasPrefix("runs-on:") else { continue }
                let originalLine = lines[idx]
                let updatedLine = originalLine.replacing(localJSONPattern, with: replacementJSON)
                if updatedLine != originalLine {
                    lines[idx] = updatedLine
                    jobModified = true
                }
            }
            if jobModified {
                updatedJobNames.append(block.name)
            }
        }

        var updated = lines.joined(separator: "\n")
        if hasTrailingNewline && !updated.isEmpty {
            updated += "\n"
        }

        let changed = updated != yaml
        let diff = (includeDiff && changed)
            ? UnifiedDiffGenerator.generate(
                original: yaml,
                modified: updated,
                path: workflowPath
            )
            : ""

        return WorkflowPatchResult(
            originalContent: yaml,
            patchedContent: updated,
            changed: changed,
            patchedJobNames: updatedJobNames,
            skippedJobs: [:],
            diff: diff
        )
    }

    // MARK: - Private Unpatching Helpers

    private enum UnpatchJobOutcome {
        case unpatched
        case skipped(String)
        case notManaged
    }

    private func unpatchJobBlock(block: WorkflowAnalyzer.JobBlock, lines: inout [String]) -> UnpatchJobOutcome {
        let indentStr = String(repeating: " ", count: block.propertyIndent)
        var runsOnLineIndex: Int?
        var needsLineIndex: Int?

        for i in block.startLineIndex..<block.endLineIndex {
            if analyzer.leadingSpaces(lines[i]) != block.propertyIndent { continue }
            let cleaned = analyzer.stripComment(lines[i]).trimmingCharacters(in: .whitespaces)
            if cleaned.hasPrefix("runs-on:") {
                runsOnLineIndex = i
            } else if cleaned.hasPrefix("needs:") {
                needsLineIndex = i
            }
        }

        guard let runsOnIdx = runsOnLineIndex else { return .notManaged }
        let rawRunsOn = analyzer.stripComment(lines[runsOnIdx]).trimmingCharacters(in: .whitespaces)
        let runsOnRHS = String(rawRunsOn.dropFirst("runs-on:".count)).trimmingCharacters(in: .whitespaces)

        let isManagedRunsOn = runsOnRHS.contains(WorkflowAnalyzer.resolverJobName)
            || runsOnRHS.contains(AppSettings.actionsVariableName)
        guard isManagedRunsOn else { return .notManaged }

        guard let restoredRunsOn = extractOriginalRunsOn(from: runsOnRHS) else {
            return .skipped("该作业的 runs-on 表达式已被手动修改，已保守跳过以防破坏现有工作流。")
        }

        // 先更新 runs-on，再移除 needs 中的 resolve-macos-runner（从大行号向小行号操作保持索引稳定）
        lines[runsOnIdx] = "\(indentStr)runs-on: \(restoredRunsOn)"

        if let needsIdx = needsLineIndex {
            removeResolverFromNeeds(
                needsLineIndex: needsIdx,
                blockEnd: block.endLineIndex,
                propertyIndent: block.propertyIndent,
                lines: &lines
            )
        }

        return .unpatched
    }

    private func extractOriginalRunsOn(from expression: String) -> String? {
        let trimmed = expression.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("${{"), trimmed.hasSuffix("}}") else {
            return nil
        }
        let inner = String(trimmed.dropFirst(3).dropLast(2)).trimmingCharacters(in: .whitespaces)

        // 必须包含托管生成的标准本地路由片段
        let localJSONPattern = #/fromJSON\('\["self-hosted",\s*"macOS",\s*"[^"]+"\]'\)\s*\|\|\s*(.+)$/#
        guard let match = inner.firstMatch(of: localJSONPattern) else {
            return nil
        }

        let fallbackPart = String(match.output.1).trimmingCharacters(in: .whitespaces)
        guard !fallbackPart.isEmpty else { return nil }

        // 1. matrix 变量回退
        if fallbackPart.hasPrefix("matrix."),
           fallbackPart.firstMatch(of: #/^matrix\.[A-Za-z0-9_.-]+$/#) != nil {
            return "${{ \(fallbackPart) }}"
        }

        // 2. needs.*.outputs.* 回退
        if fallbackPart.hasPrefix("needs."),
           fallbackPart.firstMatch(of: #/^needs\.[A-Za-z0-9_-]+\.outputs\.[A-Za-z0-9_-]+$/#) != nil {
            return "${{ \(fallbackPart) }}"
        }

        // 3. fromJSON('[...]') 数组回退
        if fallbackPart.hasPrefix("fromJSON('"), fallbackPart.hasSuffix("')") {
            let escapedJSON = String(fallbackPart.dropFirst("fromJSON('".count).dropLast("')".count))
            let unescapedJSON = escapedJSON.replacingOccurrences(of: "''", with: "'")
            guard let labels = try? JSONSerialization.jsonObject(with: Data(unescapedJSON.utf8)) as? [String],
                  !labels.isEmpty else {
                return nil
            }
            let formattedItems = labels.map(formatYAMLInlineLabel)
            return "[\(formattedItems.joined(separator: ", "))]"
        }

        // 4. 单引号标量标签回退
        if fallbackPart.hasPrefix("'"), fallbackPart.hasSuffix("'"), fallbackPart.count >= 2 {
            let rawInner = String(fallbackPart.dropFirst().dropLast())
            // 确保内部不存在未转义的孤立单引号（说明被手动拼接了其他表达式）
            let withoutEscaped = rawInner.replacingOccurrences(of: "''", with: "")
            guard !withoutEscaped.contains("'") else {
                return nil
            }
            let label = rawInner.replacingOccurrences(of: "''", with: "'")
            guard !label.isEmpty else { return nil }
            return formatYAMLInlineLabel(label)
        }

        return nil
    }

    private func formatYAMLInlineLabel(_ label: String) -> String {
        let needsQuotes = label.contains(":") || label.contains(",") || label.contains("[") || label.contains("]") || label.contains("#") || label.contains(" ")
        guard needsQuotes else { return label }
        let escaped = label.replacingOccurrences(of: "'", with: "''")
        return "'\(escaped)'"
    }

    private func removeResolverFromNeeds(
        needsLineIndex: Int,
        blockEnd: Int,
        propertyIndent: Int,
        lines: inout [String]
    ) {
        let resolver = WorkflowAnalyzer.resolverJobName
        let indentStr = String(repeating: " ", count: propertyIndent)
        let rawNeeds = analyzer.stripComment(lines[needsLineIndex]).trimmingCharacters(in: .whitespaces)
        let rhs = String(rawNeeds.dropFirst("needs:".count)).trimmingCharacters(in: .whitespaces)

        if rhs.isEmpty {
            // 多行 YAML 列表格式
            var resolverItemIndex: Int?
            var totalItemCount = 0
            for j in (needsLineIndex + 1)..<min(blockEnd, lines.count) {
                let subLine = lines[j]
                let subTrimmed = analyzer.stripComment(subLine).trimmingCharacters(in: .whitespaces)
                if subTrimmed.isEmpty { continue }
                let subIndent = analyzer.leadingSpaces(subLine)
                if subIndent < propertyIndent || (subIndent == propertyIndent && !subTrimmed.hasPrefix("-")) {
                    break
                }
                if subTrimmed.hasPrefix("-") {
                    totalItemCount += 1
                    let item = analyzer.trimQuotes(String(subTrimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                    if item == resolver {
                        resolverItemIndex = j
                    }
                }
            }
            if let removeIdx = resolverItemIndex {
                lines.remove(at: removeIdx)
                if totalItemCount <= 1 {
                    lines.remove(at: needsLineIndex)
                }
            }
        } else if let items = analyzer.parseInlineArray(rhs) {
            let remaining = items.filter { $0 != resolver }
            guard remaining.count != items.count else { return }
            if remaining.isEmpty {
                lines.remove(at: needsLineIndex)
            } else if remaining.count == 1 {
                lines[needsLineIndex] = "\(indentStr)needs: \(remaining[0])"
            } else {
                lines[needsLineIndex] = "\(indentStr)needs: [\(remaining.joined(separator: ", "))]"
            }
        } else {
            let existing = analyzer.trimQuotes(rhs)
            if existing == resolver {
                lines.remove(at: needsLineIndex)
            }
        }
    }

    private func isResolverStillReferenced(in lines: [String]) -> Bool {
        let parsed = analyzer.analyzeWithStructure(yaml: lines.joined(separator: "\n"))
        for block in parsed.jobBlocks where block.name != WorkflowAnalyzer.resolverJobName {
            for idx in block.startLineIndex..<min(block.endLineIndex, lines.count) {
                let cleaned = analyzer.stripComment(lines[idx])
                if cleaned.contains(WorkflowAnalyzer.resolverJobName) {
                    return true
                }
            }
        }
        return false
    }

    private func removeResolverJobBlock(from lines: inout [String]) {
        let parsed = analyzer.analyzeWithStructure(yaml: lines.joined(separator: "\n"))
        if let resolverBlock = parsed.jobBlocks.first(where: { $0.name == WorkflowAnalyzer.resolverJobName }) {
            var removeStart = resolverBlock.headerLineIndex
            if removeStart > 0 && lines[removeStart - 1].trimmingCharacters(in: .whitespaces) == WorkflowAnalyzer.managedMarker {
                removeStart -= 1
            }
            let removeEnd = min(resolverBlock.endLineIndex, lines.count)
            if removeStart < removeEnd {
                lines.removeSubrange(removeStart..<removeEnd)
            }
        }

        // 清理残余的托管标记注释行
        lines.removeAll { $0.trimmingCharacters(in: .whitespaces) == WorkflowAnalyzer.managedMarker }
    }

    // MARK: - Private Patching Helpers

    private func patchJobBlock(
        block: WorkflowAnalyzer.JobBlock,
        match: MacOSJobMatch,
        runnerLabel: String,
        lines: inout [String]
    ) -> Bool {
        let indentStr = String(repeating: " ", count: block.propertyIndent)
        var runsOnLineIndex: Int?
        var needsLineIndex: Int?

        for i in block.startLineIndex..<block.endLineIndex {
            let line = lines[i]
            if analyzer.leadingSpaces(line) != block.propertyIndent { continue }
            let cleaned = analyzer.stripComment(line).trimmingCharacters(in: .whitespaces)
            if cleaned.hasPrefix("runs-on:") {
                runsOnLineIndex = i
            } else if cleaned.hasPrefix("needs:") {
                needsLineIndex = i
            }
        }

        guard let runsOnIdx = runsOnLineIndex,
              let newRunsOn = buildDynamicRunsOnExpression(match: match, runnerLabel: runnerLabel) else {
            return false
        }

        // 1. 更新 runs-on 表达式（包含多行块序列格式）
        var effectiveBlockEnd = block.endLineIndex
        let rawRunsOn = analyzer.stripComment(lines[runsOnIdx]).trimmingCharacters(in: .whitespaces)
        let runsOnRHS = rawRunsOn.dropFirst("runs-on:".count).trimmingCharacters(in: .whitespaces)
        if runsOnRHS.isEmpty,
           let sequenceRange = analyzer.findBlockSequenceRange(
               startAfter: runsOnIdx,
               blockEnd: effectiveBlockEnd,
               propertyIndent: block.propertyIndent,
               lines: lines
           ) {
            let removedCount = sequenceRange.count
            lines.removeSubrange(sequenceRange)
            effectiveBlockEnd -= removedCount
            if let existingNeedsIdx = needsLineIndex, existingNeedsIdx > runsOnIdx {
                needsLineIndex = existingNeedsIdx - removedCount
            }
        }
        lines[runsOnIdx] = "\(indentStr)runs-on: \(newRunsOn)"

        // 2. 注入 needs: resolve-macos-runner
        let resolver = WorkflowAnalyzer.resolverJobName
        if let needsIdx = needsLineIndex {
            let rawNeeds = analyzer.stripComment(lines[needsIdx]).trimmingCharacters(in: .whitespaces)
            let rhs = rawNeeds.dropFirst("needs:".count).trimmingCharacters(in: .whitespaces)

            if rhs.isEmpty {
                // Multi-line YAML list under `needs:`
                var alreadyContainsResolver = false
                var detectedListIndent = block.propertyIndent + 2
                var foundFirstItem = false
                for j in (needsIdx + 1)..<effectiveBlockEnd {
                    let subLine = lines[j]
                    let subTrimmed = analyzer.stripComment(subLine).trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty { continue }
                    let subIndent = analyzer.leadingSpaces(subLine)
                    if subIndent < block.propertyIndent || (subIndent == block.propertyIndent && !subTrimmed.hasPrefix("-")) {
                        break
                    }
                    if subTrimmed.hasPrefix("-") {
                        if !foundFirstItem {
                            detectedListIndent = subIndent
                            foundFirstItem = true
                        }
                        let item = analyzer.trimQuotes(String(subTrimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                        if item == resolver {
                            alreadyContainsResolver = true
                            break
                        }
                    }
                }
                if !alreadyContainsResolver {
                    let listItemIndent = String(repeating: " ", count: detectedListIndent)
                    lines.insert("\(listItemIndent)- \(resolver)", at: needsIdx + 1)
                }
            } else if let items = analyzer.parseInlineArray(rhs) {
                if !items.contains(resolver) {
                    let inner = rhs.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                    let updated = inner.isEmpty ? "[\(resolver)]" : "[\(resolver), \(inner)]"
                    lines[needsIdx] = "\(indentStr)needs: \(updated)"
                }
            } else {
                let existing = analyzer.trimQuotes(rhs)
                if existing != resolver {
                    lines[needsIdx] = "\(indentStr)needs: [\(resolver), \(existing)]"
                }
            }
        } else {
            lines.insert("\(indentStr)needs: \(resolver)", at: runsOnIdx)
        }

        return true
    }

    func buildDynamicRunsOnExpression(match: MacOSJobMatch, runnerLabel: String) -> String? {
        let safeRunnerLabel = RunnerLabelPolicy.sanitizedOrDefault(runnerLabel)
        let localJSON = "fromJSON('[\"self-hosted\", \"macOS\", \"\(safeRunnerLabel)\"]')"
        // 纵深防御（fail-closed 白名单）：仅明确同源事件、同源非 Fork PR 事件或同源非 Fork workflow_run 允许路由至本地自托管 Runner
        let sameOriginEvents = "(github.event_name == 'push' || github.event_name == 'workflow_dispatch' || github.event_name == 'schedule' || github.event_name == 'release' || github.event_name == 'merge_group')"
        let prSameOriginGuard = "((github.event_name == 'pull_request' || github.event_name == 'pull_request_target' || github.event_name == 'pull_request_review' || github.event_name == 'pull_request_review_comment') && github.event.pull_request.head.repo.full_name == github.repository && github.event.pull_request.head.repo.fork != true)"
        let workflowRunSameOriginGuard = "(github.event_name == 'workflow_run' && github.event.workflow_run.head_repository.full_name == github.repository && github.event.workflow_run.head_repository.fork != true)"
        let sameRepoGuard = "(\(sameOriginEvents) || \(prSameOriginGuard) || \(workflowRunSameOriginGuard))"
        let check = "needs.\(WorkflowAnalyzer.resolverJobName).outputs.use_local == 'true' && \(sameRepoGuard)"

        if match.isMatrix, let matrixVar = match.matrixVariable {
            return "${{ \(check) && (startsWith(\(matrixVar), 'macos') || startsWith(\(matrixVar), 'xcode')) && \(localJSON) || \(matrixVar) }}"
        }

        if let needsOutputExpr = match.needsOutputExpression {
            return "${{ \(check) && \(localJSON) || \(needsOutputExpr) }}"
        }

        let trimmed = match.originalRunsOn.trimmingCharacters(in: .whitespaces)
        if let labels = analyzer.parseInlineArray(trimmed), !labels.isEmpty {
            guard let jsonArray = encodeSafeJSONStringArray(labels) else {
                return nil
            }
            let escapedJSON = escapeGitHubActionsSingleQuotedString(jsonArray)
            return "${{ \(check) && \(localJSON) || fromJSON('\(escapedJSON)') }}"
        }

        let fallbackLabel = analyzer.trimQuotes(trimmed)
        guard isSafeFallbackLabel(fallbackLabel) else {
            return nil
        }
        let escapedFallback = escapeGitHubActionsSingleQuotedString(fallbackLabel)
        return "${{ \(check) && \(localJSON) || '\(escapedFallback)' }}"
    }

    private func isSafeFallbackLabel(_ label: String) -> Bool {
        guard !label.isEmpty else { return false }
        if label.contains("${{") {
            return false
        }
        for scalar in label.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.newlines.contains(scalar) {
                return false
            }
        }
        return true
    }

    private func escapeGitHubActionsSingleQuotedString(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "''")
    }

    private func encodeSafeJSONStringArray(_ labels: [String]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var encodedElements: [String] = []
        encodedElements.reserveCapacity(labels.count)

        for label in labels {
            guard isSafeFallbackLabel(label),
                  let data = try? encoder.encode(label),
                  let jsonElement = String(data: data, encoding: .utf8) else {
                return nil
            }
            encodedElements.append(jsonElement)
        }

        let jsonArray = "[\(encodedElements.joined(separator: ", "))]"
        guard (try? JSONSerialization.jsonObject(with: Data(jsonArray.utf8))) is [String] else {
            return nil
        }
        return jsonArray
    }

    private func buildResolverJobLines(indent: Int, runnerLabel: String) -> [String] {
        let safeRunnerLabel = RunnerLabelPolicy.sanitizedOrDefault(runnerLabel)
        let i0 = String(repeating: " ", count: indent)
        let i1 = String(repeating: " ", count: indent + 2)
        let i2 = String(repeating: " ", count: indent + 4)
        let i3 = String(repeating: " ", count: indent + 6)
        let i4 = String(repeating: " ", count: indent + 8)
        let i5 = String(repeating: " ", count: indent + 10)
        let i6 = String(repeating: " ", count: indent + 12)
        let i7 = String(repeating: " ", count: indent + 14)

        return [
            "\(i0)\(WorkflowAnalyzer.managedMarker)",
            "\(i0)\(WorkflowAnalyzer.resolverJobName):",
            "\(i1)runs-on: ubuntu-latest",
            "\(i1)permissions: {}",
            "\(i1)outputs:",
            "\(i2)use_local: ${{ steps.check.outputs.use_local }}",
            "\(i1)steps:",
            "\(i2)- id: check",
            "\(i3)env:",
            "\(i4)LOCAL_RUNNER_ENABLED: ${{ vars.\(AppSettings.actionsVariableName) }}",
            "\(i4)CHECK_TOKEN: ${{ secrets.LOCAL_RUNNER_CHECK_TOKEN }}",
            "\(i4)RUNNER_LABEL: \(safeRunnerLabel)",
            "\(i4)EVENT_NAME: ${{ github.event_name }}",
            "\(i4)HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}",
            "\(i4)BASE_REPO: ${{ github.repository }}",
            "\(i4)IS_FORK: ${{ github.event.pull_request.head.repo.fork }}",
            "\(i4)WORKFLOW_RUN_HEAD_REPO: ${{ github.event.workflow_run.head_repository.full_name }}",
            "\(i4)WORKFLOW_RUN_IS_FORK: ${{ github.event.workflow_run.head_repository.fork }}",
            "\(i3)run: |",
            "\(i4)if [ \"${LOCAL_RUNNER_ENABLED}\" != \"true\" ]; then",
            "\(i5)echo \"use_local=false\" >> \"$GITHUB_OUTPUT\"",
            "\(i5)exit 0",
            "\(i4)fi",
            "\(i4)case \"${EVENT_NAME}\" in",
            "\(i5)push|workflow_dispatch|schedule|release|merge_group)",
            "\(i6);;",
            "\(i5)pull_request|pull_request_target|pull_request_review|pull_request_review_comment)",
            "\(i6)if [ \"${IS_FORK}\" = \"true\" ] || [ -z \"${HEAD_REPO}\" ] || [ \"${HEAD_REPO}\" != \"${BASE_REPO}\" ]; then",
            "\(i7)echo \"use_local=false\" >> \"$GITHUB_OUTPUT\"",
            "\(i7)exit 0",
            "\(i6)fi",
            "\(i6);;",
            "\(i5)workflow_run)",
            "\(i6)if [ \"${WORKFLOW_RUN_IS_FORK}\" = \"true\" ] || [ -z \"${WORKFLOW_RUN_HEAD_REPO}\" ] || [ \"${WORKFLOW_RUN_HEAD_REPO}\" != \"${BASE_REPO}\" ]; then",
            "\(i7)echo \"use_local=false\" >> \"$GITHUB_OUTPUT\"",
            "\(i7)exit 0",
            "\(i6)fi",
            "\(i6);;",
            "\(i5)*)",
            "\(i6)echo \"use_local=false\" >> \"$GITHUB_OUTPUT\"",
            "\(i6)exit 0",
            "\(i6);;",
            "\(i4)esac",
            "\(i4)if [ -n \"${CHECK_TOKEN}\" ]; then",
            "\(i5)ONLINE=$(curl -fsSL \\",
            "\(i5)  -H \"Authorization: Bearer ${CHECK_TOKEN}\" \\",
            "\(i5)  -H \"Accept: application/vnd.github+json\" \\",
            "\(i5)  \"https://api.github.com/repos/${BASE_REPO}/actions/runners\" \\",
            "\(i5)  | jq --arg label \"${RUNNER_LABEL}\" '[.runners[] | select(.status == \"online\" and (.labels | map(.name) | index($label)))] | length' 2>/dev/null || echo \"0\")",
            "\(i5)if [ \"${ONLINE}\" -gt 0 ]; then",
            "\(i5)  echo \"use_local=true\" >> \"$GITHUB_OUTPUT\"",
            "\(i5)else",
            "\(i5)  echo \"use_local=false\" >> \"$GITHUB_OUTPUT\"",
            "\(i5)fi",
            "\(i4)else",
            "\(i5)echo \"use_local=true\" >> \"$GITHUB_OUTPUT\"",
            "\(i4)fi",
            ""
        ]
    }
}
