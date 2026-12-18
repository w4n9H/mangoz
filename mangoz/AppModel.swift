import Foundation
import Combine
import MangoZCore

@MainActor
final class AppModel: ObservableObject {
    enum BootOutcome: Equatable {
        /// 启动流程跑完（锁 → 修尾 → 取号 → 开库追平）；即使 UI 后续出错也已就绪
        case ready
        /// 已有实例持有 `.lock`：调用方激活旧实例并退出本进程，不写账
        case alreadyRunning
        /// 人格文件校验失败（缺文件 / sha256 对不上 / 缺版本标记）：不抢锁、不写账、不建库
        case personaInvalid(String)
        case failed
    }

    @Published private(set) var status: AssistantStatus = .idle
    @Published private(set) var messages: [ProjectedMessage] = []
    @Published private(set) var lastReply: String?
    @Published private(set) var lastReplyTime: String?
    @Published var pinned = false
    @Published private(set) var focusTick = 0
    @Published private(set) var settingsTick = 0
    @Published private(set) var hasStoredKey = false
    /// 最近一次发消息因 401 被拒（设置窗状态行显示「校验失败」）
    @Published private(set) var keyRejected = false
    /// 三场景路由（P2b）：从投影 meta.models 读回，设置窗改动即写配置事件折库
    @Published private(set) var routes: ModelRoutes = .defaults

    private var session: AppSession?
    private var runtime: AgentRuntime?
    private var rootURL: URL?
    private var nightly: NightlyOrganizer?
    private var booted = false
    /// 启动门校验通过的人设稳定层（P2.1；P2.5 装配时渲染 system）
    private(set) var persona: PersonaSpec?

    var isWriting: Bool { status == .writing }

    /// 启动门没过 / 锁被占时没有 session：退出不走异步 shutdown（P2 §8.6）
    var hasOpenSession: Bool { session != nil }

    /// 录 / 缓存路径用的数据根（`MANGOZ_HOME` 或 `~/.mangoz`）
    var dataRoot: URL { rootURL ?? AppPaths.defaultRoot }

