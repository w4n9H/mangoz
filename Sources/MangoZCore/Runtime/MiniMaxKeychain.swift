import Foundation
import Security

/// MiniMax API key 的唯一来源：Keychain（service `app.mangoz.minimax`、account `apiKey`）。
/// key 不进账本 / 日志 / 快照（技术方案① §02）。
public enum MiniMaxKeychain {
    public static let service = "app.mangoz.minimax"
    public static let account = "apiKey"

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
}
