import Foundation
import Security

/// 全部密钥共用一个钥匙串条目（`app.mangoz.vault / v1`，值 = JSON 对象：逻辑键 → 值）。
/// 包含 API key（`minimax` / `deepseek`，字符串）和连接器凭证（`connectors`，对象，如 `mail`）。
///
/// ── 为什么要合并（对齐 MangoX `SecretVault`）────────────────────────────────
/// macOS 的钥匙串授权粒度是**每个条目一次**，不是每次读一次。条目一多，每次重新编译
/// （ad-hoc 签名的 cdhash 变了，上次点的「始终允许」认不出新二进制）就要连着输好几次密码。
/// 全部塞进同一个条目 ⇒ 每次启动 / 重编最多只授权一次；以后再加新凭证也不增加次数。
///
/// ── 约定 ──────────────────────────────────────────────────────────────────
/// ① 一个条目：service `app.mangoz.vault` / account `v1`，加 key / 连接器不改条目数。
/// ② 进程内只读一次：首次访问把整条读进内存缓存，之后所有读走内存；写 = 改内存 + 整条写回。
/// ③ 老版本的独立条目（`app.mangoz.minimax` / `app.mangoz.deepseek` / `app.mangoz.connectors`）
///    只读不写：vault 条目还不存在时读前两条搬进 vault 落盘（一次性迁移），vault 一旦存在就
///    不再回读老位置；老条目**不删**（避免删条目再弹授权，也不碰别人建的条目）。
/// ④ 清空最后一把 key / 断开邮箱时保留空的 `{}` 条目而不是删掉 —— 否则下次启动 vault 不存在，
///    又会把老条目里的旧值迁回来。
///
/// 明文只在钥匙串与本进程内存里，不进账本 / 日志 / 快照。
public final class KeychainVault: @unchecked Sendable {
    /// 唯一的那个钥匙串条目。
    public static let service = "app.mangoz.vault"
    public static let account = "v1"

    /// 逻辑键（同一条目 JSON 对象里的键）。
    public static let minimaxKey = "minimax"
    public static let deepseekKey = "deepseek"
    /// 连接器凭证（值 = `{ "mail": { host, port, smtp_host, smtp_port, user, password } }`）。
    public static let connectorsKey = "connectors"

    /// 老版本的独立条目（只读迁移用）。
    public static let legacyMinimaxService = "app.mangoz.minimax"
    public static let legacyDeepseekService = "app.mangoz.deepseek"
    public static let legacyAccount = "apiKey"

    /// 模块内共用实例（`MiniMaxKeychain` / `DeepSeekKeychain` / `ConnectorKeychain` 都走它）。
    public static let shared = KeychainVault()

    private let driver: any KeychainDriver
    private let lock = NSLock()
    /// `nil` = 本进程还没读过钥匙串；读完即使为空也是非 nil（保证进程内只碰一次钥匙串）。
    private var cache: [String: JSONValue]?

    public init(driver: any KeychainDriver = SystemKeychainDriver()) {
        self.driver = driver
    }

    /// 读字符串型逻辑键（API key）；空串 / 非字符串返回 nil。
    public func read(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        guard let value = cache?[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// 读任意 JSON 值（如 `connectors` 对象）。
    public func readValue(_ key: String) -> JSONValue? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return cache?[key]
    }

    /// 写入字符串（并入内存缓存后整条写回）。空串直接拒绝，不碰钥匙串。
    public func save(_ raw: String, for key: String) throws {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw KeychainStoreError.emptyKey }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        cache?[key] = .string(value)
        try persist()
    }

    /// 原子读改写某个逻辑键：`transform` 拿到旧值返回新值；返回 nil = 删掉该逻辑键（条目本身保留）。
    /// 值没变不写钥匙串。
    public func updateValue(
        _ key: String, _ transform: (JSONValue?) throws -> JSONValue?
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        let old = cache?[key]
        let new = try transform(old)
        if new == old { return }
        if let new {
            cache?[key] = new
        } else {
            cache?.removeValue(forKey: key)
        }
        try persist()
    }

    /// 清除某一个键（不存在也算成功；条目本身保留，见约定 ④）。
    public func clear(_ key: String) throws {
        try updateValue(key) { _ in nil }
    }

    // MARK: - 私有（调用方已持锁）

    private func loadIfNeeded() {
        guard cache == nil else { return }
        // ① 先读唯一的 vault 条目（兼容老的 [String: String] 扁平 JSON：字符串值仍是 .string）
        if let data = driver.read(service: Self.service, account: Self.account),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
           let object = decoded.objectValue {
            cache = object
            return
        }
        // ② 还没有 vault 条目：从老 API key 位置一次性迁移（只读；搬完立刻写 vault 落盘）
        var migrated: [String: JSONValue] = [:]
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
            migrated[entry.key] = .string(value)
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
