import SwiftUI
import AppKit

/// M 气泡内的 Markdown 渲染（P3.8 后续 UI 修复）。
/// 移植自 MangoX `Views/Chat/Markdown/`（MarkdownParser / MarkdownView / CodeBlockView 的裁剪版）：
/// 块级解析 + `AttributedString(markdown:)` 行内样式 + 标题 / 列表 / 引用 / 代码块 / 表格 / 分隔线，
/// 字号与配色按 M 气泡（12 pt 正文、纸色底）重设；图片块只显示文字说明（不在聊天里抓外链）。

// MARK: - 块模型

enum MDAlign: Equatable {
    case leading, center, trailing
}

enum MDBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case codeBlock(language: String?, code: String)
    case listItem(indent: Int, ordered: Bool, index: Int, text: String)
    case blockquote(text: String)
    case table(header: [String], rows: [[String]], aligns: [MDAlign])
    case image(alt: String, source: String)
    case divider
}

// MARK: - 小工具

private enum MDLines {
    static func isBreak(_ ch: Character) -> Bool { ch == "\n" || ch == "\r\n" }

    static func count(_ text: String) -> Int {
        if text.isEmpty { return 0 }
        var n = 1
        for ch in text where isBreak(ch) { n += 1 }
        return n
    }

    static func rows(_ text: String) -> [Substring] {
        if text.isEmpty { return [] }
        return text.split(omittingEmptySubsequences: false, whereSeparator: isBreak)
    }
}

/// 定容量真 LRU（解析 / 行内样式缓存）；M 时间流重算时历史消息不再重复解析。
private final class MDCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: Value] = [:]
    private var order: [String] = []
    private let capacity: Int

    init(capacity: Int) { self.capacity = max(1, capacity) }

    func value(for key: String) -> Value? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = store[key] else { return nil }
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
        return hit
    }

    func insert(_ value: Value, for key: String) {
        lock.lock(); defer { lock.unlock() }
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
        store[key] = value
        while order.count > capacity, let evict = order.first {
            order.removeFirst()
            store.removeValue(forKey: evict)
        }
    }
}

// MARK: - 块级解析（口径同 MangoX `MarkdownParser`）

enum MDParser {
    private static let cache = MDCache<[MDBlock]>(capacity: 256)

    static func parseCached(_ raw: String) -> [MDBlock] {
        if raw.count > 200_000 { return parse(raw) }
        if let hit = cache.value(for: raw) { return hit }
        let blocks = parse(raw)
        cache.insert(blocks, for: raw)
        return blocks
    }

