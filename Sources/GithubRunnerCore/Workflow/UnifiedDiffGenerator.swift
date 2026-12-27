import Foundation

public enum UnifiedDiffGenerator {
    private enum EditOp {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    public static func generate(original: String, modified: String, path: String) -> String {
        guard original != modified else { return "" }

        let oldLines = original.components(separatedBy: .newlines)
        let newLines = modified.components(separatedBy: .newlines)
        let ops = computeDiffOps(old: oldLines, new: newLines)

        var output: [String] = [
            "--- a/\(path)",
            "+++ b/\(path)",
            "@@ -1,\(oldLines.count) +1,\(newLines.count) @@"
        ]

        for op in ops {
            switch op {
            case .equal(let line):
                output.append(" \(line)")
            case .delete(let line):
                output.append("-\(line)")
            case .insert(let line):
                output.append("+\(line)")
            }
        }

        return output.joined(separator: "\n")
    }

    private static func computeDiffOps(old: [String], new: [String]) -> [EditOp] {
        let m = old.count
        let n = new.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)

        if m > 0 && n > 0 {
            for i in stride(from: m - 1, through: 0, by: -1) {
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if old[i] == new[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        var ops: [EditOp] = []
        var i = 0
        var j = 0
        while i < m && j < n {
            if old[i] == new[j] {
                ops.append(.equal(old[i]))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                ops.append(.delete(old[i]))
                i += 1
            } else {
                ops.append(.insert(new[j]))
                j += 1
            }
        }
        while i < m {
            ops.append(.delete(old[i]))
            i += 1
        }
        while j < n {
            ops.append(.insert(new[j]))
            j += 1
        }
        return ops
    }
}
