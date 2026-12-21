import Foundation

/// QQ 邮箱 curl 命令行构造（纯函数，照 mangox `CurlMailCommand` 实测口径）：
/// - SMTP 必须 `--login-options AUTH=LOGIN`（QQ 只接受 AUTH LOGIN，不加会被判 535）
/// - IMAP 搜索必须 `UID SEARCH UNSEEN`（带 UID）
/// - 取信走 curl 内置 URL `imaps://host/INBOX;UID=<uid>`（stdout 即裸邮件字节，不用 -X）
/// - 发信 `smtps://host --mail-from … --mail-rcpt … --upload-file -`（RFC822 走 stdin）
/// - 认证探针 `smtps://<host>` 不投递（认证过后 curl 投递被拒的退出码也算认证成功）
public enum QQMailCurl {
    public static let binary = "/usr/bin/curl"
    public static let inbox = "INBOX"
    public static let pollLimit = 20
    public static let loginOptions = ["--login-options", "AUTH=LOGIN"]

    public static func base(host: String, user: String, auth: String, timeout: Int) -> [String] {
        ["-sS", "-m", "\(timeout)", "--user", "\(user):\(auth)"] + loginOptions
    }

    public static func imapArguments(
        host: String, user: String, auth: String, command: String, timeout: Int = 20
    ) -> [String] {
        base(host: host, user: user, auth: auth, timeout: timeout)
            + ["--url", "imaps://\(host)/\(inbox)", "-X", command]
    }

    public static func listUnseenArguments(
        host: String, user: String, auth: String, timeout: Int = 20
    ) -> [String] {
        imapArguments(host: host, user: user, auth: auth, command: "UID SEARCH UNSEEN", timeout: timeout)
    }

    public static func fetchArguments(
        uid: String, host: String, user: String, auth: String, timeout: Int = 20
    ) -> [String] {
        base(host: host, user: user, auth: auth, timeout: timeout)
            + ["--url", "imaps://\(host)/\(inbox);UID=\(uid)"]
    }

    public static func markSeenArguments(
        uid: String, host: String, user: String, auth: String, timeout: Int = 20
    ) -> [String] {
        imapArguments(
            host: host, user: user, auth: auth,
            command: "UID STORE \(uid) +FLAGS (\\Seen)", timeout: timeout
        )
    }

    public static func sendArguments(
        host: String, user: String, auth: String, from: String, to: String, timeout: Int = 40
    ) -> [String] {
        base(host: host, user: user, auth: auth, timeout: timeout)
            + ["--url", "smtps://\(host)", "--mail-from", from, "--mail-rcpt", to, "--upload-file", "-"]
    }

    public static func authProbeArguments(
        host: String, user: String, auth: String, timeout: Int = 20
    ) -> [String] {
        base(host: host, user: user, auth: auth, timeout: timeout)
            + ["--url", "smtps://\(host)"]
    }

    /// 认证探针退出码：0 / 8 / 55 / 56 / 65 说明认证过了（只是投递步骤被拒）；67 = 认证失败。
    public static func probeSucceeded(exitCode: Int32) -> Bool {
        [0, 8, 55, 56, 65].contains(exitCode)
    }

    /// 解析 `UID SEARCH UNSEEN` 响应（`* SEARCH 12 34` 行）成 uid 列表（限 pollLimit）。
    public static func parseUids(_ response: String, limit: Int = pollLimit) -> [String] {
        let text = response.replacingOccurrences(of: "\r\n", with: "\n")
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("* SEARCH") else { continue }
            let rest = trimmed.dropFirst("* SEARCH".count)
            let uids = rest.split(whereSeparator: { $0 == " " || $0 == "\t" })
                .compactMap { token -> Int64? in Int64(token) }
                .map(String.init)
            return Array(uids.prefix(limit))
        }
        return []
    }

    /// 取信 stdout 是否像一封裸邮件（空或 `* ` 开头 = 服务端错误文本）。
    public static func looksLikeMessage(_ stdout: String) -> Bool {
        guard !stdout.isEmpty else { return false }
        return !stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("* ")
    }

    /// 失败短因（把凭证抹成 ***）。
    public static func failureMessage(exitCode: Int32, stderr: String, secrets: [String]) -> String {
        var reason: String
        switch exitCode {
        case 67: reason = "邮箱认证失败（授权码不对或已失效）"
        case 6, 7: reason = "连不上邮箱服务器"
        case 28: reason = "连接邮箱服务器超时"
        case 78: reason = "服务端没返回这封邮件"
        default: reason = "邮箱操作失败（curl exit \(exitCode)）"
        }
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            var detail = trimmed
            for secret in secrets where !secret.isEmpty {
                detail = detail.replacingOccurrences(of: secret, with: "***")
            }
            let oneLine = detail.split(separator: "\n").first.map(String.init) ?? detail
            if oneLine.count > 120 { reason += " · " + String(oneLine.prefix(120)) } else { reason += " · " + oneLine }
        }
        return reason
    }
}

