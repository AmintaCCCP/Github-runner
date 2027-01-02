import Foundation

public struct WorkflowAnalysisResult: Equatable, Sendable {
    public let isAlreadyManaged: Bool
    public let macOSJobs: [MacOSJobMatch]
    public let hasResolverJob: Bool

    public var hasMacOSJobs: Bool { !macOSJobs.isEmpty }
    public var unmanagedMacOSJobs: [MacOSJobMatch] { macOSJobs.filter { !$0.isManaged } }
    public var hasUnmanagedMacOSJobs: Bool { !unmanagedMacOSJobs.isEmpty }

    public init(
        isAlreadyManaged: Bool,
        macOSJobs: [MacOSJobMatch],
        hasResolverJob: Bool = false
    ) {
        self.isAlreadyManaged = isAlreadyManaged
        self.macOSJobs = macOSJobs
        self.hasResolverJob = hasResolverJob
    }
}

public struct WorkflowAnalyzer: Sendable {
    public static let managedMarker = "# managed-by: github-local-runner"
    public static let resolverJobName = "resolve-macos-runner"

    // 预编译静态正则常量，避免逐作业与逐行分析热路径重复构造 NSRegularExpression
    private static let macOSTokenRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\b(?:macos|xcode)-[a-z0-9._-]+"#, options: [.caseInsensitive])
    }()
    private static let standaloneNeedsOutputRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^\$\{\{\s*(needs\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+))\s*\}\}$"#)
    }()
    private static let allNeedsOutputsRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\b(needs\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+))\b"#)
    }()
    private static let matrixVariableRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\$\{\{\s*(matrix\.[A-Za-z0-9_.-]+)\s*\}\}"#)
    }()

    public init() {}

    /// 供 `WorkflowAnalyzer` 与 `WorkflowPatcher` 复用的单次解析结构，消除补丁阶段的二次切行与块解析。
    struct ParsedWorkflow {
        let analysis: WorkflowAnalysisResult
        let lines: [String]
        let hasTrailingNewline: Bool
        let jobsHeaderIndex: Int?
        let jobBlocks: [JobBlock]
    }

    public func analyze(yaml: String) -> WorkflowAnalysisResult {
        analyzeWithStructure(yaml: yaml).analysis
    }

    func analyzeWithStructure(yaml: String) -> ParsedWorkflow {
        let hasFileManagedMarker = yaml.contains(Self.managedMarker)
            || yaml.contains("\(Self.resolverJobName):")
            || yaml.contains("vars.\(AppSettings.actionsVariableName)")

        let hasTrailingNewline = yaml.hasSuffix("\n")
        var lines = yaml.components(separatedBy: .newlines)
        if hasTrailingNewline && lines.last == "" {
            lines.removeLast()
        }

        guard let jobsHeaderIndex = findTopLevelJobsIndex(in: lines) else {
            let analysis = WorkflowAnalysisResult(
                isAlreadyManaged: hasFileManagedMarker,
                macOSJobs: [],
                hasResolverJob: false
            )
            return ParsedWorkflow(
                analysis: analysis,
                lines: lines,
                hasTrailingNewline: hasTrailingNewline,
                jobsHeaderIndex: nil,
                jobBlocks: []
            )
        }

        let jobBlocks = parseJobBlocks(lines: lines, jobsHeaderIndex: jobsHeaderIndex)
        // 仅构建一次作业名映射字典，遇到重复作业名时保留首个定义以防崩溃
        let blocksByName = Dictionary(jobBlocks.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let hasResolverJob = jobBlocks.contains { $0.name == Self.resolverJobName }
        var matches: [MacOSJobMatch] = []

        for block in jobBlocks {
            if block.name == Self.resolverJobName {
                continue
            }
            if let match = analyzeJobBlock(block, blocksByName: blocksByName, lines: lines) {
                matches.append(match)
            }
        }

        // 任务级接管判定：仅当不存在未接管 macOS 任务时才认为整个工作流已接管，
        // 避免已有 resolve-macos-runner 后新增的 macOS 任务被误判为已接管。
        let hasUnmanaged = matches.contains { !$0.isManaged }
        let isManaged: Bool
        if matches.isEmpty {
            isManaged = hasFileManagedMarker || hasResolverJob
        } else {
            isManaged = !hasUnmanaged && (hasFileManagedMarker || hasResolverJob || matches.allSatisfy(\.isManaged))
        }

        let analysis = WorkflowAnalysisResult(
            isAlreadyManaged: isManaged,
            macOSJobs: matches,
            hasResolverJob: hasResolverJob
        )
        return ParsedWorkflow(
            analysis: analysis,
            lines: lines,
            hasTrailingNewline: hasTrailingNewline,
            jobsHeaderIndex: jobsHeaderIndex,
            jobBlocks: jobBlocks
        )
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

    private struct NeedsOutputReference {
        let fullExpression: String
        let jobName: String
        let outputName: String
    }

    private func analyzeJobBlock(_ block: JobBlock, blocksByName: [String: JobBlock], lines: [String]) -> MacOSJobMatch? {
        var runsOnValue: String?
        var runsOnLineIndex: Int?

        for i in block.startLineIndex..<block.endLineIndex {
            let line = lines[i]
            let indent = leadingSpaces(line)
            if indent != block.propertyIndent { continue }

            let cleaned = stripComment(line).trimmingCharacters(in: .whitespaces)
            if cleaned.hasPrefix("runs-on:") {
                let rawValue = cleaned.dropFirst("runs-on:".count).trimmingCharacters(in: .whitespaces)
                runsOnValue = rawValue
                runsOnLineIndex = i
                break
            }
        }

        guard let value = runsOnValue, let runsOnIdx = runsOnLineIndex else { return nil }

        // 支持 YAML 多行块序列格式的 runs-on:
        if value.isEmpty {
            let labels = extractBlockSequenceItems(
                startAfter: runsOnIdx,
                blockEnd: block.endLineIndex,
                propertyIndent: block.propertyIndent,
                lines: lines
            )
            guard !labels.isEmpty, labels.contains(where: { isMacOSLabel($0) }) else {
                return nil
            }
            let normalizedArray = "[\(labels.joined(separator: ", "))]"
            return MacOSJobMatch(
                jobName: block.name,
                originalRunsOn: normalizedArray,
                isMatrix: false,
                matrixVariable: nil,
                needsOutputExpression: nil,
                isManaged: false
            )
        }

        // Already dynamic with LOCAL_RUNNER_ENABLED or resolve-macos-runner
        if value.contains("resolve-macos-runner") || value.contains(AppSettings.actionsVariableName) {
            return MacOSJobMatch(
                jobName: block.name,
                originalRunsOn: value,
                isMatrix: value.contains("matrix."),
                matrixVariable: extractMatrixVariable(from: value),
                isManaged: true
            )
        }

        // Matrix expression: ${{ matrix.os }} / ${{ matrix.platform }}
        if let matrixVar = extractMatrixVariable(from: value) {
            if isFallbackIdentifier(block.name) {
                return nil
            }
            // 仅在命中矩阵表达式且非回退作业时按需扫描 matrix 块
            if blockContainsMacOSMatrix(block, blocksByName: blocksByName, lines: lines) {
                return MacOSJobMatch(
                    jobName: block.name,
                    originalRunsOn: value,
                    isMatrix: true,
                    matrixVariable: matrixVar,
                    isManaged: false
                )
            }
            return nil
        }

        // Needs output expression: ${{ needs.scope.outputs.macos_primary }}
        if let needsRef = extractStandaloneNeedsOutput(from: value) {
            // Preserve cloud-fallback jobs (e.g. build-macos-fallback / macos_fallback) untouched
            if isFallbackIdentifier(block.name) || isFallbackIdentifier(needsRef.outputName) {
                return nil
            }
            if containsMacOSKeyword(block.name) || containsMacOSKeyword(needsRef.outputName) {
                return MacOSJobMatch(
                    jobName: block.name,
                    originalRunsOn: value,
                    isMatrix: false,
                    matrixVariable: nil,
                    needsOutputExpression: needsRef.fullExpression,
                    isManaged: false
                )
            }
            return nil
        }

        // Direct scalar or inline array containing macos-* or xcode-*
        let unquoted = trimQuotes(value)
        if isMacOSLabel(unquoted) || isMacOSInlineArray(value) {
            return MacOSJobMatch(
                jobName: block.name,
                originalRunsOn: value,
                isMatrix: false,
                matrixVariable: nil,
                isManaged: false
            )
        }

        return nil
    }

    func findBlockSequenceRange(
        startAfter headerLineIndex: Int,
        blockEnd: Int,
        propertyIndent: Int,
        lines: [String]
    ) -> ClosedRange<Int>? {
        var lastItemIndex: Int?
        for j in (headerLineIndex + 1)..<blockEnd {
            let subLine = lines[j]
            let subTrimmed = stripComment(subLine).trimmingCharacters(in: .whitespaces)
            if subTrimmed.isEmpty {
                continue
            }
            let subIndent = leadingSpaces(subLine)
            if subIndent < propertyIndent || (subIndent == propertyIndent && !subTrimmed.hasPrefix("-")) {
                break
            }
            if subTrimmed.hasPrefix("-") {
                lastItemIndex = j
            } else {
                break
            }
        }
        guard let lastItemIndex else { return nil }
        return (headerLineIndex + 1)...lastItemIndex
    }

    private func extractBlockSequenceItems(
        startAfter headerLineIndex: Int,
        blockEnd: Int,
        propertyIndent: Int,
        lines: [String]
    ) -> [String] {
        guard let range = findBlockSequenceRange(
            startAfter: headerLineIndex,
            blockEnd: blockEnd,
            propertyIndent: propertyIndent,
            lines: lines
        ) else {
            return []
        }

        var items: [String] = []
        for j in range {
            let subTrimmed = stripComment(lines[j]).trimmingCharacters(in: .whitespaces)
            guard subTrimmed.hasPrefix("-") else { continue }
            let item = trimQuotes(String(subTrimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
            if !item.isEmpty {
                items.append(item)
            }
        }
        return items
    }

    private func blockContainsMacOSMatrix(_ block: JobBlock, blocksByName: [String: JobBlock], lines: [String]) -> Bool {
        var inMatrix = false
        var matrixIndent = 0
        var matrixContentLines: [String] = []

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

            if trimmed.hasPrefix("matrix:") {
                // Inline matrix expression, e.g. `matrix: ${{ fromJSON(needs.select-macos-runner.outputs.macos) }}`
                let rhs = String(trimmed.dropFirst("matrix:".count)).trimmingCharacters(in: .whitespaces)
                if !rhs.isEmpty {
                    matrixContentLines.append(rhs)
                }
                continue
            }

            if inMatrix {
                if indent <= matrixIndent {
                    inMatrix = false
                } else {
                    matrixContentLines.append(trimmed)
                }
            }
        }

        guard !matrixContentLines.isEmpty else { return false }

        // 1. Static matrix containing literal macos-* or xcode-* labels
        for content in matrixContentLines {
            if matchesMacOSToken(content) {
                return true
            }
        }

        // 2. Dynamic matrix referencing needs.<job>.outputs.<output> (e.g. fromJSON(needs.select-macos-runner.outputs.macos))
        for content in matrixContentLines {
            let refs = extractAllNeedsOutputs(from: content)
            for ref in refs {
                if isFallbackIdentifier(ref.outputName) {
                    continue
                }
                if containsMacOSKeyword(block.name) || containsMacOSKeyword(ref.outputName) {
                    return true
                }
                if !containsNonMacOSPlatformKeyword(block.name) && !containsNonMacOSPlatformKeyword(ref.outputName) {
                    if containsMacOSKeyword(ref.jobName) {
                        return true
                    }
                    if let upstreamBlock = blocksByName[ref.jobName],
                       !blockDeclaresDedicatedMacOSOutput(upstreamBlock, lines: lines),
                       blockBodyMentionsMacOSRunner(upstreamBlock, lines: lines) {
                        return true
                    }
                }
            }
        }

        return false
    }

    private func blockDeclaresDedicatedMacOSOutput(_ block: JobBlock, lines: [String]) -> Bool {
        var inOutputs = false
        for i in block.startLineIndex..<block.endLineIndex {
            let line = lines[i]
            let trimmed = stripComment(line).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = leadingSpaces(line)

            if indent == block.propertyIndent {
                if trimmed == "outputs:" {
                    inOutputs = true
                    continue
                } else if inOutputs {
                    break
                }
            } else if inOutputs && indent > block.propertyIndent {
                if let colonIdx = trimmed.firstIndex(of: ":") {
                    let outputKey = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                    if containsMacOSKeyword(outputKey) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func blockBodyMentionsMacOSRunner(_ block: JobBlock, lines: [String]) -> Bool {
        for i in block.startLineIndex..<block.endLineIndex {
            let cleaned = stripComment(lines[i])
            if matchesMacOSToken(cleaned) {
                return true
            }
        }
        return false
    }

    private func matchesMacOSToken(_ text: String) -> Bool {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return Self.macOSTokenRegex.firstMatch(in: text, range: nsRange) != nil
    }

    private func containsMacOSKeyword(_ identifier: String) -> Bool {
        identifier.lowercased().contains("macos")
    }

    private func isFallbackIdentifier(_ identifier: String) -> Bool {
        identifier.lowercased().contains("fallback")
    }

    private func containsNonMacOSPlatformKeyword(_ identifier: String) -> Bool {
        let lower = identifier.lowercased()
        return lower.contains("linux") || lower.contains("ubuntu") || lower.contains("windows") || lower.contains("win32") || lower.contains("win64")
    }

    private func extractStandaloneNeedsOutput(from runsOnValue: String) -> NeedsOutputReference? {
        let unquoted = trimQuotes(runsOnValue)
        let nsRange = NSRange(unquoted.startIndex..<unquoted.endIndex, in: unquoted)
        guard let match = Self.standaloneNeedsOutputRegex.firstMatch(in: unquoted, range: nsRange),
              let fullRange = Range(match.range(at: 1), in: unquoted),
              let jobRange = Range(match.range(at: 2), in: unquoted),
              let outputRange = Range(match.range(at: 3), in: unquoted) else {
            return nil
        }
        return NeedsOutputReference(
            fullExpression: String(unquoted[fullRange]),
            jobName: String(unquoted[jobRange]),
            outputName: String(unquoted[outputRange])
        )
    }

    private func extractAllNeedsOutputs(from text: String) -> [NeedsOutputReference] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return Self.allNeedsOutputsRegex.matches(in: text, range: nsRange).compactMap { match in
            guard let fullRange = Range(match.range(at: 1), in: text),
                  let jobRange = Range(match.range(at: 2), in: text),
                  let outputRange = Range(match.range(at: 3), in: text) else {
                return nil
            }
            return NeedsOutputReference(
                fullExpression: String(text[fullRange]),
                jobName: String(text[jobRange]),
                outputName: String(text[outputRange])
            )
        }
    }

    func extractMatrixVariable(from runsOnValue: String) -> String? {
        let nsRange = NSRange(runsOnValue.startIndex..<runsOnValue.endIndex, in: runsOnValue)
        guard let match = Self.matrixVariableRegex.firstMatch(in: runsOnValue, range: nsRange),
              let range = Range(match.range(at: 1), in: runsOnValue) else {
            return nil
        }
        return String(runsOnValue[range])
    }

    func isMacOSLabel(_ label: String) -> Bool {
        // 仅接受合法 Runner 标签字符集，防止含单引号或表达式运算符的伪造 runs-on 被当作普通静态标签接管
        guard RunnerLabelPolicy.isValid(label) else {
            return false
        }
        let lower = label.lowercased()
        if lower.hasPrefix("macos-") {
            return lower.count > "macos-".count
        }
        if lower.hasPrefix("xcode-") {
            return lower.count > "xcode-".count
        }
        return false
    }

    /// 解析 YAML 行内数组（如 `[macos-15, "arm64"]` 或 `[]`）；非数组格式返回 `nil`。
    func parseInlineArray(_ raw: String) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.hasPrefix("["), trimmed.hasSuffix("]") else {
            return nil
        }
        let inner = trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        if inner.isEmpty {
            return []
        }
        return inner
            .split(separator: ",")
            .map { trimQuotes(String($0).trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }

    func isMacOSInlineArray(_ raw: String) -> Bool {
        guard let parts = parseInlineArray(raw) else { return false }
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
