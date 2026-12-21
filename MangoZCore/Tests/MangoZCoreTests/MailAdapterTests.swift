import XCTest
import MangoZKit
@testable import MangoZCore

private final class FakeCurlRunner: CurlRunning, @unchecked Sendable {
    typealias Handler = @Sendable ([String], Data?) -> (Int32, String, String)

    private let lock = NSLock()
    private var recorded: [([String], Data?)] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var calls: [([String], Data?)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(_ arguments: [String], stdin: Data?) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        lock.lock()
        recorded.append((arguments, stdin))
        lock.unlock()
        let result = handler(arguments, stdin)
        return (result.0, Data(result.1.utf8), result.2)
    }
}

/// P7.4：QQ 邮箱 curl 口径（纯函数）+ 邮件解析 / 组装 + `MailAdapter`（假 runner）。
final class MailAdapterTests: XCTestCase {
    private let credentials = MailCredentials(user: "u@qq.com", password: "app-code")

    private func rawMail(
        subject: String = "周报", from: String = "u@qq.com", messageID: String = "<m1@qq>",
        body: String = "本周进展\n第二行"
    ) -> String {
        MailParsing.compose(
            from: from, to: "u@qq.com", subject: subject, body: body,
            messageID: messageID, date: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    // MARK: - QQMailCurl

    func testQQMailCurlArguments() {
        XCTAssertEqual(QQMailCurl.binary, "/usr/bin/curl")
        XCTAssertEqual(QQMailCurl.loginOptions, ["--login-options", "AUTH=LOGIN"])

        let list = QQMailCurl.listUnseenArguments(
            host: "imap.qq.com", user: "u@qq.com", auth: "app-code"
        )
        XCTAssertTrue(list.contains("--login-options"))
        let loginIndex = try! XCTUnwrap(list.firstIndex(of: "--login-options"))
        XCTAssertEqual(list[loginIndex + 1], "AUTH=LOGIN")
        XCTAssertTrue(list.contains("--url"))
        XCTAssertTrue(list.contains("imaps://imap.qq.com/INBOX"))
        XCTAssertTrue(list.contains("-X"))
        XCTAssertTrue(list.contains("UID SEARCH UNSEEN"))
        let userIndex = try! XCTUnwrap(list.firstIndex(of: "--user"))
        XCTAssertEqual(list[userIndex + 1], "u@qq.com:app-code")

        let fetch = QQMailCurl.fetchArguments(
            uid: "42", host: "imap.qq.com", user: "u@qq.com", auth: "app-code"
        )
        XCTAssertTrue(fetch.contains("imaps://imap.qq.com/INBOX;UID=42"))
        XCTAssertFalse(fetch.contains("-X"), "取信走 curl 内置 URL，不加 -X")
        XCTAssertTrue(fetch.contains("AUTH=LOGIN"))

        let markSeen = QQMailCurl.markSeenArguments(
            uid: "42", host: "imap.qq.com", user: "u@qq.com", auth: "app-code"
        )
        XCTAssertTrue(markSeen.contains("UID STORE 42 +FLAGS (\\Seen)"))

        let send = QQMailCurl.sendArguments(
            host: "smtp.qq.com", user: "u@qq.com", auth: "app-code",
            from: "u@qq.com", to: "v@qq.com"
        )
        XCTAssertTrue(send.contains("smtps://smtp.qq.com"))
        let fromIndex = try! XCTUnwrap(send.firstIndex(of: "--mail-from"))
        XCTAssertEqual(send[fromIndex + 1], "u@qq.com")
        let rcptIndex = try! XCTUnwrap(send.firstIndex(of: "--mail-rcpt"))
        XCTAssertEqual(send[rcptIndex + 1], "v@qq.com")
        let uploadIndex = try! XCTUnwrap(send.firstIndex(of: "--upload-file"))
        XCTAssertEqual(send[uploadIndex + 1], "-")
        XCTAssertTrue(send.contains("AUTH=LOGIN"), "SMTP 必须带 AUTH=LOGIN")

        let probe = QQMailCurl.authProbeArguments(
            host: "smtp.qq.com", user: "u@qq.com", auth: "app-code"
        )
        XCTAssertTrue(probe.contains("smtps://smtp.qq.com"))
        XCTAssertFalse(probe.contains("--mail-rcpt"))
        XCTAssertTrue(probe.contains("AUTH=LOGIN"))
    }

    func testProbeExitCodesAndFailureMessageScrubsSecrets() {
        for code: Int32 in [0, 8, 55, 56, 65] {
            XCTAssertTrue(QQMailCurl.probeSucceeded(exitCode: code), "\(code)")
        }
        for code: Int32 in [6, 7, 28, 67] {
            XCTAssertFalse(QQMailCurl.probeSucceeded(exitCode: code), "\(code)")
        }
        let auth = QQMailCurl.failureMessage(
            exitCode: 67, stderr: "535 login failed u@qq.com:app-code", secrets: ["app-code"]
        )
        XCTAssertTrue(auth.contains("邮箱认证失败"), auth)
        XCTAssertFalse(auth.contains("app-code"), "错误文案里不能出现凭证")
        XCTAssertTrue(auth.contains("***"), auth)
        XCTAssertTrue(QQMailCurl.failureMessage(exitCode: 28, stderr: "", secrets: []).contains("超时"))
        XCTAssertTrue(QQMailCurl.failureMessage(exitCode: 6, stderr: "", secrets: []).contains("连不上"))
        XCTAssertTrue(QQMailCurl.failureMessage(exitCode: 78, stderr: "", secrets: []).contains("没返回"))
        XCTAssertTrue(QQMailCurl.failureMessage(exitCode: 52, stderr: "", secrets: []).contains("exit 52"))
    }

    func testParseUidsAndLooksLikeMessage() {
        XCTAssertEqual(QQMailCurl.parseUids("* SEARCH 1 2 3\r\n* OK done\r\n"), ["1", "2", "3"])
        XCTAssertEqual(QQMailCurl.parseUids("* SEARCH 1 2 3\r\n", limit: 2), ["1", "2"])
        XCTAssertEqual(QQMailCurl.parseUids("* SEARCH\r\n"), [])
        XCTAssertEqual(QQMailCurl.parseUids("nonsense"), [])
        XCTAssertFalse(QQMailCurl.looksLikeMessage(""))
        XCTAssertFalse(QQMailCurl.looksLikeMessage("* OK no messages\r\n"))
        XCTAssertTrue(QQMailCurl.looksLikeMessage("From: a@qq.com\r\nSubject: hi\r\n\r\nbody"))
    }

    // MARK: - MailParsing

    func testComposeParseRoundTripAndDecodeWords() throws {
        let raw = MailParsing.compose(
            from: "u@qq.com", to: "v@qq.com", subject: "周报 2027", body: "第一行\n第二行",
            messageID: "<cc_7@mangoz.local>", inReplyTo: "<prev@x>",
            date: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertTrue(raw.contains("Message-ID: <cc_7@mangoz.local>"))
        XCTAssertTrue(raw.contains("In-Reply-To: <prev@x>"))
        XCTAssertTrue(raw.contains("Content-Transfer-Encoding: base64"))
        let parsed = try XCTUnwrap(MailParsing.parse(raw))
        XCTAssertEqual(parsed.subject, "周报 2027")
        XCTAssertEqual(parsed.from, "u@qq.com")
        XCTAssertEqual(parsed.messageID, "<cc_7@mangoz.local>")
        XCTAssertEqual(parsed.inReplyTo, "<prev@x>")
        XCTAssertEqual(parsed.body, "第一行\n第二行")

        XCTAssertEqual(MailParsing.decodeEncodedWords("=?UTF-8?B?5ZGo5oql?="), "周报")
        XCTAssertEqual(MailParsing.decodeEncodedWords("plain"), "plain")
        XCTAssertEqual(
            MailParsing.decodeEncodedWords("=?UTF-8?B?5ZGo5oql?= =?UTF-8?B?MjAyNw==?="),
            "周报 2027"
        )

        let html = "From: a@qq.com\r\nSubject: hi\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>你好<br>世界</p>"
        let parsedHTML = try XCTUnwrap(MailParsing.parse(html))
        XCTAssertTrue(parsedHTML.body.contains("你好"), parsedHTML.body)
        XCTAssertTrue(parsedHTML.body.contains("世界"), parsedHTML.body)
        XCTAssertFalse(parsedHTML.body.contains("<p>"), parsedHTML.body)

        let qp = "From: a@qq.com\r\nSubject: hi\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\ncaf=C3=A9=\r\nok"
        let parsedQP = try XCTUnwrap(MailParsing.parse(qp))
        XCTAssertEqual(parsedQP.body, "caféok")
    }

    // MARK: - MailAdapter（假 runner）

    func testConnectProbeSuccessAndAuthFailure() async throws {
        let ok = FakeCurlRunner { _, _ in (0, "", "") }
        let good = MailAdapter(credentials: credentials, runner: ok)
        try await good.connectProbe()
        let args = try XCTUnwrap(ok.calls.first?.0)
        XCTAssertTrue(args.contains("smtps://smtp.qq.com"))
        XCTAssertTrue(args.contains("AUTH=LOGIN"))

        let denied = FakeCurlRunner { _, _ in (67, "", "535 auth failed u@qq.com:app-code") }
        let bad = MailAdapter(credentials: credentials, runner: denied)
        do {
            try await bad.connectProbe()
            XCTFail("认证失败应抛错")
        } catch let error as ConnectorAdapterError {
            guard case .authFailed(let message) = error else { return XCTFail("应是 authFailed：\(error)") }
            XCTAssertTrue(message.contains("认证失败"), message)
            XCTAssertFalse(message.contains("app-code"), "不能泄露授权码")
            XCTAssertEqual(error.code, .connectorExpired)
        }
    }

    func testListUnreadSearchReadWithFakeRunner() async throws {
        let raw1 = rawMail(subject: "周报", messageID: "<m1@qq>", body: "本周进展\n第二行")
        let raw2 = rawMail(subject: "通知", messageID: "<m2@qq>", body: "系统维护")
        let runner = FakeCurlRunner { args, _ in
            if args.contains("UID SEARCH UNSEEN") { return (0, "* SEARCH 101 102\r\n", "") }
            if args.contains(where: { $0.contains("UID=101") }) { return (0, raw1, "") }
            if args.contains(where: { $0.contains("UID=102") }) { return (0, raw2, "") }
            return (0, "", "")
        }
        let adapter = MailAdapter(credentials: credentials, runner: runner)

        let unread = try await adapter.perform(tool: "mail.list_unread", args: .object([:]), idempotencyKey: nil)
        XCTAssertEqual(unread.summary, "未读 2 封")
        let parsed = try JSONDecoder().decode(JSONValue.self, from: Data(unread.content.utf8))
        let messages = try XCTUnwrap(parsed["messages"]?.arrayValue)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["id"]?.stringValue, "101")
        XCTAssertEqual(messages[0]["subject"]?.stringValue, "周报")
        XCTAssertEqual(messages[0]["from"]?.stringValue, "u@qq.com")
        XCTAssertEqual(messages[0]["message_id"]?.stringValue, "<m1@qq>")
        XCTAssertEqual(messages[0]["preview"]?.stringValue, "本周进展 第二行")
        for call in runner.calls {
            XCTAssertTrue(call.0.contains("AUTH=LOGIN"), "所有 curl 调用都带 AUTH=LOGIN")
        }

        let search = try await adapter.perform(
            tool: "mail.search", args: .object(["query": .string("周报")]), idempotencyKey: nil
        )
        let found = try XCTUnwrap(
            try JSONDecoder().decode(JSONValue.self, from: Data(search.content.utf8))["messages"]?.arrayValue
        )
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0]["id"]?.stringValue, "101")
        XCTAssertTrue(search.summary.contains("1 封"))

        let read = try await adapter.perform(
            tool: "mail.read", args: .object(["id": .string("101")]), idempotencyKey: nil
        )
        XCTAssertEqual(read.summary, "读了邮件：周报")
        let body = try JSONDecoder().decode(JSONValue.self, from: Data(read.content.utf8))
        XCTAssertEqual(body["body"]?.stringValue, "本周进展\n第二行")
        XCTAssertEqual(body["message_id"]?.stringValue, "<m1@qq>")

        do {
            _ = try await adapter.perform(tool: "mail.read", args: .object(["id": .string("999")]), idempotencyKey: nil)
            XCTFail("服务端无信应报 notFound")
        } catch let error as ConnectorAdapterError {
            guard case .notFound = error else { return XCTFail("\(error)") }
        }
        do {
            _ = try await adapter.perform(tool: "mail.read", args: .object([:]), idempotencyKey: nil)
            XCTFail("缺 id 应报 argsInvalid")
        } catch let error as ConnectorAdapterError {
            guard case .argsInvalid = error else { return XCTFail("\(error)") }
        }
        do {
            _ = try await adapter.perform(tool: "mail.archive", args: .object([:]), idempotencyKey: nil)
            XCTFail("不支持的动动作应报 unsupported")
        } catch let error as ConnectorAdapterError {
            guard case .unsupported = error else { return XCTFail("\(error)") }
        }
    }

