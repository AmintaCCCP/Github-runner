import Foundation

public struct WorkflowAnalysisResult: Equatable, Sendable {
    public let isAlreadyManaged: Bool
    public let macOSJobs: [MacOSJobMatch]

    public var hasMacOSJobs: Bool { !macOSJobs.isEmpty }

    public init(isAlreadyManaged: Bool, macOSJobs: [MacOSJobMatch]) {
        self.isAlreadyManaged = isAlreadyManaged
        self.macOSJobs = macOSJobs
    }
}

public struct WorkflowAnalyzer: Sendable {
    public static let managedMarker = "# managed-by: github-local-runner"
    public static let resolverJobName = "resolve-macos-runner"

    public init() {}

    public func analyze(yaml: String) -> WorkflowAnalysisResult {
        let isManaged = yaml.contains(Self.managedMarker)
            || yaml.contains("\(Self.resolverJobName):")
            || yaml.contains("vars.\(AppSettings.actionsVariableName)")

        let lines = yaml.components(separatedBy: .newlines)
        guard let jobsHeaderIndex = findTopLevelJobsIndex(in: lines) else {
            return WorkflowAnalysisResult(isAlreadyManaged: isManaged, macOSJobs: [])
        }

        let jobBlocks = parseJobBlocks(lines: lines, jobsHeaderIndex: jobsHeaderIndex)
        var matches: [MacOSJobMatch] = []

        for block in jobBlocks {
            if block.name == Self.resolverJobName {
                continue
            }
            if let match = analyzeJobBlock(block, lines: lines) {
                matches.append(match)
            }
        }

        return WorkflowAnalysisResult(isAlreadyManaged: isManaged, macOSJobs: matches)
    }

    // MARK: - Internal Parsing Helpers

    struct JobBlock {
        let name: String
        let headerLineIndex: Int
        let startLineIndex: Int
        let endLineIndex: Int // exclusive
        let jobIndent: Int
        let propertyIndent: Int
    }

    func findTopLevelJobsIndex(in lines: [String]) -> Int? {
        for (index, rawLine) in lines.enumerated() {
            let trimmed = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            if trimmed == "jobs:" && leadingSpaces(rawLine) == 0 {
                return index
            }
        }
        return nil
    }

    func parseJobBlocks(lines: [String], jobsHeaderIndex: Int) -> [JobBlock] {
        var blocks: [JobBlock] = []
        var detectedJobIndent: Int?
        var currentJobName: String?
        var currentHeaderIndex: Int?

        let total = lines.count
        var jobsEndIndex = total

        for i in (jobsHeaderIndex + 1)..<total {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            let indent = leadingSpaces(line)
            if indent == 0 {
                // Next top-level YAML key ends `jobs:`
                jobsEndIndex = i
                break
            }

            if detectedJobIndent == nil {
                detectedJobIndent = indent
            }

            if let jobIndent = detectedJobIndent, indent == jobIndent {
                let uncommented = stripComment(trimmed).trimmingCharacters(in: .whitespaces)
                if uncommented.hasSuffix(":") {
                    if let name = currentJobName, let headerIdx = currentHeaderIndex {
                        let propIndent = detectPropertyIndent(lines: lines, start: headerIdx + 1, end: i, fallback: jobIndent + 2)
                        blocks.append(
                            JobBlock(
                                name: name,
                                headerLineIndex: headerIdx,
                                startLineIndex: headerIdx + 1,
                                endLineIndex: i,
                                jobIndent: jobIndent,
                                propertyIndent: propIndent
                            )
                        )
                    }
                    currentJobName = String(uncommented.dropLast()).trimmingCharacters(in: .whitespaces)
                    currentHeaderIndex = i
                }
            }
        }

        if let name = currentJobName, let headerIdx = currentHeaderIndex, let jobIndent = detectedJobIndent {
            let propIndent = detectPropertyIndent(lines: lines, start: headerIdx + 1, end: jobsEndIndex, fallback: jobIndent + 2)
            blocks.append(
                JobBlock(
                    name: name,
                    headerLineIndex: headerIdx,
                    startLineIndex: headerIdx + 1,
                    endLineIndex: jobsEndIndex,
                    jobIndent: jobIndent,
                    propertyIndent: propIndent
                )
            )
        }

        return blocks
    }

