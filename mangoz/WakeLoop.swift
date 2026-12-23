import Foundation
import MangoZCore

/// P4.7 App 时钟：正式包就是系统时钟；DEBUG 下 `MANGOZ_CLOCK_OFFSET=<秒>` 给系统时间加偏移，手测拨表用。
struct AppClock: Clock {
    private let offset: TimeInterval

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        #if DEBUG
        offset = environment["MANGOZ_CLOCK_OFFSET"].flatMap { TimeInterval($0) } ?? 0
        #else
        _ = environment
        offset = 0
        #endif
    }

    func now() -> Date {
        Date().addingTimeInterval(offset)
    }
}

/// P4.7 App 侧定时驱动（Core 内没有 Timer / sleep 循环）：
/// 每启动一个 Task，睡到 `WakeScheduler.nextFireDate(after:)`（上限 60 s；DEBUG `MANGOZ_WAKE_TICK=1` 加速），
/// 调 `tick(now:)` 后再由 `onTick` 刷新投影到 M / S。
@MainActor
final class WakeLoop {
    private var task: Task<Void, Never>?
    /// 关屏 / 应用退到后台时防 App Nap 把定时器冻住（允许系统空闲睡眠，不强行亮屏 / 阻止合盖）。
    private var activity: NSObjectProtocol?

    /// 启动：先 `reconcile` 一次合盖补账（P4 §6），再进入定时循环。
    func start(
        scheduler: WakeScheduler,
        clock: Clock,
        onTick: @escaping @MainActor () async -> Void
    ) {
        task?.cancel()
        task = nil
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "MangoZ 心跳 / 夜间整理定时"
            )
        }
        #if DEBUG
        let fast = ProcessInfo.processInfo.environment["MANGOZ_WAKE_TICK"] == "1"
        #else
        let fast = false
        #endif
        task = Task { [weak scheduler] in
            guard let scheduler else { return }
            await scheduler.reconcile(now: clock.now())
            if Task.isCancelled { return }
            await onTick()
            while !Task.isCancelled {
                let now = clock.now()
                let next = scheduler.nextFireDate(after: now)
                let delta = next?.timeIntervalSince(now) ?? 60
                let cap: TimeInterval = fast ? 1 : 60
                let floor: TimeInterval = fast ? 0.2 : 1
                let sleepSeconds = min(max(delta, floor), cap)
                try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
                if Task.isCancelled { break }
                await scheduler.tick(now: clock.now())
                if Task.isCancelled { break }
                await onTick()
            }
        }
    }

    /// 退出前取消并等当前 tick 收尾，避免关库后还有写入。
    func stop() async {
        task?.cancel()
        await task?.value
        task = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}
