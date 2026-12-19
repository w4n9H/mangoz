import Foundation

/// SSE 解析出的事件：一条 `data:`（多行 `data:` 按规范用 `\n` 拼）或流结束的 `[DONE]`。
public enum SSEEvent: Equatable, Sendable {
    case data(String)
    case done
}

/// 最小 SSE 解析器（P3.2）：只认 `data:` / `[DONE]` / 注释（`:` 开头）/ 空行分隔事件。
/// 其他字段（`event:` / `id:` / `retry:`）忽略；缓冲原始字节，按换行切行，多字节字符跨块不坏。
public struct SSEParser: Sendable {
    private var buffer = Data()
    private var dataLines: [String] = []

    public init() {}

    /// 喂入任意字节块（可把一个事件 / 一个 UTF-8 字符劈开），返回本次能产出的完整事件。
    public mutating func feed(_ data: Data) -> [SSEEvent] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)
        var events: [SSEEvent] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            if let event = consume(lineData) {
                events.append(event)
            }
        }
        return events
    }

    /// 流关闭时调用：把最后一行没有换行符的缓冲与未 dispatch 的 data 行冲出来。
    public mutating func finish() -> [SSEEvent] {
        var events: [SSEEvent] = []
        if !buffer.isEmpty {
            let rest = buffer
            buffer.removeAll()
            if let event = consume(rest) {
                events.append(event)
            }
        }
        if let event = dispatchPending() {
            events.append(event)
        }
        return events
    }

    // MARK: - 内部

    private mutating func consume(_ rawLine: Data) -> SSEEvent? {
        var line = String(decoding: rawLine, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        if line.isEmpty {
            return dispatchPending()
        }
        if line.hasPrefix(":") { return nil }
        let field: String
        var value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        } else {
            field = line
            value = ""
        }
        guard field == "data" else { return nil }
        if value == "[DONE]" {
            dataLines.removeAll()
            return .done
        }
        dataLines.append(value)
        return nil
    }

    private mutating func dispatchPending() -> SSEEvent? {
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        dataLines.removeAll()
        return payload == "[DONE]" ? .done : .data(payload)
    }
}
