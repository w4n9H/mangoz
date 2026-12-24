import Foundation

/// 继续 / 返工（`work_continue`）的交底 prompt 拼接纯函数（P8 §4）。
///
/// 每个任务每次启动 worker 都是**全新会话**；交底 prompt 固定含：原任务单 + 当前 `git diff --stat` + 上次结果 + 新增要求。
public enum HandoffPrompt {
    public static let emptyChangesText = DiffSummary.emptyStatText

    /// `3 files changed, +86 −12` / `当前没有文件改动`（同 `git diff --stat` 口径）。
    public static func diffStatText(filesChanged: Int, additions: Int, deletions: Int) -> String {
        guard filesChanged > 0 else { return emptyChangesText }
        return "\(filesChanged) files changed, +\(additions) −\(deletions)"
    }

    public static func diffStatText(_ summary: DiffSummary) -> String {
        diffStatText(
            filesChanged: summary.filesChanged,
            additions: summary.additions,
            deletions: summary.deletions
        )
    }

    /// 拼交底 prompt。`diffStat` 为空串时按「当前没有文件改动」；`lastResult` 为空按「上次被中断」；
    /// `instruction` 为空 / 全空白按「无」。
    public static func build(
        prompt: String,
        diffStat: String,
        lastResult: String,
        instruction: String? = nil
    ) -> String {
        let statText = diffStat.trimmingCharacters(in: .whitespacesAndNewlines)
        let resultText = lastResult.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return """
        [接续任务] 你接手一个未完成的编码任务，在当前分支上接着干，不要重做已有改动。
        原任务单：\(prompt)
        当前改动（git diff --stat）：\(statText.isEmpty ? emptyChangesText : statText)
        上次结果：\(resultText.isEmpty ? "上次被中断" : resultText)
        新增要求：\(extra.isEmpty ? "无" : extra)
        """
    }
}