/// curl 运行器（真实走 `/usr/bin/curl` 子进程；测试注入假 runner）。
public protocol CurlRunning: Sendable {
    func run(_ arguments: [String], stdin: Data?) async throws -> (exitCode: Int32, stdout: Data, stderr: String)
}

public struct ProcessCurlRunner: CurlRunning {
    public init() {}

    public func run(_ arguments: [String], stdin: Data?) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: QQMailCurl.binary)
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

/// 邮件解析（最小可用：头字段、RFC 2047 编码词、base64 / quoted-printable、HTML 去标签）。
public enum MailParsing {
    public struct ParsedMail: Equatable, Sendable {
        public var subject: String
        public var from: String
        public var date: String
        public var messageID: String
        public var inReplyTo: String?
        public var body: String
    }

    public static func parse(_ raw: String) -> ParsedMail? {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard !text.isEmpty else { return nil }
        let parts = text.components(separatedBy: "\n\n")
        let headBlock = parts.first ?? ""
        let bodyBlock = parts.dropFirst().joined(separator: "\n\n")
        var headers: [String: String] = [:]
        var lastKey: String?
        for line in headBlock.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let key = lastKey {
                    headers[key, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
            lastKey = key
        }
        let encoding = (headers["content-transfer-encoding"] ?? "").lowercased()
        let contentType = (headers["content-type"] ?? "").lowercased()
        var body = bodyBlock
        if encoding.contains("base64") {
            let compact = body.filter { !$0.isWhitespace }
            if let data = Data(base64Encoded: compact), let decoded = String(data: data, encoding: .utf8) {
                body = decoded
            }
        } else if encoding.contains("quoted-printable") {
            body = decodeQuotedPrintable(body)
        }
        if contentType.contains("text/html") {
            body = stripHTML(body)
        }
        return ParsedMail(
            subject: decodeEncodedWords(headers["subject"] ?? ""),
            from: decodeEncodedWords(headers["from"] ?? ""),
            date: headers["date"] ?? "",
            messageID: headers["message-id"] ?? "",
            inReplyTo: headers["in-reply-to"],
            body: body.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// `=?UTF-8?B?...?=`（B = base64，Q = 简化原样）解码。
    public static func decodeEncodedWords(_ input: String) -> String {
        guard input.contains("=?") else { return input }
        let out = NSMutableString(string: input)
        let pattern = "=\\?([^?]+)\\?([bBqQ])\\?([^?]*)\\?="
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            guard match.numberOfRanges == 4 else { continue }
            let charset = ns.substring(with: match.range(at: 1)).lowercased()
            let encoding = ns.substring(with: match.range(at: 2)).uppercased()
            let payload = ns.substring(with: match.range(at: 3))
            let decoded: String
            if encoding == "B", let data = Data(base64Encoded: payload) {
                decoded = String(data: data, encoding: charset == "utf-8" ? .utf8 : .isoLatin1) ?? payload
            } else {
                decoded = payload.replacingOccurrences(of: "_", with: " ")
            }
            out.replaceCharacters(in: match.range(at: 0), with: decoded)
        }
        return out as String
    }

    private static func decodeQuotedPrintable(_ text: String) -> String {
        var bytes: [UInt8] = []
        let chars = Array(text.utf8)
        var i = 0
        while i < chars.count {
            if chars[i] == UInt8(ascii: "=") {
                if i + 1 < chars.count, chars[i + 1] == UInt8(ascii: "\n") {
                    i += 2
                    continue
                }
                if i + 2 < chars.count,
                   let hi = hexValue(chars[i + 1]), let lo = hexValue(chars[i + 2]) {
                    bytes.append(hi * 16 + lo)
                    i += 3
                    continue
                }
            }
            bytes.append(chars[i])
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    private static func stripHTML(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// 组装一封最小可用 RFC822 邮件（UTF-8 正文 base64）。
    public static func compose(
        from: String, to: String, subject: String, body: String,
        messageID: String, inReplyTo: String? = nil, references: String? = nil,
        date: Date = Date()
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let subjectEncoded = "=?UTF-8?B?\(Data(subject.utf8).base64EncodedString())?="
        var lines = [
            "From: \(from)",
            "To: \(to)",
            "Subject: \(subjectEncoded)",
            "Date: \(formatter.string(from: date))",
            "Message-ID: \(messageID)",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=UTF-8",
            "Content-Transfer-Encoding: base64",
        ]
        if let inReplyTo, !inReplyTo.isEmpty { lines.append("In-Reply-To: \(inReplyTo)") }
        if let references, !references.isEmpty { lines.append("References: \(references)") }
        let encodedBody = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters])
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + encodedBody + "\r\n"
    }
}

/// 邮件连接器适配器（P7.4；**只支持 QQ 邮箱**）：IMAP 读 / SMTP 发，凭证只在 `ConnectorKeychain`。
public final class MailAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "mail"
    private let credentials: MailCredentials
    private let runner: any CurlRunning

    public init(credentials: MailCredentials, runner: any CurlRunning = ProcessCurlRunner()) {
        self.credentials = credentials
        self.runner = runner
    }

    public func connectProbe() async throws {
        let args = QQMailCurl.authProbeArguments(
            host: credentials.smtpHost, user: credentials.user, auth: credentials.password
        )
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await runner.run(args, stdin: nil)
        } catch {
            throw ConnectorAdapterError.failed("连不上邮箱服务器：\(error.localizedDescription)")
        }
        guard QQMailCurl.probeSucceeded(exitCode: result.exitCode) else {
            throw ConnectorAdapterError.authFailed(
                QQMailCurl.failureMessage(
                    exitCode: result.exitCode, stderr: result.stderr,
                    secrets: [credentials.password]
                )
            )
        }
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "mail.list_unread":
            return try await listUnread(args)
        case "mail.search":
            return try await search(args)
        case "mail.read":
            return try await read(args)
        case "mail.send":
            return try await send(args, idempotencyKey: idempotencyKey)
        default:
            throw ConnectorAdapterError.unsupported("邮件没有这个动作：\(tool)")
        }
    }

