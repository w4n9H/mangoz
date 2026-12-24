import Foundation

/// 连接器日期解析（ISO8601 / 纯日期 yyyy-MM-dd，与日历适配器同口径）。
public enum ConnectorDates {
    public static func parse(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let parsed = Timestamp.parse(raw) { return parsed }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: raw) { return parsed }
        formatter.formatOptions = [.withInternetDateTime]
        if let parsed = formatter.date(from: raw) { return parsed }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.calendar = Calendar(identifier: .gregorian)
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: raw)
    }

    public static func iso(_ date: Date) -> String {
        Timestamp.string(from: date)
    }

    public static func etag(_ date: Date?) -> String {
        let value = date ?? Date(timeIntervalSince1970: 0)
        return String(Int(value.timeIntervalSince1970 * 1000))
    }
}

/// 子进程运行器（osascript / shortcuts；测试可注入假 runner）。
public protocol CommandRunning: Sendable {
    func run(
        _ executable: String, arguments: [String], stdin: Data?
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String)
}

public struct ProcessCommandRunner: CommandRunning {
    public init() {}

    public func run(
        _ executable: String, arguments: [String], stdin: Data?
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe
        try process.run()
        if let stdin {
            try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
        }
        try? inPipe.fileHandleForWriting.close()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            outData,
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

/// AppleScript 执行失败（退出码非 0）。
public struct AppleScriptFailure: Error, Equatable, Sendable {
    public let exitCode: Int32
    public let stderr: String
    public let stdout: String

    public init(exitCode: Int32, stderr: String, stdout: String) {
        self.exitCode = exitCode
        self.stderr = stderr
        self.stdout = stdout
    }
}

/// osascript 调用封装：脚本走 `-e`，参数走 `-- argv` 传，业务文本不经字符串拼接转义。
public enum AppleScriptCommand {
    public static let binary = "/usr/bin/osascript"

    public static func arguments(script: String, args: [String]) -> [String] {
        ["-e", script, "--"] + args
    }

    public static func run(
        script: String, args: [String] = [], app: String, runner: any CommandRunning
    ) async throws -> String {
        let result = try await runner.run(
            binary, arguments: arguments(script: script, args: args), stdin: nil
        )
        let out = String(decoding: result.stdout, as: UTF8.self)
        let err = result.stderr
        if result.exitCode != 0 {
            if AutomationPermissionCopy.isPermissionDenial(err) {
                throw ConnectorAdapterError.authFailed(
                    AutomationPermissionCopy.deniedMessage(app: app)
                )
            }
            let firstLine = err.split(separator: "\n").first
                .map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = firstLine.isEmpty ? "exit \(result.exitCode)" : String(firstLine.prefix(160))
            throw ConnectorAdapterError.failed("\(app)脚本出错：\(detail)")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 系统自动化（Apple Events：备忘录 / 音乐 / Safari）权限文案（纯函数，便于单测）。
public enum AutomationPermissionCopy {
    public static func settingsHint(app: String) -> String {
        "去 系统设置 → 隐私与安全性 → 自动化 打开 MangoZ 控制「\(app)」的开关，再回来点「重新连接」"
    }

    public static func deniedMessage(app: String) -> String {
        "系统自动化权限被关了：\(settingsHint(app: app))"
    }

    public static let notGrantedMessage = "系统自动化权限没给：首次使用时点「允许」；如果点过拒绝，去 系统设置 → 隐私与安全性 → 自动化 里打开。"

    public static func isPermissionDenial(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("-1743")
            || lower.contains("not allowed to send apple events")
            || lower.contains("not authorized to send apple events")
            || lower.contains("not allowed")
    }

    public static func map(_ failure: AppleScriptFailure, app: String) -> ConnectorAdapterError {
        if isPermissionDenial(failure.stderr) {
            return .authFailed(deniedMessage(app: app))
        }
        let firstLine = failure.stderr.split(separator: "\n").first
            .map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = firstLine.isEmpty ? "exit \(failure.exitCode)" : String(firstLine.prefix(160))
        return .failed("\(app)脚本出错：\(detail)")
    }
}

/// 连接器读结果 JSON 组装。
public enum ConnectorJSON {
    public static func text(_ value: JSONValue) -> String {
        (try? LedgerCodec.encodePayloadText(value)) ?? "{}"
    }

    public static func array(_ items: [JSONValue]) -> String {
        text(.array(items))
    }

    public static func result(externalID: String, etag: String?, verified: String) -> String {
        var object: [String: JSONValue] = [
            "external_id": .string(externalID),
            "verified": .string(verified),
        ]
        if let etag, !etag.isEmpty { object["etag"] = .string(etag) }
        return text(.object(object))
    }
}