    static func parse(_ raw: String) -> [MDBlock] {
        var blocks: [MDBlock] = []
        let lines = splitLines(raw)
        var paragraph: [String] = []
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(text: paragraph.joined(separator: "\n")))
            paragraph = []
        }

        while i < lines.count {
            let line = lines[i]

            if line.hasPrefix("```") {
                flushParagraph()
                let lang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].hasPrefix("```") {
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                blocks.append(.codeBlock(language: lang.isEmpty ? nil : lang,
                                         code: code.joined(separator: "\n")))
                continue
            }

            if line.range(of: "^#{1,6}\\s+", options: .regularExpression) != nil {
                flushParagraph()
                let level = line.prefix(while: { $0 == "#" }).count
                let rest = line.drop(while: { $0 == "#" })
                    .trimmingCharacters(in: .whitespaces)
                blocks.append(.heading(level: level, text: rest))
                i += 1
                continue
            }

            if line.range(of: "^\\s*(-{3,}|\\*{3,}|_{3,})\\s*$", options: .regularExpression) != nil {
                flushParagraph()
                blocks.append(.divider)
                i += 1
                continue
            }

            if let img = parseStandaloneImage(line) {
                flushParagraph()
                blocks.append(.image(alt: img.alt, source: img.source))
                i += 1
                continue
            }

            if line.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                flushParagraph()
                let header = tableCells(line)
                let aligns = tableAligns(lines[i + 1], count: header.count)
                i += 2
                var rows: [[String]] = []
                while i < lines.count,
                      lines[i].contains("|"),
                      !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(tableCells(lines[i]))
                    i += 1
                }
                blocks.append(.table(header: header, rows: rows, aligns: aligns))
                continue
            }

            if let markerRange = line.range(of: "^\\s*(?:[-*+]|\\d+\\.)\\s+",
                                            options: .regularExpression) {
                flushParagraph()
                let indent = line.prefix(while: { $0 == " " }).count / 2
                let marker = String(line[markerRange]).trimmingCharacters(in: .whitespaces)
                let ordered = !"-*+".contains(marker)
                let index = ordered ? Int(marker.dropLast()) ?? 1 : 0
                let rest = line[markerRange.upperBound...].trimmingCharacters(in: .whitespaces)
                blocks.append(.listItem(indent: indent, ordered: ordered, index: index, text: rest))
                i += 1
                continue
            }

            if line.hasPrefix(">") {
                flushParagraph()
                var quote: [String] = []
                while i < lines.count, lines[i].hasPrefix(">") {
                    quote.append(String(lines[i].dropFirst())
                        .trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.blockquote(text: quote.joined(separator: "\n")))
                continue
            }

            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flushParagraph()
            } else {
                paragraph.append(line)
            }
            i += 1
        }
        flushParagraph()
        return blocks
    }

    private static func splitLines(_ raw: String) -> [String] {
        let parts = raw.components(separatedBy: "\n")
        guard raw.unicodeScalars.contains(where: { $0 == "\r" }) else { return parts }
        return parts.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.contains("|") && t.contains("-")
            && t.allSatisfy { "|-: ".contains($0) }
    }

    private static func tableCells(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func tableAligns(_ separator: String, count: Int) -> [MDAlign] {
        var out: [MDAlign] = tableCells(separator).map { cell in
            let lead = cell.hasPrefix(":")
            let trail = cell.hasSuffix(":")
            if lead && trail { return .center }
            if trail { return .trailing }
            return .leading
        }
        if out.count < count {
            out.append(contentsOf: Array(repeating: MDAlign.leading, count: count - out.count))
        } else if out.count > count {
            out = Array(out.prefix(count))
        }
        return out
    }

    private static func parseStandaloneImage(_ line: String) -> (alt: String, source: String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("!["), t.hasSuffix(")"), let close = t.firstIndex(of: "]") else { return nil }
        let afterClose = t.index(after: close)
        guard afterClose < t.endIndex, t[afterClose] == "(" else { return nil }
        let alt = String(t[t.index(t.startIndex, offsetBy: 2)..<close])
        var source = String(t[t.index(after: afterClose)..<t.index(before: t.endIndex)])
            .trimmingCharacters(in: .whitespaces)
        if source.hasPrefix("<"), source.hasSuffix(">"), source.count > 2 {
            source = String(source.dropFirst().dropLast())
        } else if let space = source.firstIndex(of: " ") {
            source = String(source[..<space])
        }
        guard !source.isEmpty, source.count < 4096 else { return nil }
        return (alt, source)
    }
}

// MARK: - 行内样式

enum MDInline {
    private static let cache = MDCache<AttributedString>(capacity: 512)

    /// `**粗体**` / `*斜体*` / `` `code` `` / 链接 / 删除线 → AttributedString（行内语法交给系统解析）。
    static func attributed(_ text: String) -> AttributedString {
        if let hit = cache.value(for: text) { return hit }
        var attr: AttributedString
        if let parsed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            attr = parsed
        } else {
            attr = AttributedString(text)
        }
        let runs = Array(attr.runs)
        for run in runs where run.inlinePresentationIntent?.contains(.code) == true {
            attr[run.range].inlinePresentationIntent = nil
            attr[run.range].font = ZTheme.mono(10.8)
            attr[run.range].foregroundColor = ZTheme.ink
            attr[run.range].backgroundColor = ZTheme.lineSoft.opacity(0.9)
        }
        for run in runs where run.link != nil {
            attr[run.range].foregroundColor = ZTheme.greenDeep
        }
        cache.insert(attr, for: text)
        return attr
    }
}

// MARK: - 版式常量（按 M 气泡 12 pt 正文调）

enum MDTune {
    static let body: CGFloat = 12
    static let lineSpacing: CGFloat = 0.5
    static let blockSpacing: CGFloat = 5
    static let headingSizes: [CGFloat] = [14.5, 13.5, 13, 12.5, 12.3, 12]
    static let listIndent: CGFloat = 11
    static let codeLineSpacing: CGFloat = 2.5
    static let codeSplitLines: Int = 40
    static let codeMaxHeight: CGFloat = 200
    static let tableHPad: CGFloat = 6
    static let tableHeaderVPad: CGFloat = 4
    static let tableRowVPad: CGFloat = 3.5
    static let tableHeaderFont = ZTheme.sans(10.2, .semibold)
    static let tableCellFont = ZTheme.sans(10.2)
}

// MARK: - 块渲染

