import AppKit
import SwiftUI
import Combine
import MangoZCore

/// 三个贴边窗口的调度：S 小窗（菜单栏弹出）、M 贴边面板、右缘窄标签。
/// S 开合规则沿用 P1.5；M 的缩回（ESC / 点外面 / › / 30 s 闲置 / 钉住）按 P1 §9 与原型。
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private weak var statusButton: NSStatusBarButton?

    private var sPanel: FloatingPanel?
    private var sHost: NSHostingView<AnyView>?
    private var mPanel: FloatingPanel?
    private var mHost: NSHostingView<AnyView>?
    private var edgePanel: FloatingPanel?
    private var edgeHost: NSHostingView<AnyView>?
    /// P3.8：独立「工作账单」弹窗（单实例复用）
    private var workBill: WorkBillWindowController?
    /// P8.3：独立「工作台」窗口（单实例复用；关窗只停显示，后台任务继续）
    private var workbench: WorkbenchWindowController?

    private var modelSink: AnyCancellable?
    private var lastSAutoHide = Date.distantPast
    private var sHidingProgrammatically = false
    private var mShouldBeVisible = false
    private var mOpenGraceUntil = Date.distantPast

    private var idleWork: DispatchWorkItem?
    private var activityMonitor: Any?
    private static let idleSeconds: TimeInterval = 30

    private static let sCardWidth: CGFloat = 322
    private static let sShadowInset: CGFloat = 24
    private static let edgeCardWidth: CGFloat = 42
    private static let edgeShadowLeft: CGFloat = 24
    private static let edgeVerticalInset: CGFloat = 12

    init(model: AppModel) {
        self.model = model
    }

    /// 启动 UI 后调用：挂上状态栏按钮引用、订阅模型变化、贴出右缘窄标签。
    func install(statusButton: NSStatusBarButton) {
        self.statusButton = statusButton
        modelSink = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.relayoutSIfVisible()
            }
        }
        // P6.6：设置窗 / 叙事层的「改关系初始…」→ 打开 M 进编辑态
        model.onOpenMRequested = { [weak self] in self?.openM() }
        // P8.3：M 面板 / 审批卡「看 diff」→ 打开工作台（可带选中任务与页签）
        model.onOpenWorkbenchRequested = { [weak self] taskID, tab in
            self?.openWorkbench(taskID: taskID, tab: tab)
        }
        // 模态框（选图 / 导出）或系统提示（麦克风 / 钥匙串授权）关掉后：不要把面板留在失焦状态，接回 key
        model.onModalHoldEnded = { [weak self] in
            guard let self, self.isMOpen, let panel = self.mPanel else { return }
            self.resetIdle()
            NSApp.activate()
            if !panel.isKeyWindow { panel.makeKey() }
        }
        let panel = ensureEdgePanel()
        layoutEdge(panel)
        panel.orderFront(nil)
        // P6.6 §4.6：首启（没有 onboarding 的干净账本）自动打开 M 显示引导
        if model.onboardingNeeded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.model.onboardingNeeded, !self.isMOpen else { return }
                self.openM()
            }
        }
    }

    var isSOpen: Bool { sPanel?.isVisible == true }
    var isMOpen: Bool { mPanel?.isVisible == true && mShouldBeVisible }

    private var screenForPanels: NSScreen? {
        statusButton?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: - 菜单栏按钮 / 热键

    /// P7.1：设置并入 M 第二层（与叙事层同级）；⌘, / 右键「设置…」/ S 状态行 / 状态页统一走这里。
    /// 首启引导 / 编辑期只开 M（引导优先，不叠设置层）；否则开 M 并进设置层对应分类。
    func openSettings(tab: SettingsTab = .general) {
        if model.onboardingNeeded || model.showOnboarding {
            openM()
            return
        }
        openM()
        model.openSettingsLayer(tab: tab)
    }

    /// P3.8：点 M 里的工作行 → 打开独立「工作账单」窗（M 开着时贴 M 左侧，不撑高 M）。
    func openWorkBill(turn: String) {
        if workBill == nil { workBill = WorkBillWindowController(model: model) }
        let anchor: NSRect? = mPanel?.isVisible == true ? mPanel?.frame : nil
        workBill?.show(turn: turn, leftOf: anchor)
    }

    /// P8.3：打开工作台窗口；`taskID` 非空选中该任务，`tab` 为 `overview` / `diff`。
    func openWorkbench(taskID: String? = nil, tab: String? = nil) {
        if workbench == nil { workbench = WorkbenchWindowController(model: model) }
        let mapped = tab.flatMap { WorkbenchStore.Tab(rawValue: $0) }
        workbench?.show(taskID: taskID, tab: mapped)
    }

    func toggleFromHotKey() {
        if isMOpen {
            closeM(force: true)
        } else if isSOpen {
            hideS()
        } else {
            showS()
        }
    }

    // MARK: - S 小窗（P1.5）

    func toggleS() {
        if isSOpen {
            hideS()
            return
        }
        // 点外面刚把 S 自动收掉时，同一次点击又落到状态栏图标上：不要再弹回来。
        if Date().timeIntervalSince(lastSAutoHide) < 0.3 { return }
        showS()
    }

    func showS() {
        let panel = ensureSPanel()
        layoutS(panel)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        model.requestInputFocus()
    }

    func hideS() {
        sHidingProgrammatically = true
        sPanel?.orderOut(nil)
        sHidingProgrammatically = false
    }

    private func ensureSPanel() -> FloatingPanel {
        if let sPanel { return sPanel }
        let root = AnyView(
            SView(
                onExpandM: { [weak self] in self?.openM() },
                onOpenSettings: { [weak self] in self?.openSettings() },
                onReviewPending: { [weak self] in
                    guard let self else { return }
                    if let id = self.model.pendingSummary?.earliestID {
                        self.openM(focusCardID: id)
                    } else {
                        self.openM()
                    }
                }
            )
            .environmentObject(model)
        )
        let host = FirstMouseHostingView(rootView: root)
        let made = FloatingPanel(
            size: NSSize(width: Self.sCardWidth + Self.sShadowInset * 2, height: 160)
        )
        made.contentView = host
        made.delegate = self
        made.onCancel = { [weak self] in self?.hideS() }
        sHost = host
        sPanel = made
        return made
    }

    private func relayoutSIfVisible() {
        guard let sPanel, sPanel.isVisible else { return }
        layoutS(sPanel)
    }

    private func contentSizeS() -> NSSize {
        let fallback = NSSize(width: Self.sCardWidth + Self.sShadowInset * 2, height: 160)
        guard let host = sHost else { return fallback }
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        guard fitted.width > 1, fitted.height > 1 else { return fallback }
        return NSSize(
            width: max(fitted.width, Self.sCardWidth + Self.sShadowInset * 2),
            height: fitted.height
        )
    }

    /// 卡片居中挂在状态栏图标下方；面板原点按「面板 = 卡片 + 24 pt 阴影留白」换算。
    private func layoutS(_ panel: FloatingPanel) {
        let size = contentSizeS()
        guard let button = statusButton, let window = button.window else { return }
        let screen = window.screen ?? NSScreen.main
        let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cardWidth = size.width - Self.sShadowInset * 2
        let half = cardWidth / 2
        let centerX = min(
            max(buttonRect.midX, visible.minX + Self.sShadowInset + half + 8),
            visible.maxX - Self.sShadowInset - half - 8
        )
        let cardTopY = buttonRect.minY - 6
        let origin = NSPoint(
            x: centerX - size.width / 2,
            y: cardTopY + Self.sShadowInset - size.height
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    // MARK: - M 贴边面板（P1.6）

    func openM(focusCardID: String? = nil) {
        let panel = ensureMPanel()
        hideS()
        let screen = screenForPanels
        let target = openFrameM(for: screen)
        mShouldBeVisible = true
        hideEdgeHandle()
        NSApp.activate()
        if !panel.isVisible {
            panel.setFrame(closedFrameM(for: screen), display: false)
            panel.makeKeyAndOrderFront(nil)
            animateMFrame(panel, to: target, duration: 0.34, timing: .easeOut)
            // P5.7：面板缩回 / 重开回到对话层（不记叙事层状态）
            model.resetNarrativeState()
        } else {
            animateMFrame(panel, to: target, duration: 0.34, timing: .easeOut)
            panel.makeKey()
        }
        if let focusCardID {
            // S「去看」：滚到最早到期的卡（不抢输入焦点，免得被滚回底部）
            model.requestCardScroll(to: focusCardID)
        } else {
            model.clearCardFocus()
            // 面板刚 makeKey 就同步设第一响应者（不靠 SwiftUI onChange 再绕一圈），开面板马上打字不丢第一下
            model.composerBridge.focus()
            model.requestInputFocus()
        }
        installActivityMonitor()
        resetIdle()
        // 激活是异步的：刚 makeKey 时若另一个 App 还占着前台，可能立刻 resignKey。
        // 开窗后这一小段宽限里不自动缩回，并再补一次激活 / makeKey。
        mOpenGraceUntil = Date().addingTimeInterval(0.45)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self, weak panel] in
            guard let self, let panel, self.mShouldBeVisible else { return }
            NSApp.activate()
            if !panel.isKeyWindow { panel.makeKey() }
            self.model.composerBridge.applyFocusIfPossible()
        }
    }

    /// 缩回。`force == false` 时钉住状态会忽略（点外面 / ESC / 30 s 闲置）；右上 › 走 force。
    func closeM(force: Bool = false) {
        guard isMOpen else { return }
        if model.pinned && !force { return }
        mShouldBeVisible = false
        model.pinned = false
        model.resetNarrativeState()
        removeIdleAndMonitor()
        guard let panel = mPanel else { return }
        let target = closedFrameM(for: panel.screen ?? screenForPanels)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self, weak panel] in
            DispatchQueue.main.async {
                guard let self, let panel else { return }
                if !self.mShouldBeVisible {
                    panel.orderOut(nil)
                    if self.mPanel?.isVisible == false {
                        self.showEdgeHandle()
                    }
                }
            }
        })
    }

    private func togglePin() {
        model.pinned.toggle()
        if model.pinned {
            idleWork?.cancel()
            idleWork = nil
        } else {
            resetIdle()
        }
    }

    private func showEdgeHandle() {
        let panel = ensureEdgePanel()
        layoutEdge(panel)
        panel.orderFront(nil)
    }

    private func hideEdgeHandle() {
        edgePanel?.orderOut(nil)
    }

    private func ensureEdgePanel() -> FloatingPanel {
        if let edgePanel { return edgePanel }
        let root = AnyView(
            EdgeHandleView(onOpen: { [weak self] in
                guard let self else { return }
                if let id = self.model.pendingSummary?.earliestID {
                    self.openM(focusCardID: id)
                } else {
                    self.openM()
                }
            })
            .environmentObject(model)
                .padding(.leading, Self.edgeShadowLeft)
                .padding(.vertical, Self.edgeVerticalInset)
        )
        let host = FirstMouseHostingView(rootView: root)
        let panel = FloatingPanel(
            size: NSSize(width: Self.edgeCardWidth + Self.edgeShadowLeft, height: 132)
        )
        panel.contentView = host
        edgeHost = host
        edgePanel = panel
        return panel
    }

    private func layoutEdge(_ panel: FloatingPanel) {
        let fallback = NSSize(width: Self.edgeCardWidth + Self.edgeShadowLeft, height: 132)
        var size = fallback
        if let host = edgeHost {
            host.layoutSubtreeIfNeeded()
            let fitted = host.fittingSize
            if fitted.width > 1, fitted.height > 1 { size = fitted }
        }
        guard let screen = screenForPanels else { return }
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: screen.frame.maxX - size.width,
            y: visible.midY - size.height / 2
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func ensureMPanel() -> FloatingPanel {
        if let mPanel { return mPanel }
        let root = AnyView(
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Color.clear.frame(width: ZLayout.mPanelShadowLeft)
                    MView(
                        onCollapse: { [weak self] in self?.closeM(force: true) },
                        onPinToggle: { [weak self] in self?.togglePin() },
                        onOpenWorkBill: { [weak self] turn in self?.openWorkBill(turn: turn) }
                    )
                    .environmentObject(self.model)
                    .frame(
                        width: ZLayout.mPanelWidth,
                        height: geo.size.height - ZLayout.mPanelShadowVertical * 2
                    )
                }
                .padding(.vertical, ZLayout.mPanelShadowVertical)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topTrailing)
            }
        )
        let host = FirstMouseHostingView(rootView: root)
        let panel = FloatingPanel(
            size: NSSize(
                width: ZLayout.mPanelWidth + ZLayout.mPanelShadowLeft,
                height: ZLayout.mPanelMaxHeight + ZLayout.mPanelShadowVertical * 2
            )
        )
        panel.contentView = host
        panel.delegate = self
        panel.onCancel = { [weak self] in
            guard let self else { return }
            // P6.6：编辑态 Esc 取消编辑（不收起面板，回原界面）；引导态 Esc 不跳过整段
            if self.model.onboardingEditing {
                self.model.cancelOnboardingEditing()
            } else if self.model.onboardingNeeded {
                return
            } else if self.model.narrativeOpen {
                // P5.7：叙事层里 ESC 先回对话层（不收起面板）；对话层里照旧缩回
                self.model.closeNarrative()
                self.model.requestInputFocus()
            } else if self.model.settingsOpen {
                // P7.1：设置层里 ESC 先回对话层（不收起面板）
                self.model.closeSecondLayer()
            } else {
                self.closeM()
            }
        }
        mHost = host
        mPanel = panel
        return panel
    }

    /// 贴右缘的浮层面板：宽 380 pt，高 520–700 pt（上限 700 / 约 66% 可视高），垂直居中。
    private func openFrameM(for screen: NSScreen?) -> NSRect {
        let scr = screen ?? NSScreen.main
        let visible = scr?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let right = scr?.frame.maxX ?? visible.maxX
        let width = ZLayout.mPanelWidth + ZLayout.mPanelShadowLeft
        let cardHeight = min(
            ZLayout.mPanelMaxHeight,
            max(ZLayout.mPanelMinHeight, visible.height * 0.66)
        )
        let height = cardHeight + ZLayout.mPanelShadowVertical * 2
        return NSRect(
            x: right - width,
            y: visible.midY - height / 2,
            width: width,
            height: height
        )
    }

    private func closedFrameM(for screen: NSScreen?) -> NSRect {
        let open = openFrameM(for: screen)
        return NSRect(x: open.maxX + 12, y: open.minY, width: open.width, height: open.height)
    }

    private func animateMFrame(
        _ panel: FloatingPanel,
        to frame: NSRect,
        duration: TimeInterval,
        timing: CAMediaTimingFunctionName
    ) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: timing)
            panel.animator().setFrame(frame, display: true)
        }
    }

    // MARK: - 30 秒闲置

    private func resetIdle() {
        idleWork?.cancel()
        idleWork = nil
        guard isMOpen, !model.pinned, !model.showOnboarding else { return }
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.isMOpen, !self.model.pinned else { return }
                // 模态框开着期间用户可能在文件面板里挑图：不计闲置，重新计时
                if self.model.isModalHoldActive || NSApp.modalWindow != nil {
                    self.resetIdle()
                    return
                }
                self.closeM()
            }
        }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleSeconds, execute: work)
    }

    private func installActivityMonitor() {
        guard activityMonitor == nil else { return }
        activityMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
        ) { [weak self] event in
            if let self, self.isMOpen {
                self.resetIdle()
            }
            return event
        }
    }

    private func removeIdleAndMonitor() {
        idleWork?.cancel()
        idleWork = nil
        if let monitor = activityMonitor {
            NSEvent.removeMonitor(monitor)
            activityMonitor = nil
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === sPanel {
            guard !sHidingProgrammatically, isSOpen else { return }
            hideS()
            lastSAutoHide = Date()
        } else if window === mPanel {
            guard isMOpen, !model.pinned, !model.showOnboarding else { return }
            if Date() < mOpenGraceUntil { return }
            // 自己弹的模态框 / 系统授权提示抢走 key 不算「点外面」：否则点图片 / 麦克风的瞬间面板就缩回，
            // 看起来像「按钮点不了」（且选完图 / 授完权结果也看不见）
            if model.isModalHoldActive || NSApp.modalWindow != nil { return }
            closeM()
        }
    }
}
