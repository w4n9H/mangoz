import Foundation
import Security

/// 钥匙串读写驱动（默认走系统 Keychain；测试注入内存驱动，不碰真实登录钥匙串）。
public protocol KeychainDriver: Sendable {
    func read(service: String, account: String) -> Data?
    func save(service: String, account: String, data: Data) throws
    func delete(service: String, account: String) throws
}

public enum KeychainStoreError: Error, Equatable, Sendable {
    case emptyKey
    case osStatus(Int32)
}

/// 系统钥匙串通用密码（`kSecClassGenericPassword`）。
public struct SystemKeychainDriver: KeychainDriver {
    public init() {}

    public func read(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    public func save(service: String, account: String, data: Data) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update = SecItemUpdate(
            base as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if update == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainStoreError.osStatus(status) }
        } else if update != errSecSuccess {
            throw KeychainStoreError.osStatus(update)
        }
    }

    public func delete(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(status)
        }
    }
}

/// 一条钥匙串条目（service + account）：读 / 存（已存在则更新）/ 清（幂等）。
public struct KeychainStore: Sendable {
    public let service: String
    public let account: String
    private let driver: any KeychainDriver

    public init(
        service: String,
        account: String = "apiKey",
        driver: any KeychainDriver = SystemKeychainDriver()
    ) {
        self.service = service
        self.account = account
        self.driver = driver
    }

    public func read() -> String? {
        guard let data = driver.read(service: service, account: account),
              let key = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else { return nil }
        return key
    }

    /// 写入（已存在则更新）。空串直接拒绝，不碰钥匙串。
    public func save(_ raw: String) throws {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw KeychainStoreError.emptyKey }
        try driver.save(service: service, account: account, data: Data(key.utf8))
    }

    /// 清除（条目不存在也算成功）。
    public func clear() throws {
        try driver.delete(service: service, account: account)
    }
}

/// DeepSeek API key 的唯一来源（可选，仅用于 `web.search` / `web.fetch`）：
/// Keychain `app.mangoz.deepseek / apiKey`，与 MiniMax、MangoY 的 `cn.mangoy.secrets` 分条目。
/// key 不进账本 / 快照 / 日志。
public enum DeepSeekKeychain {
    public static let service = "app.mangoz.deepseek"
    public static let account = "apiKey"
    public static let store = KeychainStore(service: service, account: account)

    public static func readAPIKey() -> String? {
        store.read()
    }

    public static func saveAPIKey(_ raw: String) throws {
        try store.save(raw)
    }

    public static func clearAPIKey() throws {
        try store.clear()
    }
}