    // MARK: - 读

    private func listUnread(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let uids = try await unseenUIDs()
        let limit = min(max(args.optionalInt("limit") ?? 10, 1), 20)
        var rows: [JSONValue] = []
        for uid in uids.prefix(limit) {
            guard let parsed = try? await fetch(uid: uid) else { continue }
            rows.append(summaryJSON(uid: uid, parsed))
        }
        let text = (try? LedgerCodec.encodePayloadText(.object(["messages": .array(rows)]))) ?? "{\"messages\":[]}"
        return ConnectorAdapterOutput(
            content: text,
            summary: "未读 \(rows.count) 封"
        )
    }

    private func search(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let query = args.string("query").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("搜邮件需要 query")
        }
        let uids = try await unseenUIDs()
        var rows: [JSONValue] = []
        let needle = query.lowercased()
        for uid in uids.prefix(QQMailCurl.pollLimit) {
            guard let parsed = try? await fetch(uid: uid) else { continue }
            let haystack = "\(parsed.subject)\n\(parsed.from)\n\(parsed.body)".lowercased()
            guard haystack.contains(needle) else { continue }
            rows.append(summaryJSON(uid: uid, parsed))
            if rows.count >= 10 { break }
        }
        let text = (try? LedgerCodec.encodePayloadText(.object(["messages": .array(rows)]))) ?? "{\"messages\":[]}"
        return ConnectorAdapterOutput(content: text, summary: "搜邮件 · \(rows.count) 封")
    }

    private func read(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        guard let uid = args.optionalString("id")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? args.optionalString("uid"),
              !uid.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("读邮件需要 id（uid）")
        }
        guard let parsed = try await fetch(uid: uid) else {
            throw ConnectorAdapterError.notFound("没找到这封邮件（id \(uid)）")
        }
        let excerpt = parsed.body.count > 4000 ? String(parsed.body.prefix(4000)) : parsed.body
        var object: [String: JSONValue] = [
            "id": .string(uid),
            "from": .string(parsed.from),
            "subject": .string(parsed.subject),
            "date": .string(parsed.date),
            "message_id": .string(parsed.messageID),
            "body": .string(excerpt),
        ]
        if let inReplyTo = parsed.inReplyTo { object["in_reply_to"] = .string(inReplyTo) }
        let text = (try? LedgerCodec.encodePayloadText(.object(object))) ?? "{}"
        return ConnectorAdapterOutput(content: text, summary: "读了邮件：\(parsed.subject)")
    }

    // MARK: - 写

    private func send(_ args: JSONValue, idempotencyKey: String?) async throws -> ConnectorAdapterOutput {
        guard let to = args.optionalString("to")?.trimmingCharacters(in: .whitespacesAndNewlines), to.contains("@"),
              let subject = args.optionalString("subject"), !subject.isEmpty,
              let body = args.optionalString("body"), !body.isEmpty
        else {
            throw ConnectorAdapterError.argsInvalid("发邮件需要 to（含 @）/ subject / body")
        }
        let messageID: String
        if let key = idempotencyKey, !key.isEmpty {
            messageID = "<\(Self.sanitize(key))@mangoz.local>"
        } else {
            messageID = "<\(UUID().uuidString.lowercased())@mangoz.local>"
        }
        let raw = MailParsing.compose(
            from: credentials.user, to: to, subject: subject, body: body,
            messageID: messageID,
            inReplyTo: args.optionalString("in_reply_to"),
            references: args.optionalString("references")
        )
        let argv = QQMailCurl.sendArguments(
            host: credentials.smtpHost, user: credentials.user,
            auth: credentials.password, from: credentials.user, to: to
        )
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await runner.run(argv, stdin: Data(raw.utf8))
        } catch {
            throw ConnectorAdapterError.failed("发邮件失败：\(error.localizedDescription)")
        }
        guard result.exitCode == 0 else {
            throw ConnectorAdapterError.failed(
                QQMailCurl.failureMessage(
                    exitCode: result.exitCode, stderr: result.stderr,
                    secrets: [credentials.password]
                )
            )
        }
        let text = (try? LedgerCodec.encodePayloadText(.object([
            "external_id": .string(messageID),
            "verified": .string("smtp_250"),
        ]))) ?? "{}"
        return ConnectorAdapterOutput(
            content: text,
            summary: "发了邮件：\(subject)",
            externalID: messageID,
            verified: "smtp_250",
            needsReadback: false
        )
    }

    // MARK: - 内部

    private func unseenUIDs() async throws -> [String] {
        let argv = QQMailCurl.listUnseenArguments(
            host: credentials.host, user: credentials.user, auth: credentials.password
        )
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await runner.run(argv, stdin: nil)
        } catch {
            throw ConnectorAdapterError.failed("连不上邮箱服务器：\(error.localizedDescription)")
        }
        guard result.exitCode == 0 else {
            throw ConnectorAdapterError.failed(
                QQMailCurl.failureMessage(
                    exitCode: result.exitCode, stderr: result.stderr,
                    secrets: [credentials.password]
                )
            )
        }
        let text = String(data: result.stdout, encoding: .isoLatin1)
            ?? String(data: result.stdout, encoding: .utf8) ?? ""
        return QQMailCurl.parseUids(text)
    }

    private func fetch(uid: String) async throws -> MailParsing.ParsedMail? {
        let argv = QQMailCurl.fetchArguments(
            uid: uid, host: credentials.host, user: credentials.user, auth: credentials.password
        )
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await runner.run(argv, stdin: nil)
        } catch {
            throw ConnectorAdapterError.failed("读邮件失败：\(error.localizedDescription)")
        }
        guard result.exitCode == 0 else {
            throw ConnectorAdapterError.failed(
                QQMailCurl.failureMessage(
                    exitCode: result.exitCode, stderr: result.stderr,
                    secrets: [credentials.password]
                )
            )
        }
        let text = String(data: result.stdout, encoding: .utf8)
            ?? String(data: result.stdout, encoding: .isoLatin1) ?? ""
        guard QQMailCurl.looksLikeMessage(text) else { return nil }
        return MailParsing.parse(text)
    }

    private func summaryJSON(uid: String, _ parsed: MailParsing.ParsedMail) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(uid),
            "from": .string(parsed.from),
            "subject": .string(parsed.subject),
            "date": .string(parsed.date),
            "message_id": .string(parsed.messageID),
        ]
        let preview = parsed.body.replacingOccurrences(of: "\n", with: " ")
        object["preview"] = .string(String(preview.prefix(120)))
        return .object(object)
    }

    private static func sanitize(_ key: String) -> String {
        key.map { ch -> String in
            if ch.isLetter || ch.isNumber || ch == "." || ch == "-" { return String(ch) }
            return "_"
        }.joined()
    }
}
