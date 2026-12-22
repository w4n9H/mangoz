import Foundation

/// 邮件账号凭证（仅 QQ 邮箱；`app.mangoz.connectors / v1` 的 `mail` 字段）。
/// IMAP `imap.qq.com:993` / SMTP `smtp.qq.com:465`（QQ 预设固定，不要求用户填；保留 host/port 字段兼容手填）。
public struct MailCredentials: Equatable, Codable, Sendable {
    public var host: String
    public var port: Int
    public var smtpHost: String
    public var smtpPort: Int
    public var user: String
    public var password: String

    public static let qqHost = "imap.qq.com"
    public static let qqPort = 993
    public static let qqSMTPHost = "smtp.qq.com"
    public static let qqSMTPPort = 465

    public init(
        host: String = MailCredentials.qqHost,
        port: Int = MailCredentials.qqPort,
        smtpHost: String = MailCredentials.qqSMTPHost,
        smtpPort: Int = MailCredentials.qqSMTPPort,
        user: String,
        password: String
    ) {
        self.host = host
        self.port = port
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
        self.user = user
        self.password = password
    }

    enum CodingKeys: String, CodingKey {
        case host, port, user, password
        case smtpHost = "smtp_host"
        case smtpPort = "smtp_port"
    }

    /// `user` 是 QQ 邮箱地址（含 @qq.com / @foxmail.com），`password` 是授权码不是登录密码。
    public var isValid: Bool {
        !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && user.contains("@")
            && !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var json: JSONValue {
        .object([
            "host": .string(host),
            "port": .int(Int64(port)),
            "smtp_host": .string(smtpHost),
            "smtp_port": .int(Int64(smtpPort)),
            "user": .string(user),
            "password": .string(password),
        ])
    }

    public init?(json: JSONValue) {
        guard let user = json.optionalString("user"), !user.isEmpty,
              let password = json.optionalString("password"), !password.isEmpty
        else { return nil }
        self.init(
            host: json.string("host", default: MailCredentials.qqHost),
            port: json.optionalInt("port") ?? MailCredentials.qqPort,
            smtpHost: json.string("smtp_host", default: MailCredentials.qqSMTPHost),
            smtpPort: json.optionalInt("smtp_port") ?? MailCredentials.qqSMTPPort,
            user: user, password: password
        )
    }
}

/// 连接器凭证存储协议（真实走钥匙串；测试注入内存 store）。
public protocol ConnectorCredentialStore: Sendable {
    func readMail() -> MailCredentials?
    func saveMail(_ credentials: MailCredentials) throws
    func deleteMail() throws
}

/// 连接器凭证唯一来源：`KeychainDriver` service `app.mangoz.connectors` / account `v1`，
/// 值 = JSON `{ "mail": { host, port, smtp_host, smtp_port, user, password } }`。
/// 凭证绝不进账本 / 快照 / 日志。日历走系统权限，无凭证。
public final class ConnectorKeychain: ConnectorCredentialStore, @unchecked Sendable {
    public static let service = "app.mangoz.connectors"
    public static let account = "v1"
    public static let mailKey = "mail"

    private let driver: any KeychainDriver
    private let lock = NSLock()
    /// 进程内只读一次：nil = 本进程还没读过钥匙串；读完即使为空也缓存，之后所有读走内存。
    private var cache: [String: JSONValue]?

    public init(driver: any KeychainDriver = SystemKeychainDriver()) {
        self.driver = driver
    }

    private func readRootLocked() -> [String: JSONValue] {
        if let cache { return cache }
        var root: [String: JSONValue] = [:]
        if let data = driver.read(service: Self.service, account: Self.account),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data),
           let object = value.objectValue {
            root = object
        }
        cache = root
        return root
    }

    private func writeRootLocked(_ root: [String: JSONValue]) throws {
        if root.isEmpty {
            try driver.delete(service: Self.service, account: Self.account)
            cache = [:]
            return
        }
        let data = try LedgerCodec.encodePayloadText(.object(root)).data(using: .utf8) ?? Data("{}".utf8)
        try driver.save(service: Self.service, account: Self.account, data: data)
        cache = root
    }

    public func readMail() -> MailCredentials? {
        lock.lock()
        defer { lock.unlock() }
        guard let raw = readRootLocked()[Self.mailKey] else { return nil }
        return MailCredentials(json: raw)
    }

    public func saveMail(_ credentials: MailCredentials) throws {
        guard credentials.isValid else { throw KeychainStoreError.emptyKey }
        lock.lock()
        defer { lock.unlock() }
        var root = readRootLocked()
        root[Self.mailKey] = credentials.json
        try writeRootLocked(root)
    }

    public func deleteMail() throws {
        lock.lock()
        defer { lock.unlock() }
        var root = readRootLocked()
        root.removeValue(forKey: Self.mailKey)
        try writeRootLocked(root)
    }
}

/// 内存凭证存储（测试用；不碰真实钥匙串）。
public final class InMemoryConnectorCredentials: ConnectorCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var mail: MailCredentials?

    public init(mail: MailCredentials? = nil) {
        self.mail = mail
    }

    public func readMail() -> MailCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return mail
    }

    public func saveMail(_ credentials: MailCredentials) throws {
        lock.lock()
        defer { lock.unlock() }
        guard credentials.isValid else { throw KeychainStoreError.emptyKey }
        mail = credentials
    }

    public func deleteMail() throws {
        lock.lock()
        defer { lock.unlock() }
        mail = nil
    }
}