struct MarkdownBlocksView: View {
    let blocks: [MDBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: MDTune.blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func blockView(_ block: MDBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            headingView(level: level, text: text)
        case .paragraph(let text):
            inlineText(text, font: ZTheme.sans(MDTune.body), color: ZTheme.ink)
        case .codeBlock(let language, let code):
            MDCodeBlock(language: language, code: code)
        case .listItem(let indent, let ordered, let index, let text):
            listItemView(indent: indent, ordered: ordered, index: index, text: text)
        case .blockquote(let text):
            blockquoteView(text: text)
        case .table(let header, let rows, let aligns):
            MDTableView(header: header, rows: rows, aligns: aligns)
        case .image(let alt, let source):
            imageNotice(alt: alt, source: source)
        case .divider:
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    private func inlineText(_ text: String, font: Font, color: Color) -> some View {
        Text(MDInline.attributed(text))
            .font(font)
            .foregroundStyle(color)
            .lineSpacing(MDTune.lineSpacing)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func headingView(level: Int, text: String) -> some View {
        let size = MDTune.headingSizes[min(max(level, 1), 6) - 1]
        return inlineText(text, font: ZTheme.sans(size, level <= 2 ? .bold : .semibold), color: ZTheme.ink)
            .padding(.top, level <= 2 ? 2 : 1)
    }

    private func listItemView(indent: Int, ordered: Bool, index: Int, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(ordered ? "\(index)." : "•")
                .font(ordered ? ZTheme.mono(10.5) : ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .frame(minWidth: ordered ? 13 : 7, alignment: .leading)
            inlineText(text, font: ZTheme.sans(MDTune.body), color: ZTheme.ink)
        }
        .padding(.leading, CGFloat(indent) * MDTune.listIndent)
    }

    private func blockquoteView(text: String) -> some View {
        inlineText(text, font: ZTheme.sans(MDTune.body), color: ZTheme.ink2)
            .padding(.leading, 8)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(ZTheme.green.opacity(0.45))
                    .frame(width: 2.5)
            }
    }

    private func imageNotice(alt: String, source: String) -> some View {
        Text(alt.isEmpty ? "[图片] \(source)" : "[图片：\(alt)]")
            .font(ZTheme.sans(10.5))
            .foregroundStyle(ZTheme.muted)
            .textSelection(.enabled)
            .lineLimit(2)
    }
}

// MARK: - 代码块

private struct MDCodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false
    @State private var expanded = false

    private var lineCount: Int { MDLines.count(code) }
    private var isLong: Bool { lineCount > 16 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            content
        }
        .background(Color(hex: 0x14171E, opacity: 0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ZTheme.lineSoft, lineWidth: 1)
        )
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text((language ?? "code").lowercased())
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .lineLimit(1)
            Spacer(minLength: 4)
            if isLong {
                pillButton(title: expanded ? "收起" : "全文",
                           symbol: expanded ? "chevron.up" : "chevron.down",
                           active: expanded) {
                    expanded.toggle()
                }
            }
            pillButton(title: copied ? "已复制" : "复制",
                       symbol: copied ? "checkmark" : "doc.on.doc",
                       active: copied) {
                copyCode()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private func pillButton(
        title: String, symbol: String, active: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 8, weight: .medium))
                Text(title).font(ZTheme.sans(9))
            }
            .foregroundStyle(active ? ZTheme.green : ZTheme.muted)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(ZTheme.lineSoft.opacity(0.85)))
        }
        .buttonStyle(.plain)
        .help(title == "复制" || title == "已复制" ? "复制整段代码" : (expanded ? "收起代码" : "展开整段代码"))
    }

    @ViewBuilder
    private var content: some View {
        if isLong && !expanded {
            ScrollView(.vertical) {
                codeBody.padding(8)
            }
            .frame(maxHeight: MDTune.codeMaxHeight)
        } else {
            codeBody.padding(8)
        }
    }

    @ViewBuilder
    private var codeBody: some View {
        if lineCount > MDTune.codeSplitLines {
            VStack(alignment: .leading, spacing: MDTune.codeLineSpacing) {
                ForEach(Array(MDLines.rows(code).enumerated()), id: \.offset) { _, line in
                    let trimmed = line.last == "\r" ? line.dropLast() : line
                    Text(trimmed.isEmpty ? " " : String(trimmed))
                        .font(ZTheme.mono(10))
                        .foregroundStyle(ZTheme.ink)
                        .lineSpacing(MDTune.codeLineSpacing)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(code)
                .font(ZTheme.mono(10))
                .foregroundStyle(ZTheme.ink)
                .lineSpacing(MDTune.codeLineSpacing)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }
}

// MARK: - 表格（列宽按内容比例，放不下就折行；口径同 MangoX）

enum MDTableSizing {
    static func widths(need: [CGFloat], available: CGFloat) -> [CGFloat] {
        let n = need.count
        guard n > 0, available > 1 else { return [] }
        let total = need.reduce(0, +)
        guard total > 0 else { return [] }
        if total <= available {
            return need.map { available * $0 / total }
        }
        let share = available / CGFloat(n)
        let small = need.indices.filter { need[$0] <= share }
        let smallSum = small.reduce(CGFloat.zero) { $0 + need[$1] }
        let bigSum = total - smallSum
        guard bigSum > 0 else { return need }
        let rest = available - smallSum
        return need.map { $0 <= share ? $0 : rest * $0 / bigSum }
    }
}

private struct MDTableAvailableKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct MDTableNaturalKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        for (column, width) in nextValue() { value[column] = width }
    }
}

