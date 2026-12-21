import AppKit
import SwiftUI

/// 设置窗控制器：独立标准窗（titled / closable / 透明标题栏），复用同一个实例。
@MainActor
final class SettingsController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show() {
        if window == nil { makeWindow() }
        guard let window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        model.requestSettingsFocus()
        model.refreshKeyPresence()
    }

    private func makeWindow() {
        let root = AnyView(SettingsView().environmentObject(model))
        let host = NSHostingView(rootView: root)
        // P3.7：内容高随区块 / 工作区行数（约 600–760）；不截断
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        let width = max(460, fitted.width)
        let height = min(max(fitted.height, 600), 760)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: width, height: height)),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "设置"
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.tabbingMode = .disallowed
        win.appearance = NSAppearance(named: .aqua)
        win.backgroundColor = NSColor(srgbRed: 0xFF / 255.0, green: 0xFD / 255.0, blue: 0xF9 / 255.0, alpha: 1) // ZTheme.paper 原型 --paper
        win.contentView = host
        win.delegate = self
        win.center()
        window = win
    }
}
