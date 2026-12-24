import Foundation

/// 一个 diff hunk（unified `-U3`）：`@@ … @@` 头 + 原始行（行首带 ` ` / `+` / `-`）。
public struct DiffHunk: Equatable, Sendable {
    public var header: String
    public var lines: [String]

    public init(header: String, lines: [String] = []) {
        self.header = header
        self.lines = lines
    }
}

/// 一个文件的 diff 摘要（路径 + 增删行数 + hunk）。
public struct DiffFile: Equatable, Sendable {
    public var path: String
    public var oldPath: String?
    public var additions: Int
    public var deletions: Int
    public var binary: Bool
    public var hunks: [DiffHunk]

    public init(
        path: String,
        oldPath: String? = nil,
        additions: Int = 0,
        deletions: Int = 0,
        binary: Bool = false,
        hunks: [DiffHunk] = []
    ) {
        self.path = path
        self.oldPath = oldPath
        self.additions = additions
        self.deletions = deletions
        self.binary = binary
        self.hunks = hunks
    }
}

/// 一个任务相对基线 commit 的完整 diff 摘要（`git diff --numstat` + `-U3` 解析的纯模型）。
public struct DiffSummary: Equatable, Sendable {
    public var files: [DiffFile]

    public init(files: [DiffFile] = []) {
        self.files = files
    }

    public var filesChanged: Int { files.count }
    public var additions: Int { files.reduce(0) { $0 + $1.additions } }
    public var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    public var isEmpty: Bool { files.isEmpty }
    public var changedPaths: [String] { files.map(\.path) }

    /// 「3 files changed, +86 −12」/「当前没有文件改动」（交底 prompt 的 diff stat）。
    public var statLine: String {
        guard !files.isEmpty else { return DiffSummary.emptyStatText }
        return "\(files.count) files changed, +\(additions) −\(deletions)"
    }

    /// 「3 个文件 +86 −12」/「跑完了，没有产出文件改动」用的短句（唤醒模板用）。
    public var chineseStatLine: String {
        guard !files.isEmpty else { return "没有产出文件改动" }
        return "\(files.count) 个文件 +\(additions) −\(deletions)"
    }

    public static let emptyStatText = "当前没有文件改动"

    /// 给人 / 模型看的文本（文件头 + 增删行数 + hunk）；超过 `maxChars` 截断并提示去工作台看。
    public func render(maxChars: Int = 6_000) -> String {
        guard !files.isEmpty else { return DiffSummary.emptyStatText }
        var lines: [String] = [statLine]
        for file in files {
            lines.append("")
            lines.append("\(file.path) (+\(file.additions) −\(file.deletions))")
            if file.binary {
                lines.append("(binary file)")
                continue
            }
            for hunk in file.hunks {
                lines.append(hunk.header)
                lines.append(contentsOf: hunk.lines)
            }
        }
        let text = lines.joined(separator: "\n")
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars)) + "\n…（diff 过长，已截断；完整内容在工作台查看）"
    }

    // MARK: - 解析

    /// 解析 `git diff --numstat` 与 `git diff -U3` 文本。缺一份也能出结果（数字优先取 numstat，缺则按 hunk 数）。
    public static func parse(numstat: String, diff: String) -> DiffSummary {
        var stats: [String: (adds: Int, dels: Int, binary: Bool)] = [:]
        for rawLine in numstat.split(separator: "\n", omittingEmptySubsequences: true) {
            let columns = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 3 else { continue }
            let addText = String(columns[0]).trimmingCharacters(in: .whitespaces)
            let delText = String(columns[1]).trimmingCharacters(in: .whitespaces)
            let rawPath = columns.dropFirst(2).joined(separator: "\t")
            let path = normalizedNumstatPath(rawPath)
            guard !path.isEmpty else { continue }
            let binary = addText == "-" || delText == "-"
            stats[path] = (
                adds: Int(addText) ?? 0,
                dels: Int(delText) ?? 0,
                binary: binary
            )
        }

        var parsed: [DiffFile] = []
        var current: DiffFile?
        var currentHunkIndex: Int?

        func flush() {
            guard var file = current else { return }
            if file.path.isEmpty, let old = file.oldPath { file.path = old }
            current = nil
            currentHunkIndex = nil
            guard !file.path.isEmpty else { return }
            if let stat = stats[file.path] {
                file.additions = stat.adds
                file.deletions = stat.dels
                if stat.binary { file.binary = true }
            } else if let old = file.oldPath, let stat = stats[old] {
                file.additions = stat.adds
                file.deletions = stat.dels
                if stat.binary { file.binary = true }
            } else if !file.binary {
                var adds = 0
                var dels = 0
                for hunk in file.hunks {
                    for line in hunk.lines {
                        if line.hasPrefix("+") { adds += 1 }
                        if line.hasPrefix("-") { dels += 1 }
                    }
                }
                file.additions = adds
                file.deletions = dels
            }
            parsed.append(file)
        }

        // git diff 以换行结尾：去掉末尾那一刀，免得最后一行空串混进 hunk
        var diffText = diff
        if diffText.hasSuffix("\n") { diffText.removeLast() }
        for rawLine in diffText.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("diff --git ") {
                flush()
                current = DiffFile(path: "")
                continue
            }
            guard current != nil else { continue }
            if line.hasPrefix("--- ") {
                let path = stripDiffPathPrefix(String(line.dropFirst(4)))
                if path == "/dev/null" {
                    current?.oldPath = nil
                } else if !path.isEmpty {
                    current?.oldPath = path
                }
                continue
            }
            if line.hasPrefix("+++ ") {
                let path = stripDiffPathPrefix(String(line.dropFirst(4)))
                if path != "/dev/null", !path.isEmpty {
                    current?.path = path
                }
                continue
            }
            if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
                current?.binary = true
                continue
            }
            if line.hasPrefix("@@") {
                var hunks = current?.hunks ?? []
                hunks.append(DiffHunk(header: line))
                current?.hunks = hunks
                currentHunkIndex = hunks.count - 1
                continue
            }
            if let index = currentHunkIndex, line != "\\ No newline at end of file" {
                current?.hunks[index].lines.append(line)
            }
        }
        flush()

        // numstat 里有、diff 里没解析到的文件（如仅改权限 / rename 无内容）也补上
        let parsedPaths = Set(parsed.map(\.path))
        for (path, stat) in stats where !parsedPaths.contains(path) {
            parsed.append(DiffFile(
                path: path,
                additions: stat.adds,
                deletions: stat.dels,
                binary: stat.binary
            ))
        }
        return DiffSummary(files: parsed)
    }

    /// numstat 的 rename 记法归一成新路径：`old => new` / `dir/{old => new}/file`。
    static func normalizedNumstatPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains(" => ") else { return trimmed }
        if let open = trimmed.range(of: "{"), let close = trimmed.range(of: "}") {
            let prefix = String(trimmed[..<open.lowerBound])
            let inner = String(trimmed[open.upperBound..<close.lowerBound])
            let suffix = String(trimmed[close.upperBound...])
            let newPart = inner.components(separatedBy: " => ").last ?? inner
            return prefix + newPart + suffix
        }
        return trimmed.components(separatedBy: " => ").last ?? trimmed
    }

    /// 去掉 `a/` / `b/` 前缀与尾随制表位（`git diff` 的文件头格式）。
    private static func stripDiffPathPrefix(_ raw: String) -> String {
        var text = raw
        if let tab = text.firstIndex(of: "\t") {
            text = String(text[..<tab])
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("a/") || text.hasPrefix("b/") {
            text = String(text.dropFirst(2))
        }
        return text
    }
}
