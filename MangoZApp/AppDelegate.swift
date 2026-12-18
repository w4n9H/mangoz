import AppKit
import SwiftUI
import Combine
import MangoZCore
import MangoZKit

/// 菜单栏常驻：左键开 / 收 S 小窗（无边框浮窗，样式对齐原型 `.s-pop`），右键「退出」。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = AppModel()
    private var statusItem: NSStatusItem?
    private var panel: FloatingPanel?
    private var hostingView: NSHostingView<AnyView>?
    private var modelSink: AnyCancellable?
    private var lastAutoHide = Date.distantPast
    private var hidingProgrammatically = false

    /// 卡片 322 pt（设计稿固定），四周 24 pt 留给阴影（窗口透明）。
    private static let cardWidth: CGFloat = 322
    private static let shadowInset: CGFloat = 24

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.title = "Z"
            button.toolTip = "MangoZ"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        Task { await model.boot() }
        // 手测 / 截图用：`MANGOZ_SHOW_S=1` 启动后直接弹 S。
        if ProcessInfo.processInfo.environment["MANGOZ_SHOW_S"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showPanel()
            }
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu(from: sender)
        } else {
            togglePanel()
        }
    }

    private func showMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        let quit = NSMenuItem(
            title: "退出 MangoZ",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    // MARK: - S 小窗

    private func togglePanel() {
        if let panel, panel.isVisible {
            hidePanel()
            return
        }
        // 点面板外刚把它自动收掉时，同一次点击又落到状态栏图标上：不要再弹回来。
        if Date().timeIntervalSince(lastAutoHide) < 0.3 { return }
        showPanel()
    }

    private func showPanel() {
        let panel = ensurePanel()
        layout(panel)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        model.requestInputFocus()
    }

    private func hidePanel() {
        hidingProgrammatically = true
        panel?.orderOut(nil)
        hidingProgrammatically = false
    }

    private func expandM() {
        // P1.6 接 M 面板；P1.5 先收起 S。
        hidePanel()
    }

    private func ensurePanel() -> FloatingPanel {
        if let panel { return panel }
        let root = AnyView(
            SView(onExpandM: { [weak self] in self?.expandM() })
                .environmentObject(model)
        )
        let host = NSHostingView(rootView: root)
        let made = FloatingPanel(
            size: NSSize(width: Self.cardWidth + Self.shadowInset * 2, height: 160)
        )
        made.contentView = host
        made.delegate = self
        made.onCancel = { [weak self] in self?.hidePanel() }
        hostingView = host
        panel = made
        // 回复 / 状态变化会改卡片高度：贴回顶边重新量。
        modelSink = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.relayoutIfVisible() }
        }
        return made
    }

    private func relayoutIfVisible() {
        guard let panel, panel.isVisible else { return }
        layout(panel)
    }

    private func contentSize() -> NSSize {
        let fallback = NSSize(width: Self.cardWidth + Self.shadowInset * 2, height: 160)
        guard let host = hostingView else { return fallback }
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        guard fitted.width > 1, fitted.height > 1 else { return fallback }
        return NSSize(
            width: max(fitted.width, Self.cardWidth + Self.shadowInset * 2),
            height: fitted.height
        )
    }

    /// 卡片居中挂在状态栏图标下方；面板原点按「面板 = 卡片 + 24 pt 阴影留白」换算。
    private func layout(_ panel: FloatingPanel) {
        let size = contentSize()
        guard let button = statusItem?.button, let window = button.window else { return }
        let screen = window.screen ?? NSScreen.main
        let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cardWidth = size.width - Self.shadowInset * 2
        let half = cardWidth / 2
        let centerX = min(
            max(buttonRect.midX, visible.minX + Self.shadowInset + half + 8),
            visible.maxX - Self.shadowInset - half - 8
        )
        let cardTopY = buttonRect.minY - 6
        let origin = NSPoint(
            x: centerX - size.width / 2,
            y: cardTopY + Self.shadowInset - size.height
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard !hidingProgrammatically, let panel, panel.isVisible else { return }
        hidePanel()
        lastAutoHide = Date()
    }
}
