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
        // 1. 线性裁剪公共前缀与公共后缀，避免大文件产生二次方内存与时间开销
        let minCount = min(old.count, new.count)
        var prefixCount = 0
        while prefixCount < minCount && old[prefixCount] == new[prefixCount] {
            prefixCount += 1
        }

        let remainingMin = minCount - prefixCount
        var suffixCount = 0
        while suffixCount < remainingMin
            && old[old.count - 1 - suffixCount] == new[new.count - 1 - suffixCount]
        {
            suffixCount += 1
        }

        let oldMiddle = Array(old[prefixCount..<(old.count - suffixCount)])
        let newMiddle = Array(new[prefixCount..<(new.count - suffixCount)])

        // 2. 仅对差异中间切片使用标准库 Myers 算法 (Collection.difference(from:))
        let diff = newMiddle.difference(from: oldMiddle)
        var removedOffsets = Set<Int>()
        removedOffsets.reserveCapacity(diff.removals.count)
        for change in diff.removals {
            if case let .remove(offset, _, _) = change {
                removedOffsets.insert(offset)
            }
        }

        var insertedOffsets = Set<Int>()
        insertedOffsets.reserveCapacity(diff.insertions.count)
        for change in diff.insertions {
            if case let .insert(offset, _, _) = change {
                insertedOffsets.insert(offset)
            }
        }

        var ops: [EditOp] = []
        ops.reserveCapacity(old.count + diff.insertions.count)

        for i in 0..<prefixCount {
            ops.append(.equal(old[i]))
        }

        // 双指针按先 delete 后 insert 的稳定顺序归并中间差异
        var oldIdx = 0
        var newIdx = 0
        while oldIdx < oldMiddle.count || newIdx < newMiddle.count {
            if oldIdx < oldMiddle.count && removedOffsets.contains(oldIdx) {
                ops.append(.delete(oldMiddle[oldIdx]))
                oldIdx += 1
            } else if newIdx < newMiddle.count && insertedOffsets.contains(newIdx) {
                ops.append(.insert(newMiddle[newIdx]))
                newIdx += 1
            } else if oldIdx < oldMiddle.count && newIdx < newMiddle.count {
                ops.append(.equal(oldMiddle[oldIdx]))
                oldIdx += 1
                newIdx += 1
            } else if oldIdx < oldMiddle.count {
                ops.append(.delete(oldMiddle[oldIdx]))
                oldIdx += 1
            } else {
                ops.append(.insert(newMiddle[newIdx]))
                newIdx += 1
            }
        }

        for i in (old.count - suffixCount)..<old.count {
            ops.append(.equal(old[i]))
        }

        return ops
    }
}
