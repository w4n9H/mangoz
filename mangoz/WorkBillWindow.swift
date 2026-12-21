import AppKit
import SwiftUI

/// P3.8：「工作账单」独立弹窗控制器——单实例复用，不内嵌 M、不撑高 M；
/// 关掉只是隐藏，下次点工作行再显示并换成本回合账单。
@MainActor
final class WorkBillWindowController: NSObject, NSWindowDelegate {
    static let defaultSize = NSSize(width: 420, height: 520)
    static let minSize = NSSize(width: 360, height: 320)
    static let maxSize = NSSize(width: 560, height: 720)

    private let model: AppModel
    private var window: NSWindow?
    private var host: NSHostingView<AnyView>?
    private(set) var turn: String?

    init(model: AppModel) {
        self.model = model
    }

    var isVisible: Bool { window?.isVisible == true }

    /// 打开某回合的工作账单；`leftOf` 非空时贴在它左侧（M 面板开着时）。
    func show(turn: String, leftOf anchorFrame: NSRect? = nil) {
        if window == nil { makeWindow() }
        self.turn = turn
        updateRoot()
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if let anchorFrame {
            position(window, leftOf: anchorFrame)
        } else if window.frame.origin == .zero {
            window.center()
        }
    }

    /// 账单窗已开着且切到别的回合（运行中从 M 点另一个回合）：只换内容不重置位置。
    func retarget(turn: String) {
        guard let window, window.isVisible, self.turn != turn else { return }
        self.turn = turn
        updateRoot()
    }

    private func makeWindow() {
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "工作账单"
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.tabbingMode = .disallowed
        win.appearance = NSAppearance(named: .aqua)
        win.backgroundColor = NSColor(srgbRed: 0xFF / 255.0, green: 0xFD / 255.0, blue: 0xF9 / 255.0, alpha: 1) // ZTheme.paper 原型 --paper
        win.minSize = Self.minSize
        win.maxSize = Self.maxSize
        win.delegate = self
        win.center()
        window = win
    }

    private func updateRoot() {
        guard let window, let turn else { return }
        let root = AnyView(
            WorkBillView(turn: turn)
                .environmentObject(model)
                .environmentObject(model.liveReasoningStore)
                .id(turn)
        )
        if let host {
            host.rootView = root
        } else {
            let made = NSHostingView(rootView: root)
            window.contentView = made
            host = made
        }
    }

    private func position(_ window: NSWindow, leftOf anchor: NSRect) {
        let size = window.frame.size
        var x = anchor.minX - size.width - 12
        var y = anchor.maxY - size.height
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            x = max(visible.minX + 12, min(x, visible.maxX - size.width - 12))
            y = max(visible.minY + 12, min(y, visible.maxY - size.height - 12))
        }
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
