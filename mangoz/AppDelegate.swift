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

    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var shutdownStarted = false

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
            button.title = "Z"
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
        registerHotKey()

        // 手测 / 截图用：`MANGOZ_SHOW_S=1` 弹 S，`MANGOZ_SHOW_M=1` 展开 M。
        let env = ProcessInfo.processInfo.environment
        #if DEBUG
        // P5.8 / P7.7：`MANGOZ_SHOW_NARRATIVE=1` 启动直开叙事层；`MANGOZ_NARRATIVE_TAB=today|commitments|people|states|user_model|episodes|procedures|work|scorecard` 落某页
        if env["MANGOZ_SHOW_NARRATIVE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                self.panels?.openM()
                self.model.openNarrative()
                if let raw = env["MANGOZ_NARRATIVE_TAB"],
                   let tab = NarrativeTab(rawValue: raw) {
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
            // P7.1：设置层（M 第二层）；`MANGOZ_SETTINGS_TAB=model|workspace|narrative|growth|connectors|eval` 落某分类
            let tab = SettingsTab(rawValue: env["MANGOZ_SETTINGS_TAB"] ?? "") ?? .model
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.panels?.openSettings(tab: tab)
            }
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu(from: sender)
        } else {
            panels?.toggleS()
        }
    }

    @objc private func openSettingsClicked() {
        panels?.openSettings()
    }

    @objc private func rebuildProjectionClicked() {
        Task { @MainActor in await model.rebuildProjection() }
    }

    private func showMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(openSettingsClicked),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)
        let rebuildItem = NSMenuItem(
            title: "重建投影",
            action: #selector(rebuildProjectionClicked),
            keyEquivalent: ""
        )
        rebuildItem.target = self
        menu.addItem(rebuildItem)
        menu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(
            title: "退出 MangoZ",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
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