    func testListUnreadFailureMapsErrorAndScrubsPassword() async throws {
        let runner = FakeCurlRunner { _, _ in (67, "", "535 auth failed for app-code") }
        let adapter = MailAdapter(credentials: credentials, runner: runner)
        do {
            _ = try await adapter.perform(tool: "mail.list_unread", args: .object([:]), idempotencyKey: nil)
            XCTFail("应失败")
        } catch let error as ConnectorAdapterError {
            guard case .failed(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("认证失败"), message)
            XCTAssertFalse(message.contains("app-code"), message)
            XCTAssertEqual(error.code, .connectorWriteFailed)
        }
    }

    func testSendStableMessageIDAndVerifiedSmtp250() async throws {
        let runner = FakeCurlRunner { args, _ in
            if args.contains(where: { $0.hasPrefix("smtps://") }) { return (0, "250 ok", "") }
            return (0, "", "")
        }
        let adapter = MailAdapter(credentials: credentials, runner: runner)
        let args: JSONValue = .object([
            "to": .string("v@qq.com"),
            "subject": .string("周报"),
            "body": .string("附件正文"),
            "in_reply_to": .string("<prev@qq>"),
        ])
        let first = try await adapter.perform(tool: "mail.send", args: args, idempotencyKey: "cc_7")
        XCTAssertEqual(first.externalID, "<cc_7@mangoz.local>")
        XCTAssertEqual(first.verified, "smtp_250")
        XCTAssertFalse(first.needsReadback)
        let firstContent = try JSONDecoder().decode(JSONValue.self, from: Data(first.content.utf8))
        XCTAssertEqual(firstContent["external_id"]?.stringValue, "<cc_7@mangoz.local>")
        XCTAssertEqual(firstContent["verified"]?.stringValue, "smtp_250")
        let firstCall = try XCTUnwrap(runner.calls.last)
        XCTAssertTrue(firstCall.0.contains("smtps://smtp.qq.com"))
        XCTAssertTrue(firstCall.0.contains("--mail-from"))
        let sent = String(data: try XCTUnwrap(firstCall.1), encoding: .utf8) ?? ""
        XCTAssertTrue(sent.contains("Message-ID: <cc_7@mangoz.local>"), sent)
        XCTAssertTrue(sent.contains("From: u@qq.com"))
        XCTAssertTrue(sent.contains("To: v@qq.com"))
        XCTAssertTrue(sent.contains("In-Reply-To: <prev@qq>"))

        // 同幂等键重发：Message-ID 稳定；不同键换新
        let second = try await adapter.perform(tool: "mail.send", args: args, idempotencyKey: "cc_7")
        XCTAssertEqual(second.externalID, "<cc_7@mangoz.local>")
        let third = try await adapter.perform(tool: "mail.send", args: args, idempotencyKey: "cc_8")
        XCTAssertEqual(third.externalID, "<cc_8@mangoz.local>")

        do {
            _ = try await adapter.perform(
                tool: "mail.send", args: .object(["to": .string("bad"), "subject": .string("x"), "body": .string("y")]),
                idempotencyKey: nil
            )
            XCTFail("收件人非法应报 argsInvalid")
        } catch let error as ConnectorAdapterError {
            guard case .argsInvalid = error else { return XCTFail("\(error)") }
        }

        // SMTP 拒收 → failed（短因抹凭证）
        let rejecting = FakeCurlRunner { _, _ in (55, "", "535 send rejected for app-code") }
        let bad = MailAdapter(credentials: credentials, runner: rejecting)
        do {
            _ = try await bad.perform(
                tool: "mail.send",
                args: .object([
                    "to": .string("v@qq.com"), "subject": .string("x"), "body": .string("y"),
                ]),
                idempotencyKey: "cc_9"
            )
            XCTFail("应失败")
        } catch let error as ConnectorAdapterError {
            guard case .failed = error else { return XCTFail("\(error)") }
            XCTAssertFalse(error.message.contains("app-code"), error.message)
        }
    }

    func testMailCredentialsValidAndJSONRoundTrip() throws {
        XCTAssertTrue(credentials.isValid)
        XCTAssertFalse(MailCredentials(user: "no-at-sign", password: "x").isValid)
        XCTAssertFalse(MailCredentials(user: "u@qq.com", password: "").isValid)
        XCTAssertEqual(credentials.host, "imap.qq.com")
        XCTAssertEqual(credentials.smtpHost, "smtp.qq.com")
        let json = credentials.json
        XCTAssertEqual(json["smtp_host"]?.stringValue, "smtp.qq.com")
        XCTAssertEqual(json["smtp_port"]?.intValue, 465)
        let round = try XCTUnwrap(MailCredentials(json: json))
        XCTAssertEqual(round, credentials)
        let encoded = try JSONEncoder().encode(credentials)
        let decoded = try JSONDecoder().decode(MailCredentials.self, from: encoded)
        XCTAssertEqual(decoded, credentials)
    }
}
