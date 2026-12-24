import Foundation

/// Safari 连接器适配器（AppleScript / osascript，系统自动化权限，无应用凭证）：
/// 读 `safari.list_tabs`（窗口里的标签页）、`safari.current_page`（当前标签页标题 / URL / 正文文字，截 4000 字）；
/// 写 `safari.open_url`（在 Safari 新标签页打开 http/https 网址，审批后执行，写后读回）。
/// 不能点击页面按钮、填表单、跑 JavaScript（页面交互仍由现有网页工具 / 人工完成）。
public final class SafariAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "safari"
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func connectProbe() async throws {
        _ = try await AppleScriptCommand.run(
            script: "tell application \"Safari\" to return (count of windows) as text",
            app: "Safari", runner: runner
        )
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "safari.list_tabs":
            return try await listTabs(args)
        case "safari.current_page":
            return try await currentPage()
        case "safari.open_url":
            return try await openURL(args)
        default:
            throw ConnectorAdapterError.unsupported("Safari 没有这个动作：\(tool)")
        }
    }

    public func verifyAfterWrite(
        tool: String, args: JSONValue, output: ConnectorAdapterOutput
    ) async throws -> Bool {
        guard tool == "safari.open_url" else { return true }
        let raw = try await AppleScriptCommand.run(
            script: Self.currentScript, app: "Safari", runner: runner
        )
        guard raw != Self.noWindow else { return false }
        let parts = raw.split(
            separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false
        )
        guard parts.count >= 2 else { return false }
        let url = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isHTTPURL(url)
    }

    // MARK: - 动作

    private func listTabs(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let limit = min(max(args.optionalInt("limit") ?? 50, 1), 200)
        let raw = try await AppleScriptCommand.run(
            script: Self.tabsScript, app: "Safari", runner: runner
        )
        var items: [JSONValue] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(
                separator: "\u{1F}", maxSplits: 4, omittingEmptySubsequences: false
            )
            guard parts.count == 5 else { continue }
            let window = Int(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let tab = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let active = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            let title = String(parts[3])
            let url = String(parts[4]).trimmingCharacters(in: .whitespacesAndNewlines)
            items.append(.object([
                "window": .int(Int64(window)),
                "tab": .int(Int64(tab)),
                "active": .bool(active),
                "title": .string(title),
                "url": .string(url),
            ]))
            if items.count >= limit { break }
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.array(items),
            summary: "看了 Safari 标签页 · \(items.count) 个"
        )
    }

    private func currentPage() async throws -> ConnectorAdapterOutput {
        let raw = try await AppleScriptCommand.run(
            script: Self.currentScript, app: "Safari", runner: runner
        )
        guard raw != Self.noWindow else {
            let item: JSONValue = .object(["open": .bool(false)])
            return ConnectorAdapterOutput(
                content: ConnectorJSON.text(item), summary: "Safari 现在没有打开的窗口"
            )
        }
        let parts = raw.split(
            separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false
        )
        guard parts.count == 3 else {
            throw ConnectorAdapterError.failed("Safari 返回格式不对")
        }
        let title = String(parts[0])
        let url = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = 4000
        let truncated = fullText.count > limit
        let text = truncated ? String(fullText.prefix(limit)) : fullText
        let item: JSONValue = .object([
            "open": .bool(true),
            "title": .string(title),
            "url": .string(url),
            "text": .string(text),
            "truncated": .bool(truncated),
        ])
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(item),
            summary: title.isEmpty ? "读了 Safari 当前网页" : "读了 Safari 当前网页：\(title)"
        )
    }

    private func openURL(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        guard let rawURL = args.optionalString("url")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isHTTPURL(rawURL) else {
            throw ConnectorAdapterError.argsInvalid("打开网页需要 http / https 网址")
        }
        _ = try await AppleScriptCommand.run(
            script: Self.openScript, args: [rawURL], app: "Safari", runner: runner
        )
        let etag = ConnectorDates.etag(Date())
        return ConnectorAdapterOutput(
            content: ConnectorJSON.result(
                externalID: rawURL, etag: etag, verified: "readback"
            ),
            summary: "在 Safari 打开网页：\(rawURL)",
            externalID: rawURL,
            etag: etag,
            verified: nil,
            needsReadback: true
        )
    }

    static func isHTTPURL(_ string: String) -> Bool {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }

    // MARK: - 脚本

    static let noWindow = "none"

    static let tabsScript = """
    on run argv
        set sep to ASCII character 31
        set out to ""
        tell application "Safari"
            set winIndex to 0
            repeat with w in windows
                set winIndex to winIndex + 1
                set activeIndex to 0
                try
                    set activeIndex to (index of current tab of w) as integer
                end try
                set tabIndex to 0
                repeat with t in tabs of w
                    set tabIndex to tabIndex + 1
                    set tTitle to ""
                    set tURL to ""
                    try
                        set tTitle to (name of t) as text
                        set tURL to (URL of t) as text
                    end try
                    set activeFlag to "0"
                    if tabIndex = activeIndex then set activeFlag to "1"
                    set out to out & (winIndex as text) & sep & (tabIndex as text) & sep & activeFlag & sep & my oneLine(tTitle, 200) & sep & tURL & linefeed
                end repeat
            end repeat
        end tell
        return out
    end run

    on oneLine(theText, maxLen)
        set t to theText
        set AppleScript's text item delimiters to {linefeed, return, tab, (ASCII character 31)}
        set parts to text items of t
        set AppleScript's text item delimiters to " "
        set t to parts as text
        set AppleScript's text item delimiters to ""
        if (length of t) > maxLen then set t to (text 1 thru maxLen of t) & "…"
        return t
    end oneLine
    """

    static let currentScript = """
    on run argv
        set sep to ASCII character 31
        tell application "Safari"
            if (count of windows) is 0 then return "none"
            set t to current tab of front window
            set tTitle to ""
            set tURL to ""
            set tText to ""
            try
                set tTitle to (name of t) as text
                set tURL to (URL of t) as text
                set tText to (text of t) as text
            end try
            return tTitle & sep & tURL & sep & tText
        end tell
    end run
    """

    static let openScript = """
    on run argv
        set theURL to item 1 of argv
        tell application "Safari"
            if (count of windows) > 0 then
                tell front window
                    set newTab to make new tab at end of tabs with properties {URL: theURL}
                    set current tab to newTab
                    return (URL of newTab) as text
                end tell
            else
                set newDoc to make new document with properties {URL: theURL}
                return (URL of newDoc) as text
            end if
        end tell
    end run
    """
}