    private func detectPropertyIndent(lines: [String], start: Int, end: Int, fallback: Int) -> Int {
        for i in start..<end {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            return leadingSpaces(lines[i])
        }
        return fallback
    }

    private func analyzeJobBlock(_ block: JobBlock, lines: [String]) -> MacOSJobMatch? {
        var runsOnValue: String?
        let matrixHasMacOS = blockContainsMacOSMatrix(block, lines: lines)

        for i in block.startLineIndex..<block.endLineIndex {
            let line = lines[i]
            let indent = leadingSpaces(line)
            if indent != block.propertyIndent { continue }

            let cleaned = stripComment(line).trimmingCharacters(in: .whitespaces)
            if cleaned.hasPrefix("runs-on:") {
                let rawValue = cleaned.dropFirst("runs-on:".count).trimmingCharacters(in: .whitespaces)
                runsOnValue = rawValue
                break
            }
        }

        guard let value = runsOnValue, !value.isEmpty else { return nil }

        // Already dynamic with LOCAL_RUNNER_ENABLED or resolve-macos-runner
        if value.contains("resolve-macos-runner") || value.contains(AppSettings.actionsVariableName) {
            return MacOSJobMatch(
                jobName: block.name,
                originalRunsOn: value,
                isMatrix: value.contains("matrix."),
                matrixVariable: extractMatrixVariable(from: value)
            )
        }

        // Matrix expression: ${{ matrix.os }}
        if let matrixVar = extractMatrixVariable(from: value) {
            if matrixHasMacOS {
                return MacOSJobMatch(
                    jobName: block.name,
                    originalRunsOn: value,
                    isMatrix: true,
                    matrixVariable: matrixVar
                )
            }
            return nil
        }

        // Direct scalar or inline array containing macos-*
        let unquoted = trimQuotes(value)
        if isMacOSLabel(unquoted) || isMacOSInlineArray(value) {
            return MacOSJobMatch(
                jobName: block.name,
                originalRunsOn: value,
                isMatrix: false,
                matrixVariable: nil
            )
        }

        return nil
    }

    private func blockContainsMacOSMatrix(_ block: JobBlock, lines: [String]) -> Bool {
        var inMatrix = false
        var matrixIndent = 0
        for i in block.startLineIndex..<block.endLineIndex {
            let line = lines[i]
            let trimmed = stripComment(line).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = leadingSpaces(line)

            if trimmed == "matrix:" {
                inMatrix = true
                matrixIndent = indent
                continue
            }

            if inMatrix {
                if indent <= matrixIndent {
                    inMatrix = false
                } else if trimmed.lowercased().contains("macos-") || trimmed.lowercased().contains("macos") {
                    if matchesMacOSToken(trimmed) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func matchesMacOSToken(_ text: String) -> Bool {
        let lower = text.lowercased()
        let pattern = #"\bmacos-[a-z0-9._-]+"#
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    func extractMatrixVariable(from runsOnValue: String) -> String? {
        let pattern = #"\$\{\{\s*(matrix\.[A-Za-z0-9_.-]+)\s*\}\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(runsOnValue.startIndex..<runsOnValue.endIndex, in: runsOnValue)
        guard let match = regex.firstMatch(in: runsOnValue, range: nsRange),
              let range = Range(match.range(at: 1), in: runsOnValue) else {
            return nil
        }
        return String(runsOnValue[range])
    }

    func isMacOSLabel(_ label: String) -> Bool {
        label.lowercased().hasPrefix("macos-")
    }

    func isMacOSInlineArray(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") else { return false }
        let inner = trimmed.dropFirst().dropLast()
        let parts = inner.split(separator: ",").map { trimQuotes(String($0).trimmingCharacters(in: .whitespaces)) }
        return parts.contains { isMacOSLabel($0) }
    }

    func trimQuotes(_ s: String) -> String {
        var result = s.trimmingCharacters(in: .whitespaces)
        if (result.hasPrefix("\"") && result.hasSuffix("\"")) || (result.hasPrefix("'") && result.hasSuffix("'")) {
            if result.count >= 2 {
                result = String(result.dropFirst().dropLast())
            }
        }
        return result
    }

    func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 2
            } else {
                break
            }
        }
        return count
    }

    func stripComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        for (idx, ch) in line.enumerated() {
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                let end = line.index(line.startIndex, offsetBy: idx)
                return String(line[..<end])
            }
        }
        return line
    }
}