private struct MDTableView: View {
    let header: [String]
    let rows: [[String]]
    let aligns: [MDAlign]

    @State private var available: CGFloat = 0
    @State private var natural: [Int: CGFloat] = [:]

    private var columnCount: Int {
        max(header.count, rows.map(\.count).max() ?? 0)
    }

    var body: some View {
        let widths = resolvedWidths
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { idx, cell in
                    sizedCell(cell, index: idx, isHeader: true, widths: widths)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { idx, cell in
                        sizedCell(cell, index: idx, isHeader: false, widths: widths)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) { naturalWidthProbe }
        .background(Color(hex: 0x14171E, opacity: 0.025))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(availableWidthProbe)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ZTheme.lineSoft, lineWidth: 1)
        )
        .onPreferenceChange(MDTableAvailableKey.self) { measured in
            let rounded = measured.rounded()
            guard rounded > 1, abs(rounded - available) > 0.5 else { return }
            available = rounded
        }
        .onPreferenceChange(MDTableNaturalKey.self) { natural = $0 }
    }

    private var resolvedWidths: [CGFloat] {
        let n = columnCount
        guard n > 0, available > 1,
              (0..<n).allSatisfy({ natural[$0] != nil }) else { return [] }
        let need = (0..<n).map { (natural[$0] ?? 0) + 2 * MDTune.tableHPad }
        return MDTableSizing.widths(need: need, available: available)
    }

    private var availableWidthProbe: some View {
        GeometryReader { proxy in
            Color.clear
                .preference(key: MDTableAvailableKey.self, value: proxy.size.width)
        }
        .allowsHitTesting(false)
    }

    private var naturalWidthProbe: some View {
        HStack(spacing: 0) {
            ForEach(Array(0..<columnCount), id: \.self) { column in
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(cellTexts(in: column).enumerated()), id: \.offset) { _, item in
                        Text(MDInline.attributed(item.text))
                            .font(item.isHeader ? MDTune.tableHeaderFont : MDTune.tableCellFont)
                            .fixedSize()
                    }
                }
                .fixedSize()
                .background(GeometryReader { proxy in
                    Color.clear
                        .preference(key: MDTableNaturalKey.self, value: [column: proxy.size.width])
                })
            }
        }
        .fixedSize()
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func cellTexts(in column: Int) -> [(text: String, isHeader: Bool)] {
        var out: [(text: String, isHeader: Bool)] = []
        if column < header.count { out.append((header[column], true)) }
        for row in rows where column < row.count { out.append((row[column], false)) }
        return out
    }

    @ViewBuilder
    private func sizedCell(
        _ text: String, index: Int, isHeader: Bool, widths: [CGFloat]
    ) -> some View {
        if index < widths.count {
            tableCell(text, index: index, isHeader: isHeader).frame(width: widths[index])
        } else {
            tableCell(text, index: index, isHeader: isHeader)
        }
    }

    private func tableCell(_ text: String, index: Int, isHeader: Bool) -> some View {
        let align: MDAlign = index < aligns.count ? aligns[index] : .leading
        let horizontal: HorizontalAlignment
        switch align {
        case .leading: horizontal = .leading
        case .center: horizontal = .center
        case .trailing: horizontal = .trailing
        }
        return Text(MDInline.attributed(text))
            .font(isHeader ? MDTune.tableHeaderFont : MDTune.tableCellFont)
            .foregroundStyle(isHeader ? ZTheme.ink : ZTheme.ink2)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: Alignment(horizontal: horizontal, vertical: .center))
            .padding(.horizontal, MDTune.tableHPad)
            .padding(.vertical, isHeader ? MDTune.tableHeaderVPad : MDTune.tableRowVPad)
            .background(isHeader ? ZTheme.lineSoft.opacity(0.75) : Color.clear)
            .overlay(alignment: .bottom) {
                if !isHeader {
                    Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
                }
            }
            .textSelection(.enabled)
    }
}
