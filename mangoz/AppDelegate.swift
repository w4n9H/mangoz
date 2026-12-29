import AppKit
import SwiftUI
import Carbon
import MangoZCore

/// 菜单栏常驻。启动流程（P1 §6）：抢 `.lock` → 修尾 → 取号 → 开库追平 → 起 UI；
/// 抢不到锁就激活已有实例并退出（不写账）。退出时追加 `system(stop)`。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private var panels: PanelController?
    private var statusItem: NSStatusItem?
    /// 右键菜单（自绘卡片，分区 + 任务双行，替代原生 NSMenu；见 StatusMenuView.swift）
    private var statusMenu: StatusMenuController?

    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var shutdownStarted = false
    /// P8.2 退出确认（Q9）：本次退出流程里用户已确认「立即中断并退出」；调试钩子不绕过确认。
    private var quitConfirmedWork = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive(_:)),
            name: NSApplication.didBecomeActiveNotification, object: nil
        )
        Task { await start() }
    }

    /// 系统睡眠 / 合盖醒来：不等下一轮定时，立刻补账（漏掉的夜间整理、到期承诺）。
    @objc private func workspaceDidWake(_ notification: Notification) {
        Task { @MainActor in await model.reconcileAfterWake() }
    }

    /// 应用回到前台（关屏后回来点开等）：同样立刻补一次。
    @objc private func appDidBecomeActive(_ notification: Notification) {
        Task { @MainActor in await model.reconcileAfterWake() }
    }

    private func start() async {
        let outcome = await model.boot()
        switch outcome {
        case .alreadyRunning:
            activateExistingInstance()
            NSApp.terminate(nil)
        case .personaInvalid(let reason):
            presentPersonaFailure(reason)
        case .ready, .failed:
            installUI()
        }
    }

    /// 人格文件校验失败：说清对不上的文件 / 原因，不抢锁、不写账、不建库（P2 §8.6）。
    private func presentPersonaFailure(_ reason: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "MangoZ 没有启动"
        alert.informativeText = "人格文件校验失败：\(reason)\n\n账本未被改动。请恢复或重新安装应用后再打开。"
        alert.addButton(withTitle: "好")
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func installUI() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.title = ""
            button.image = MenuBarGlyph.templateImage()
            button.imagePosition = .imageOnly
            button.toolTip = "MangoZ"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        let controller = PanelController(model: model)
        panels = controller
        if let button = item.button {
            controller.install(statusButton: button)
        }
        statusMenu = StatusMenuController(
            model: model,
            onNewChat: { [weak self] in
                guard let self else { return }
                self.panels?.openM()
                self.model.closeSecondLayer()
            },
            onOpenSettings: { [weak self] in self?.panels?.openSettings() },
            onOpenWorkbench: { [weak self] taskID in self?.panels?.openWorkbench(taskID: taskID) },
            onOpenTask: { [weak self] taskID in self?.panels?.openWorkbench(taskID: taskID) },
            onRebuildProjection: { [weak self] in
                Task { @MainActor in await self?.model.rebuildProjection() }
            },
            onQuit: { NSApp.terminate(nil) }
        )
        registerHotKey()

        // 手测 / 截图用：`MANGOZ_SHOW_S=1` 弹 S，`MANGOZ_SHOW_M=1` 展开 M。
        let env = ProcessInfo.processInfo.environment
        #if DEBUG
        // P10.2：`MANGOZ_SHOW_NARRATIVE=1` 启动直开叙事层；`MANGOZ_NARRATIVE_TAB=today|commitments|user_model|self_notes` 落某页
        // 旧值兼容：people / procedures → user_model；episodes / states / work / scorecard → today
        if env["MANGOZ_SHOW_NARRATIVE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                self.panels?.openM()
                self.model.openNarrative()
                if let raw = env["MANGOZ_NARRATIVE_TAB"],
                   let tab = NarrativeTab.fromDebugRaw(raw) {
                    self.model.setNarrativeTab(tab)
                }
            }
            return
        }
        #endif
        if env["MANGOZ_SHOW_S"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.panels?.showS()
            }
        } else if env["MANGOZ_SHOW_M"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.panels?.openM()
            }
        } else if env["MANGOZ_SHOW_SETTINGS"] == "1" {
            // P10.2：设置层（M 第二层）；`MANGOZ_SETTINGS_TAB=general|model|narrative|connectors|eval` 落某分类
            // （旧值 workspace→general、growth→narrative 兼容映射；Release 下 eval 落 general）
            let rawTab = env["MANGOZ_SETTINGS_TAB"] ?? ""
            let mappedTab: String
            switch rawTab {
            case "workspace": mappedTab = "general"
            case "growth": mappedTab = "narrative"
            default: mappedTab = rawTab
            }
            var tab = SettingsTab(rawValue: mappedTab) ?? .general
            #if !DEBUG
            if tab == .eval { tab = .general }
            #endif
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.panels?.openSettings(tab: tab)
            }
        }
        #if DEBUG
        // P8.3：`MANGOZ_WORKBENCH=1` 启动直开工作台；`MANGOZ_OPEN_TASK=wt_xxxx` 自动选中；
        // `MANGOZ_WORKBENCH_TAB=overview|diff` 落页签。
        if env["MANGOZ_WORKBENCH"] == "1" {
            let taskID = env["MANGOZ_OPEN_TASK"]
            let tab = env["MANGOZ_WORKBENCH_TAB"]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.panels?.openWorkbench(taskID: taskID, tab: tab)
            }
        }
        #endif
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            if statusMenu?.isVisible == true {
                statusMenu?.hide()
            } else {
                // 右键菜单与 S 小窗同挂在图标下方，开菜单时先收起 S（免得叠在一起）
                panels?.hideS()
                statusMenu?.show(from: sender)
            }
        } else {
            panels?.toggleS()
        }
    }

    private func activateExistingInstance() {
        let bundleID = Bundle.main.bundleIdentifier ?? "moofs.mangoz"
        let current = ProcessInfo.processInfo.processIdentifier
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != current }) else { return }
        other.activate(options: [])
    }

    // MARK: - 热键 ⌥Space（Carbon RegisterEventHotKey，无需辅助功能权限）

    private func registerHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    delegate.panels?.toggleFromHotKey()
                }
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &hotKeyHandler
        )
        let id = EventHotKeyID(signature: OSType(0x4D4E5A31), id: 1)
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            id,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    // MARK: - 退出

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shutdownStarted || !model.hasOpenSession { return .terminateNow }
        // P8.2（Q9）：还有 worker 在跑 → 先弹确认框；选「取消」留在前台继续跑，选「立即中断并退出」才取消并退出。
        // 仅 queued / 无运行中任务不弹框（queued 重启后也不自动起）。
        let running = model.runningWorkCount
        if running > 0, !quitConfirmedWork {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "还有 \(running) 个任务正在运行"
            alert.informativeText = "退出会立即中断这些任务，已改的文件和 worktree 会保留，下次打开可以接上。"
            alert.addButton(withTitle: "取消")
            let quitButton = alert.addButton(withTitle: "立即中断并退出")
            quitButton.hasDestructiveAction = true
            guard alert.runModal() != .alertFirstButtonReturn else {
                return .terminateCancel
            }
            quitConfirmedWork = true
        }
        shutdownStarted = true
        Task { @MainActor in
            await model.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let hotKeyHandler {
            RemoveEventHandler(hotKeyHandler)
            self.hotKeyHandler = nil
        }
    }
}



