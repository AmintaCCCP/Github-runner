import Foundation

public struct WorkflowPatchResult: Equatable, Sendable {
    public let originalContent: String
    public let patchedContent: String
    public let changed: Bool
    public let patchedJobNames: [String]
    public let diff: String

    public init(
        originalContent: String,
        patchedContent: String,
        changed: Bool,
        patchedJobNames: [String],
        diff: String
    ) {
        self.originalContent = originalContent
        self.patchedContent = patchedContent
        self.changed = changed
        self.patchedJobNames = patchedJobNames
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
        runnerLabel: String = AppSettings.defaultRunnerLabel
    ) -> WorkflowPatchResult {
        let analysis = analyzer.analyze(yaml: yaml)
        guard !analysis.isAlreadyManaged, !analysis.macOSJobs.isEmpty else {
            return WorkflowPatchResult(
                originalContent: yaml,
                patchedContent: yaml,
                changed: false,
                patchedJobNames: [],
                diff: ""
            )
        }

        let hasTrailingNewline = yaml.hasSuffix("\n")
        var lines = yaml.components(separatedBy: .newlines)
        if hasTrailingNewline && lines.last == "" {
            lines.removeLast()
        }

        guard let jobsHeaderIndex = analyzer.findTopLevelJobsIndex(in: lines) else {
            return WorkflowPatchResult(
                originalContent: yaml,
                patchedContent: yaml,
                changed: false,
                patchedJobNames: [],
                diff: ""
            )
        }

        let jobBlocks = analyzer.parseJobBlocks(lines: lines, jobsHeaderIndex: jobsHeaderIndex)
        let matchedByName = Dictionary(uniqueKeysWithValues: analysis.macOSJobs.map { ($0.jobName, $0) })
        let jobIndent = jobBlocks.first?.jobIndent ?? 2

        // Apply edits bottom-to-top so line indices remain valid
        var patchedJobNames: [String] = []
        for block in jobBlocks.reversed() {
            guard let match = matchedByName[block.name] else { continue }
            patchedJobNames.insert(block.name, at: 0)
            patchJobBlock(block: block, match: match, runnerLabel: runnerLabel, lines: &lines)
        }

        // Insert resolve-macos-runner job right after `jobs:`
        let resolverLines = buildResolverJobLines(indent: jobIndent, runnerLabel: runnerLabel)
        lines.insert(contentsOf: resolverLines, at: jobsHeaderIndex + 1)

        var patched = lines.joined(separator: "\n")
        if hasTrailingNewline {
            patched += "\n"
        }

        let diff = UnifiedDiffGenerator.generate(
            original: yaml,
            modified: patched,
            path: workflowPath
        )

        return WorkflowPatchResult(
            originalContent: yaml,
            patchedContent: patched,
            changed: patched != yaml,
            patchedJobNames: patchedJobNames,
            diff: diff
        )
    }

    // MARK: - Private Patching Helpers