    /// 麦克风按钮是否可用：要有 key（DEBUG 下 `MANGOZ_SKIP_KEYCHAIN=1` 视为有）
    var canUseSpeech: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return true }
        #endif
        return hasStoredKey
    }

    /// 语音输入取 key（与聊天同一把；不跨线程访问 AppModel 状态）
    nonisolated static func speechAPIKey() -> String? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return "sk-debug" }
        #endif
        return MiniMaxKeychain.readAPIKey()
    }

    var statusText: String { status.text }

    var statusIsAlert: Bool { status.isAlert }

    /// 设置窗的钥匙串状态行
    var apiKeyState: APIKeyState {
        if keyRejected { return .rejected }
        return hasStoredKey ? .configured : .missing
    }

    /// S 状态行是否可点开设置（没配 key / key 被 401 拒了）
    var statusOpensSettings: Bool { status == .missingKey || keyRejected }

    func requestInputFocus() {
        focusTick &+= 1
    }

    func requestSettingsFocus() {
        settingsTick &+= 1
    }

    /// 启动流程（P1 §6 / P2 §8.6）：校验 persona → 锁 → 修尾 → 取号 → 写 system(start) → 开库追平 → 装运行时。
    func boot() async -> BootOutcome {
        guard !booted else { return session != nil ? .ready : .failed }
        booted = true
        let persona: PersonaSpec
        do {
            persona = try Self.loadPersona()
        } catch let error as PersonaSpecError {
            NSLog("MangoZ boot failed (persona): \(error.description)")
            status = .offline
            return .personaInvalid(error.description)
        } catch {
            NSLog("MangoZ boot failed (persona): \(error)")
            status = .offline
            return .personaInvalid("\(error)")
        }
        self.persona = persona
        let root: URL = ProcessInfo.processInfo.environment["MANGOZ_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? AppPaths.defaultRoot
        rootURL = root
        do {
            let session = try await AppSession.open(root: root)
            self.session = session
            SpeechAssetPolicy.cleanupOnBoot(directory: AppPaths.speechCacheDirectory(root: root))
            let client = MiniMaxClient(apiKeyProvider: { MiniMaxKeychain.readAPIKey() })
            runtime = AgentRuntime(
                root: root,
                writer: session.writer,
                projector: session.projector,
                model: client,
                persona: persona,
                recall: SQLiteRecallIndex(projector: session.projector)
            )
            nightly = NightlyOrganizer(
                root: root,
                writer: session.writer,
                reader: session.reader,
                projector: session.projector,
                model: client
            )
            refreshFromProjection()
            refreshKeyPresence()
            status = keyMissing() ? .missingKey : .idle
            scheduleNightlyAfterBoot()
            return .ready
        } catch let error as InstanceLockError {
            if case .alreadyLocked = error {
                return .alreadyRunning
            }
            NSLog("MangoZ boot failed (lock): \(error)")
            status = .offline
            return .failed
        } catch {
            NSLog("MangoZ boot failed: \(error)")
            status = .offline
            return .failed
        }
    }

    /// 启动后触发夜间整理（P2 §8.5）：DEBUG 下 `MANGOZ_RUN_NIGHTLY=1` 强制对 dueDay（否则今天）跑一次。
    private func scheduleNightlyAfterBoot() {
        #if DEBUG
        let force = ProcessInfo.processInfo.environment["MANGOZ_RUN_NIGHTLY"] == "1"
        #else
        let force = false
        #endif
        Task { [weak self] in
            guard let self, let session = self.session, let nightly = self.nightly else { return }
            if force {
                let now = Date()
                let events = (try? session.reader.readAll()) ?? []
                let day = NightlySchedule.dueDay(now: now, events: events)
                    ?? NightlySchedule.today(now: now)
                let outcome = await nightly.run(day: day, force: true)
                if case .failed(let reason) = outcome.status {
                    NSLog("MangoZ nightly failed: \(reason)")
                }
            } else {
                let outcome = await nightly.runIfDue()
                if case .failed(let reason) = outcome.status {
                    NSLog("MangoZ nightly failed: \(reason)")
                }
            }
        }
    }

    /// 回合成功结束且不处于写状态时异步触发（失败只 NSLog，不吞回执）。
    private func scheduleNightlyIfDue() {
        guard nightly != nil else { return }
        Task { [weak self] in
            guard let self, let nightly = self.nightly else { return }
            let outcome = await nightly.runIfDue()
            if case .failed(let reason) = outcome.status {
                NSLog("MangoZ nightly failed: \(reason)")
            }
        }
    }

    /// 正常退出：追加 system(stop)、关库、放锁。
    func shutdown() async {
        guard let session else { return }
        self.session = nil
        runtime = nil
        do {
            _ = try await session.shutdown()
        } catch {
            NSLog("MangoZ shutdown failed: \(error)")
        }
    }

    /// 右键「重建投影」（P2 §7）：读全量 → 清库重放 → 追加 `system(rebuild, manual)` → 刷新界面。
    func rebuildProjection() async {
        guard let session else { return }
        do {
            _ = try await ProjectionSync.rebuildManual(
                databaseURL: AppPaths.databaseURL(root: session.root),
                reader: session.reader,
                writer: session.writer
            )
            refreshFromProjection()
        } catch {
            NSLog("MangoZ rebuild projection failed: \(error)")
        }
    }

    /// 发一句（可带一张待发图）：成功返回 true（调用方清草稿与图），失败返回 false（草稿与图保留）。
    @discardableResult
    func send(_ text: String, channel: String, image: PendingImage? = nil) async -> Bool {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText || image != nil else { return false }
        guard let runtime else {
            status = .offline
            return false
        }
        // 没配 key：不写 blob 也不落账（P1 §9 / P2a §7）
        if keyMissing() {
            hasStoredKey = false
            status = .missingKey
            return false
        }
        status = .writing
        do {
            _ = try await runtime.send(text, channel: channel, image: image) { [weak self] in
                // user_message 已落账并折进投影：M 立刻显示用户那句，再等回复
                self?.refreshFromProjection()
            }
            keyRejected = false
            hasStoredKey = true
            status = .idle
            refreshFromProjection()
            scheduleNightlyIfDue()
            return true
        } catch let error as ModelClientError {
            if error == .missingKey { hasStoredKey = false }
            if case .unauthorized = error { keyRejected = true }
            status = error == .missingKey ? .missingKey : .failed(error.shortReason)
            refreshFromProjection()
            return false
        } catch {
            status = .failed(Self.shortReason(error))
            refreshFromProjection()
            return false
        }
    }

    /// 保存 key 进钥匙串（空串拒绝）。成功返回 true，并把「还没配 key / 校验失败」状态复位。
    @discardableResult
    func saveAPIKey(_ raw: String) -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" {
            applyKeySaved()
            return true
        }
        #endif
        do {
            try MiniMaxKeychain.saveAPIKey(key)
            applyKeySaved()
            return true
        } catch {
            NSLog("MangoZ save key failed: \(error)")
            return false
        }
    }

    func refreshKeyPresence() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return }
        #endif
        hasStoredKey = MiniMaxKeychain.readAPIKey() != nil
    }

    private func applyKeySaved() {
        let wasRejected = keyRejected
        hasStoredKey = true
        keyRejected = false
        if status == .missingKey || wasRejected {
            status = .idle
        }
    }

    /// 设置窗改某个场景的路由：校验 → 追加 `system(config, models)` 事件 → 折库 → 发布新路由。
    /// 成功返回 nil；失败返回该行下方小字（校验不过不 append）。同值不改不写事件。
    func setRoute(
        _ scene: ModelRoutes.Scene, model modelID: String, thinking: ThinkingLevel
    ) async -> String? {
        let route = ModelRoute(model: modelID, thinking: thinking)
        guard route.validate() else { return "这个模型不支持这个思考档" }
        var next = routes
        next[scene] = route
        guard next != routes else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = routes
        routes = next
        do {
            let event = try await session.writer.appendSystemConfig(key: "models", value: next.json)
            try session.projector.apply(event)
            routes = ModelRoutes.load(projector: session.projector)
            return nil
        } catch {
            if routes == next { routes = previous }
            NSLog("MangoZ save route failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    func refreshFromProjection() {
        guard let session else { return }
        routes = ModelRoutes.load(projector: session.projector)
        let rows = (try? session.projector.messages()) ?? []
        messages = rows
        if let last = rows.last(where: { $0.role == "assistant" }) {
            lastReply = last.text
            lastReplyTime = TimeText.hhmm(fromISO: last.ts)
        } else {
            lastReply = nil
            lastReplyTime = nil
        }
    }

    private static func shortReason(_ error: Error) -> String {
        if let error = error as? ModelClientError { return error.shortReason }
        if error is BlobStoreError { return "图片没存住，再试一次" }
        return "出错了"
    }

    /// 人格文件从 App bundle 的 `Contents/Resources/persona/` 读；DEBUG 可用 `MANGOZ_PERSONA_DIR`
    /// 指到临时目录（手测篡改 / 缺文件不启动，不动正式包）。
    private static func loadPersona() throws -> PersonaSpec {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["MANGOZ_PERSONA_DIR"], !override.isEmpty {
            return try PersonaSpec.load(
                directory: URL(fileURLWithPath: override, isDirectory: true)
            )
        }
        #endif
        return try PersonaSpec.bundled()
    }

    /// 只在 DEBUG 手测 / 截图时可用 `MANGOZ_SKIP_KEYCHAIN=1` 跳过钥匙串读取（避免重签名后的系统授权弹窗挡住 UI）。
    private func keyMissing() -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return false }
        #endif
        return MiniMaxKeychain.readAPIKey() == nil
    }
}
