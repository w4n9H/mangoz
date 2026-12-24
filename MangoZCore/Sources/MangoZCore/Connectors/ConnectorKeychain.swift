import Foundation

/// 邮件账号凭证（仅 QQ 邮箱；与 API key 共用唯一钥匙串条目 `app.mangoz.vault / v1` 的 `connectors.mail` 字段）。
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
/// 邮件沿用 `MailCredentials` 便捷方法；其余连接器按 `connector id → JSON` 通用存取
/// （键都在同一个 vault 的 `connectors` 对象下，不单独开钥匙串条目）。
public protocol ConnectorCredentialStore: Sendable {
    func readMail() -> MailCredentials?
    func saveMail(_ credentials: MailCredentials) throws
    func deleteMail() throws
    func readValue(for id: String) -> JSONValue?
    func saveValue(_ value: JSONValue, for id: String) throws
    func deleteValue(for id: String) throws
}

/// 连接器凭证唯一来源：与 API key 共用 `app.mangoz.vault / v1` 里的 `connectors` 逻辑键，
/// 值 = `{ "mail": { host, port, smtp_host, smtp_port, user, password } }`。
/// 不再单独占 `app.mangoz.connectors` 条目（一次重编最多只授权一次；老条目只留不读）。
/// 凭证绝不进账本 / 快照 / 日志。日历走系统权限，无凭证。
public final class ConnectorKeychain: ConnectorCredentialStore, @unchecked Sendable {
    /// 与 `KeychainVault` 同一条：所有密钥共用唯一的 `app.mangoz.vault / v1`。
    public static let service = KeychainVault.service
    public static let account = KeychainVault.account
    public static let vaultKey = KeychainVault.connectorsKey
    public static let mailKey = "mail"
    /// 老版本的独立连接器条目（只作历史说明，不再读写）。
    public static let legacyService = "app.mangoz.connectors"

    private let vault: KeychainVault

    public init(vault: KeychainVault = .shared) {
        self.vault = vault
    }

    /// 测试 / 隔离实例：用指定驱动建一个独立 vault（进程内仍只读一次）。
    public init(driver: any KeychainDriver) {
        self.vault = KeychainVault(driver: driver)
    }

    public func readMail() -> MailCredentials? {
        guard let container = vault.readValue(Self.vaultKey)?.objectValue,
              let raw = container[Self.mailKey]
        else { return nil }
        return MailCredentials(json: raw)
    }

    public func saveMail(_ credentials: MailCredentials) throws {
        guard credentials.isValid else { throw KeychainStoreError.emptyKey }
        try vault.updateValue(Self.vaultKey) { existing in
            var root = existing?.objectValue ?? [:]
            root[Self.mailKey] = credentials.json
            return .object(root)
        }
    }

    public func deleteMail() throws {
        try deleteValue(for: Self.mailKey)
    }

    public func readValue(for id: String) -> JSONValue? {
        guard !id.isEmpty,
              let container = vault.readValue(Self.vaultKey)?.objectValue
        else { return nil }
        return container[id]
    }

    public func saveValue(_ value: JSONValue, for id: String) throws {
        guard !id.isEmpty, value.objectValue != nil else { throw KeychainStoreError.emptyKey }
        try vault.updateValue(Self.vaultKey) { existing in
            var root = existing?.objectValue ?? [:]
            root[id] = value
            return .object(root)
        }
    }

    public func deleteValue(for id: String) throws {
        guard !id.isEmpty else { return }
        try vault.updateValue(Self.vaultKey) { existing in
            guard var root = existing?.objectValue else { return nil }
            root.removeValue(forKey: id)
            return root.isEmpty ? nil : .object(root)
        }
    }
}

/// 内存凭证存储（测试用；不碰真实钥匙串）。
public final class InMemoryConnectorCredentials: ConnectorCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: JSONValue]

    public init(mail: MailCredentials? = nil) {
        self.values = mail.map { [ConnectorKeychain.mailKey: $0.json] } ?? [:]
    }

    public func readMail() -> MailCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return values[ConnectorKeychain.mailKey].flatMap(MailCredentials.init(json:))
    }

    public func saveMail(_ credentials: MailCredentials) throws {
        guard credentials.isValid else { throw KeychainStoreError.emptyKey }
        lock.lock()
        defer { lock.unlock() }
        values[ConnectorKeychain.mailKey] = credentials.json
    }

    public func deleteMail() throws {
        try deleteValue(for: ConnectorKeychain.mailKey)
    }

    public func readValue(for id: String) -> JSONValue? {
        lock.lock()
        defer { lock.unlock() }
        return values[id]
    }

    public func saveValue(_ value: JSONValue, for id: String) throws {
        guard !id.isEmpty, value.objectValue != nil else { throw KeychainStoreError.emptyKey }
        lock.lock()
        defer { lock.unlock() }
        values[id] = value
    }

    public func deleteValue(for id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: id)
    }
}