/// 菜单栏模板图标（18 pt，单色随系统明暗自动反色）：黑色圆角方块里镂空白色芒果 + 叶片（学 Buddy 的方形底标）。
/// 用矢量 `NSBezierPath` 直接画（不落位图 / 不改资源），Retina 与各缩放都清晰。
private enum MenuBarGlyph {
    private static let side: CGFloat = 18

    /// 果身（与 `icon_work/draw_icon.py` 同一组贝塞尔：右上肩宽、向左下收成软尖）
    private static let fruit: [[CGPoint]] = [
        [CGPoint(x: 0.44, y: 0.06), CGPoint(x: 0.80, y: 0.02), CGPoint(x: 1.02, y: 0.24), CGPoint(x: 1.00, y: 0.50)],
        [CGPoint(x: 1.00, y: 0.50), CGPoint(x: 0.98, y: 0.78), CGPoint(x: 0.78, y: 1.00), CGPoint(x: 0.50, y: 1.00)],
        [CGPoint(x: 0.50, y: 1.00), CGPoint(x: 0.32, y: 1.02), CGPoint(x: 0.10, y: 0.96), CGPoint(x: 0.03, y: 0.82)],
        [CGPoint(x: 0.03, y: 0.82), CGPoint(x: 0.01, y: 0.64), CGPoint(x: 0.13, y: 0.36), CGPoint(x: 0.24, y: 0.17)],
        [CGPoint(x: 0.24, y: 0.17), CGPoint(x: 0.30, y: 0.07), CGPoint(x: 0.36, y: 0.02), CGPoint(x: 0.44, y: 0.06)],
    ]

