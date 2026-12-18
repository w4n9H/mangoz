import Foundation
import Security

/// MiniMax API key 的唯一来源：Keychain（service `app.mangoz.minimax`、account `apiKey`）。
/// key 不进账本 / 日志 / 快照（技术方案① §02）。
public enum MiniMaxKeychain {
    public static let service = "app.mangoz.minimax"
    public static let account = "apiKey"

    public enum KeychainError: Error, Equatable {
        case emptyKey
        case osStatus(OSStatus)
    }

    public static func readAPIKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else { return nil }
        return key
    }

    /// 写入（已存在则更新）。空串直接拒绝，不碰钥匙串。
    public static func saveAPIKey(_ raw: String) throws {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw KeychainError.emptyKey }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(key.utf8)
        let update = SecItemUpdate(
            base as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if update == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError.osStatus(status) }
        } else if update != errSecSuccess {
            throw KeychainError.osStatus(update)
        }
    }
}