    private func patchJobBlock(
        block: WorkflowAnalyzer.JobBlock,
        match: MacOSJobMatch,
        runnerLabel: String,
        lines: inout [String]
    ) {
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

        // 1. Update runs-on expression
        if let runsOnIdx = runsOnLineIndex {
            let newRunsOn = buildDynamicRunsOnExpression(match: match, runnerLabel: runnerLabel)
            lines[runsOnIdx] = "\(indentStr)runs-on: \(newRunsOn)"
        }

        // 2. Wire needs: resolve-macos-runner
        let resolver = WorkflowAnalyzer.resolverJobName
        if let needsIdx = needsLineIndex {
            let rawNeeds = analyzer.stripComment(lines[needsIdx]).trimmingCharacters(in: .whitespaces)
            let rhs = rawNeeds.dropFirst("needs:".count).trimmingCharacters(in: .whitespaces)

            if rhs.isEmpty {
                // Multi-line YAML list under `needs:`
                var alreadyContainsResolver = false
                var detectedListIndent = block.propertyIndent + 2
                var foundFirstItem = false
                for j in (needsIdx + 1)..<block.endLineIndex {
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
            } else if rhs.hasPrefix("[") && rhs.hasSuffix("]") {
                let inner = rhs.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                let items = inner.split(separator: ",").map {
                    analyzer.trimQuotes(String($0).trimmingCharacters(in: .whitespaces))
                }
                if !items.contains(resolver) {
                    let updated = inner.isEmpty ? "[\(resolver)]" : "[\(resolver), \(inner)]"
                    lines[needsIdx] = "\(indentStr)needs: \(updated)"
                }
            } else {
                let existing = analyzer.trimQuotes(rhs)
                if existing != resolver {
                    lines[needsIdx] = "\(indentStr)needs: [\(resolver), \(existing)]"
                }
            }
        } else if let runsOnIdx = runsOnLineIndex {
            lines.insert("\(indentStr)needs: \(resolver)", at: runsOnIdx)
        }
    }

    private func buildDynamicRunsOnExpression(match: MacOSJobMatch, runnerLabel: String) -> String {
        let localJSON = "fromJSON('[\"self-hosted\", \"macOS\", \"\(runnerLabel)\"]')"
        let check = "needs.\(WorkflowAnalyzer.resolverJobName).outputs.use_local == 'true'"

        if match.isMatrix, let matrixVar = match.matrixVariable {
            return "${{ \(check) && (startsWith(\(matrixVar), 'macos') || startsWith(\(matrixVar), 'xcode')) && \(localJSON) || \(matrixVar) }}"
        }

        if let needsOutputExpr = match.needsOutputExpression {
            return "${{ \(check) && \(localJSON) || \(needsOutputExpr) }}"
        }

        let trimmed = match.originalRunsOn.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            let inner = trimmed.dropFirst().dropLast()
            let labels = inner.split(separator: ",").map {
                analyzer.trimQuotes(String($0).trimmingCharacters(in: .whitespaces))
            }
            let escaped = labels.map { "\"\($0)\"" }.joined(separator: ", ")
            return "${{ \(check) && \(localJSON) || fromJSON('[\(escaped)]') }}"
        }

        let fallbackLabel = analyzer.trimQuotes(trimmed)
        return "${{ \(check) && \(localJSON) || '\(fallbackLabel)' }}"
    }

    private func buildResolverJobLines(indent: Int, runnerLabel: String) -> [String] {
        let i0 = String(repeating: " ", count: indent)
        let i1 = String(repeating: " ", count: indent + 2)
        let i2 = String(repeating: " ", count: indent + 4)
        let i3 = String(repeating: " ", count: indent + 6)
        let i4 = String(repeating: " ", count: indent + 8)
        let i5 = String(repeating: " ", count: indent + 10)

        return [
            "\(i0)\(WorkflowAnalyzer.managedMarker)",
            "\(i0)\(WorkflowAnalyzer.resolverJobName):",
            "\(i1)runs-on: ubuntu-latest",
            "\(i1)outputs:",
            "\(i2)use_local: ${{ steps.check.outputs.use_local }}",
            "\(i1)steps:",
            "\(i2)- id: check",
            "\(i3)env:",
            "\(i4)LOCAL_RUNNER_ENABLED: ${{ vars.\(AppSettings.actionsVariableName) }}",
            "\(i4)CHECK_TOKEN: ${{ secrets.LOCAL_RUNNER_CHECK_TOKEN }}",
            "\(i3)run: |",
            "\(i4)if [ \"${LOCAL_RUNNER_ENABLED}\" != \"true\" ]; then",
            "\(i5)echo \"use_local=false\" >> \"$GITHUB_OUTPUT\"",
            "\(i5)exit 0",
            "\(i4)fi",
            "\(i4)if [ -n \"${CHECK_TOKEN}\" ]; then",
            "\(i5)ONLINE=$(curl -fsSL \\",
            "\(i5)  -H \"Authorization: Bearer ${CHECK_TOKEN}\" \\",
            "\(i5)  -H \"Accept: application/vnd.github+json\" \\",
            "\(i5)  \"https://api.github.com/repos/${{ github.repository }}/actions/runners\" \\",
            "\(i5)  | jq '[.runners[] | select(.status == \"online\" and (.labels | map(.name) | index(\"\(runnerLabel)\")))] | length' 2>/dev/null || echo \"0\")",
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