    /// 叶片：中间饱满的杏仁形
    private static let leaf: [[CGPoint]] = [
        [CGPoint(x: 0.00, y: 0.52), CGPoint(x: 0.20, y: 0.04), CGPoint(x: 0.62, y: -0.06), CGPoint(x: 1.00, y: 0.06)],
        [CGPoint(x: 1.00, y: 0.06), CGPoint(x: 0.74, y: 0.58), CGPoint(x: 0.34, y: 0.80), CGPoint(x: 0.00, y: 0.52)],
    ]

    static func templateImage() -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // 底：圆角方块（浅色栏显示黑块，深色栏由模板自动反白）
            NSColor.black.setFill()
            NSBezierPath(
                roundedRect: NSRect(x: 0.65, y: 0.65, width: 16.7, height: 16.7),
                xRadius: 4.5, yRadius: 4.5
            ).fill()

            // 方块里镂空芒果 + 叶片（透明挖空 → 模板反色后呈现白色芒果）
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            NSColor.black.setFill()
            shape(fruit, box: CGRect(x: 3.49, y: 4.25, width: 10.69, height: 11.77), rotation: -6).fill()
            shape(leaf, box: CGRect(x: 9.0, y: 1.63, width: 7.56, height: 3.48), rotation: -10).fill()
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func shape(_ segments: [[CGPoint]], box: CGRect, rotation: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        for (index, seg) in segments.enumerated() {
            let p0 = point(seg[0], in: box, rotation: rotation)
            let p1 = point(seg[1], in: box, rotation: rotation)
            let p2 = point(seg[2], in: box, rotation: rotation)
            let p3 = point(seg[3], in: box, rotation: rotation)
            if index == 0 { path.move(to: p0) }
            path.curve(to: p3, controlPoint1: p1, controlPoint2: p2)
        }
        path.close()
        return path
    }

    /// 设计坐标（左上原点，y 向下）→ AppKit 坐标（左下原点）。
    private static func point(_ p: CGPoint, in box: CGRect, rotation: CGFloat) -> CGPoint {
        var x = box.minX + p.x * box.width
        var y = box.minY + p.y * box.height
        if rotation != 0 {
            let cx = box.midX, cy = box.midY
            let rad = rotation * .pi / 180
            let dx = x - cx, dy = y - cy
            x = cx + dx * cos(rad) - dy * sin(rad)
            y = cy + dx * sin(rad) + dy * cos(rad)
        }
        return CGPoint(x: x, y: side - y)
    }
}
