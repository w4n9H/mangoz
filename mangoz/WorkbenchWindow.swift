import AppKit
import SwiftUI
import MangoZCore

/// P8.3 工作台独立窗口控制器（照 [WB]）：原生 `NSWindow` + SwiftUI `WorkbenchView`，
/// 关窗只停显示（后台任务继续跑），选中任务 / 页签留在 `WorkbenchStore` 里，重开即恢复；frame 自动记忆。
///
/// **窗口尺寸**：[WB] 原型画布 ~1260 pt 宽、桌面可用区远大于实际 Mac 屏；直接照搬 800×700 在 13/14 寸屏上
/// 几乎顶满可视高度。这里设计尺寸取 720×600，再按当前屏 `visibleFrame` 夹紧（宽 ≤ 可用宽 − 160，
/// 高 ≤ 可用高 × 0.78），最小 560×440；用户手动缩放过的旧 frame 也会夹回屏内，不超出工作区。
@MainActor
final class WorkbenchWindowController: NSObject, NSWindowDelegate {
    static let designSize = NSSize(width: 720, height: 600)
    static let minDesignSize = NSSize(width: 560, height: 440)
    static let autosaveName = "MangoZWorkbenchWindow"

    /// 按当前屏可用区算适配后的默认窗口尺寸（不把原型尺寸硬套到小桌面上）。
    static func fittedSize(forVisible visible: NSSize) -> NSSize {
        let widthCap = max(440, visible.width - 160)
        let heightCap = max(380, visible.height * 0.78)
        return NSSize(
            width: min(designSize.width, min(widthCap, max(320, visible.width - 40))),
            height: min(designSize.height, min(heightCap, max(320, visible.height - 40)))
        )
    }

    static func fittedMinSize(forVisible visible: NSSize) -> NSSize {
        let fitted = fittedSize(forVisible: visible)
        return NSSize(
            width: min(minDesignSize.width, fitted.width),
            height: min(minDesignSize.height, fitted.height)
        )
    }

    private let model: AppModel
    private let store: WorkbenchStore
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
        self.store = WorkbenchStore(model: model)
        super.init()
    }

    var isVisible: Bool { window?.isVisible == true }

    /// 打开工作台；`taskID` 非空时切到该任务，`tab` 非空时切页签（「看 diff」传 `.diff`）。
    func show(taskID: String? = nil, tab: WorkbenchStore.Tab? = nil) {
        if window == nil { makeWindow() }
        store.refreshMeta()
        if let taskID {
            store.select(taskID, tab: tab ?? .overview)
        } else if let tab {
            store.setTab(tab)
        } else if store.selectedTaskID == nil, let first = store.tasks.first {
            store.select(first.taskID)
        }
        store.loadDiffIfNeeded(force: true)
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() {
        let screen = NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = Self.fittedSize(forVisible: visible.size)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "工作台"
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.tabbingMode = .disallowed
        win.isRestorable = false
        win.appearance = NSAppearance(named: .aqua)
        // ZTheme.paper #FFFDF9：与 M 面板同纸底
        win.backgroundColor = NSColor(srgbRed: 0xFF / 255.0, green: 0xFD / 255.0, blue: 0xF9 / 255.0, alpha: 1)
        win.minSize = Self.fittedMinSize(forVisible: visible.size)
        win.delegate = self
        win.contentView = NSHostingView(rootView: AnyView(
            WorkbenchView()
                .environmentObject(model)
                .environmentObject(store)
        ))
        // 记忆 frame：有旧值用旧值（夹回当前屏内）；没有就按适配尺寸居中。
        if !win.setFrameUsingName(Self.autosaveName) {
            let frame = NSRect(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            win.setFrame(frame, display: false)
        } else {
            clampToVisible(win, visible: visible)
        }
        win.setFrameAutosaveName(Self.autosaveName)
        window = win
    }

    private func clampToVisible(_ window: NSWindow, visible: NSRect) {
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.size.width = max(frame.width, window.minSize.width)
        frame.size.height = max(frame.size.height, window.minSize.height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
        frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        window.setFrame(frame, display: false)
    }
}
