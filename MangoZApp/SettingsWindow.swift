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
        let size = NSSize(width: 380, height: 176)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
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
        win.backgroundColor = NSColor(srgbRed: 1.0, green: 0.992, blue: 0.976, alpha: 1)
        win.contentView = host
        win.delegate = self
        win.center()
        window = win
    }
}
