import Foundation
import Security

/// MiniMax API key 的唯一来源：与 DeepSeek key 共用一条钥匙串条目
/// （`KeychainVault`：service `app.mangoz.vault`、account `v1`，逻辑键 `minimax`）。
/// 合并成一条后每次重新编译只授权一次（而不是两把 key 各弹一次密码框）。
/// key 不进账本 / 日志 / 快照（技术方案① §02）。
public enum MiniMaxKeychain {
    /// 老版本的独立 service 名（仅作迁移读取位置；新写入只进 `KeychainVault`）。
    public static let service = KeychainVault.legacyMinimaxService
    public static let account = KeychainVault.legacyAccount
    /// 在共用 vault 条目里的逻辑键。
    public static let vaultKey = KeychainVault.minimaxKey

    public enum KeychainError: Error, Equatable {
        case emptyKey
        case osStatus(OSStatus)
    }

    public static func readAPIKey() -> String? {
        KeychainVault.shared.read(vaultKey)
    }

    /// 写入（已存在则更新）。空串直接拒绝，不碰钥匙串。
    public static func saveAPIKey(_ raw: String) throws {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw KeychainError.emptyKey }
        do {
            try KeychainVault.shared.save(key, for: vaultKey)
        } catch KeychainStoreError.emptyKey {
            throw KeychainError.emptyKey
        } catch KeychainStoreError.osStatus(let status) {
            throw KeychainError.osStatus(status)
        } catch {
            throw KeychainError.osStatus(errSecInternalError)
        }
    }
}
