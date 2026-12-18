import Foundation

/// 中文 bigram 分词（技术方案① §04 / P2 §8.3）：写入 `recall_fts.toks` 与查询表达式走**同一个实现**。
///
/// - 中文（Han）连续段：相邻两字成一个 token（"今天天气不错" → "今天 天天 天气 气不 不错"）；
///   单字段原样保留（"拿铁" 两字词 → 单 token "拿铁"）；
/// - 拉丁 / 数字连续段：整段小写按词保留；
/// - 其余（标点 / 空白 / 符号）：分隔符。
public enum Bigram {
    /// 切成 token 序列。
    public static func tokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var hanRun: [Character] = []
        var wordRun = ""

        func flushHan() {
            guard !hanRun.isEmpty else { return }
            if hanRun.count == 1 {
                tokens.append(String(hanRun[0]))
            } else {
                for i in 0..<(hanRun.count - 1) {
                    tokens.append(String(hanRun[i]) + String(hanRun[i + 1]))
                }
            }
            hanRun.removeAll(keepingCapacity: true)
        }
        func flushWord() {
            guard !wordRun.isEmpty else { return }
            tokens.append(wordRun)
            wordRun = ""
        }
        func flushAll() {
            flushHan()
            flushWord()
        }

        for character in text {
            let isHan = character.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
            if isHan {
                flushWord()
                hanRun.append(character)
            } else if character.isLetter || character.isNumber {
                flushHan()
                wordRun.append(contentsOf: String(character).lowercased())
            } else {
                flushAll()
            }
        }
        flushAll()
        return tokens
    }

    /// 索引文本（`recall_fts.toks`）：token 以单空格连接。
    public static func index(_ text: String) -> String {
        tokens(text).joined(separator: " ")
    }

    /// 查询表达式（FTS5 MATCH）：token 去重后逐个加双引号、` OR ` 连接。
    /// 整句短语只会在原文逐字包含整句时命中；OR 让 bm25 把命中 token 多的片段排前（P2 §8.3）。
    public static func queryExpression(_ text: String) -> String {
        var seen = Set<String>()
        var quoted: [String] = []
        for token in tokens(text) {
            let cleaned = token.replacingOccurrences(of: "\"", with: "")
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            quoted.append("\"\(cleaned)\"")
        }
        return quoted.joined(separator: " OR ")
    }
}
