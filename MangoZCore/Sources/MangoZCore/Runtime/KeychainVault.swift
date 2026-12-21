import Foundation
import Security

/// 全部 API key 共用一个钥匙串条目（`app.mangoz.vault / v1`，值 = JSON 字典「逻辑键 → 明文」）。
///
/// ── 为什么要合并（对齐 MangoX `SecretVault`）────────────────────────────────
/// macOS 的钥匙串授权粒度是**每个条目一次**，不是每次读一次。原来 MiniMax 与 DeepSeek
/// 分两条（`app.mangoz.minimax / apiKey`、`app.mangoz.deepseek / apiKey`）⇒ 每次重新编译
/// （ad-hoc 签名的 cdhash 变了，上次点的「始终允许」认不出新二进制）要连着输两次密码。
/// 合并成一条 ⇒ 每次启动 / 重编只授权一次；以后再加第三把 key 也不增加次数。
///
/// ── 约定 ──────────────────────────────────────────────────────────────────
/// ① 一个条目：service `app.mangoz.vault` / account `v1`，加 key 不改条目数。
/// ② 进程内只读一次：首次访问把整条读进内存缓存，之后所有读走内存；写 = 改内存 + 整条写回。
/// ③ 老版本的两条独立条目只读不写：vault 条目还不存在时读它们搬进 vault 落盘（一次性迁移），
///    vault 一旦存在就不再回读老位置；老条目**不删**（避免删条目再弹授权，也不碰别人建的条目）。
/// ④ 清空最后一把 key 时保留空的 `{}` 条目而不是删掉 —— 否则下次启动 vault 不存在，
///    又会把老条目里的旧 key 迁回来（「清除 DeepSeek key」失效）。
///
/// key 明文只在钥匙串与本进程内存里，不进账本 / 日志 / 快照。
public final class KeychainVault: @unchecked Sendable {
    /// 唯一的那个钥匙串条目。
    public static let service = "app.mangoz.vault"
    public static let account = "v1"

    /// 逻辑键（同一条目 JSON 字典里的键）。
    public static let minimaxKey = "minimax"
    public static let deepseekKey = "deepseek"

    /// 老版本的独立条目（只读迁移用）。
    public static let legacyMinimaxService = "app.mangoz.minimax"
    public static let legacyDeepseekService = "app.mangoz.deepseek"
    public static let legacyAccount = "apiKey"

    /// 模块内共用实例（`MiniMaxKeychain` / `DeepSeekKeychain` 都走它）。
    public static let shared = KeychainVault()

    private let driver: any KeychainDriver
    private let lock = NSLock()
    /// `nil` = 本进程还没读过钥匙串；读完即使为空也是非 nil（保证进程内只碰一次钥匙串）。
    private var cache: [String: String]?

    public init(driver: any KeychainDriver = SystemKeychainDriver()) {
        self.driver = driver
    }

    public func read(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        guard let value = cache?[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// 写入（并入内存缓存后整条写回）。空串直接拒绝，不碰钥匙串。
    public func save(_ raw: String, for key: String) throws {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw KeychainStoreError.emptyKey }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        cache?[key] = value
        try persist()
    }

    /// 清除某一个键（不存在也算成功；条目本身保留，见约定 ④）。
    public func clear(_ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        guard cache?[key] != nil else { return }
        cache?.removeValue(forKey: key)
        try persist()
    }

    // MARK: - 私有（调用方已持锁）

    private func loadIfNeeded() {
        guard cache == nil else { return }
        // ① 先读唯一的 vault 条目
        if let data = driver.read(service: Self.service, account: Self.account),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            cache = decoded
            return
        }
        // ② 还没有 vault 条目：从老位置一次性迁移（只读；搬完立刻写 vault 落盘）
        var migrated: [String: String] = [:]
        let legacy: [(service: String, key: String)] = [
            (Self.legacyMinimaxService, Self.minimaxKey),
            (Self.legacyDeepseekService, Self.deepseekKey),
        ]
        for entry in legacy {
            guard let data = driver.read(service: entry.service, account: Self.legacyAccount),
                  let value = String(data: data, encoding: .utf8)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty
            else { continue }
            migrated[entry.key] = value
        }
        cache = migrated
        if !migrated.isEmpty {
            try? persist()
        }
    }

    private func persist() throws {
        guard let cache else { return }
        let data = try JSONEncoder().encode(cache)
        try driver.save(service: Self.service, account: Self.account, data: data)
    }
}
