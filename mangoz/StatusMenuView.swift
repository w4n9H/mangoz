import AppKit
import SwiftUI
import MangoZCore

/// 菜单栏右键菜单（自绘面板，对齐 Buddy 的分区 + 双行任务项）：
/// 「正在运行 / 最近任务」直接读工作台 `model.workTasks`（点一条打开工作台并选中该任务），
/// 下面依次是「回到对话 / 设置… ⌘, / 工作台 / 重建投影 / 退出 MangoZ ⌘Q」。
///
/// 为什么不用系统 `NSMenu`：原生菜单没有分组标题与双行副标题，左侧还会空出一列图标槽，
/// 只有三行文字时显得空且边距不对齐；自绘一张纸感卡片（与 S / M 同一套 ZTheme）控制
/// 统一的 14 pt 左右边距、分组标题 / 正文 / 副标 / 快捷键列全部对齐。
struct StatusMenuContentView: View {
    @ObservedObject var model: AppModel
    let onNewChat: () -> Void
    let onOpenSettings: () -> Void
    let onOpenWorkbench: (String?) -> Void
    let onOpenTask: (String) -> Void
    let onRebuildProjection: () -> Void
    let onQuit: () -> Void
    let onDismiss: () -> Void

    private static let cardWidth: CGFloat = 300

    /// 正在运行 / 排队中的任务（新的在上，最多 3 条）
    private var activeTasks: [WorkTask] {
        Array(model.workTasks
            .filter { $0.status == .running || $0.status == .queued }
            .sorted(by: Self.newestFirst)
            .prefix(3))
    }

    /// 最近的非运行任务（新的在上，最多 3 条）
    private var recentTasks: [WorkTask] {
        Array(model.workTasks
            .filter { $0.status != .running && $0.status != .queued }
            .sorted(by: Self.newestFirst)
            .prefix(3))
    }

    private static func newestFirst(_ a: WorkTask, _ b: WorkTask) -> Bool {
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.taskID > b.taskID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !activeTasks.isEmpty {
                sectionHeader("正在运行")
                ForEach(activeTasks, id: \.taskID) { task in
                    taskRow(task)
                }
            }
            if !recentTasks.isEmpty {
                if !activeTasks.isEmpty { divider }
                sectionHeader("最近任务")
                ForEach(recentTasks, id: \.taskID) { task in
                    taskRow(task)
                }
            }
            if !activeTasks.isEmpty || !recentTasks.isEmpty { divider }

            actionRow("回到对话", shortcut: nil, help: "打开 M 面板并回到对话层") {
                onDismiss()
                onNewChat()
            }
            actionRow("设置…", shortcut: "⌘,", help: "打开设置层") {
                onDismiss()
                onOpenSettings()
            }
            actionRow("工作台", shortcut: nil, help: "打开工作台窗口") {
                onDismiss()
                onOpenWorkbench(nil)
            }
            actionRow("重建投影", shortcut: nil, help: "删库后按账本重放全部投影，不改账本内容") {
                onDismiss()
                onRebuildProjection()
            }
            divider
            actionRow("退出 MangoZ", shortcut: "⌘Q", help: "退出 MangoZ（写 system stop）") {
                onDismiss()
                onQuit()
            }
        }
        .padding(.vertical, 7)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(ZTheme.paper)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .shadow(color: ZTheme.shadow.opacity(0.18), radius: 14, x: 0, y: 6)
        .padding(StatusMenuMetrics.shadowInset)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var divider: some View {
        Rectangle()
            .fill(ZTheme.lineSoft)
            .frame(height: 1)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(ZTheme.sans(10.5, .medium))
            .foregroundStyle(ZTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }

    private func taskRow(_ task: WorkTask) -> some View {
        StatusMenuRow {
            onDismiss()
            onOpenTask(task.taskID)
        } content: {
            VStack(alignment: .leading, spacing: 1) {
                Text(Self.taskTitle(task))
                    .font(ZTheme.sans(12.5, .medium))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
                Text(Self.taskSubtitle(task))
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
            }
        }
        .help("在工作台打开 \(task.taskID)")
    }

    private func actionRow(
        _ title: String, shortcut: String?, help: String, action: @escaping () -> Void
    ) -> some View {
        StatusMenuRow(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(ZTheme.sans(12.5))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 24)
                if let shortcut {
                    Text(shortcut)
                        .font(ZTheme.mono(10.5))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize()
                }
            }
        }
        .help(help)
    }

    private static func taskTitle(_ task: WorkTask) -> String {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let prompt = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty {
            let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
            return firstLine.count > 26 ? String(firstLine.prefix(26)) + "…" : firstLine
        }
        return task.taskID
    }

    private static func taskSubtitle(_ task: WorkTask) -> String {
        let repoName = URL(fileURLWithPath: task.repo).lastPathComponent
        let place = repoName.isEmpty ? task.taskID : repoName
        return "\(task.status.displayName) · \(place)"
    }
}

/// 一行可点击项：统一左右 14 pt 文字边距（外层 6 + 内层 8），悬停浅绿底。
private struct StatusMenuRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? ZTheme.greenSoft : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .padding(.horizontal, 6)
    }
}

enum StatusMenuMetrics {
    /// 卡片外为画阴影预留的透明边距（面板 = 卡片 + 四边 12 pt）。
    static let shadowInset: CGFloat = 12
    /// 卡片顶边与菜单栏按钮底边的间隙（卡片紧贴状态栏下方，不额外留 4 pt 空档）。
    static let cardGap: CGFloat = 3
}

/// 右键菜单的悬浮面板控制器：定位到状态栏图标正下方（卡片左缘对齐图标左缘、紧贴菜单栏），
/// 点外面 / 点其它应用 / Esc 自动收起；再次右键图标可切换关闭。
@MainActor
final class StatusMenuController: NSObject {
    private let model: AppModel
    private let onNewChat: () -> Void
    private let onOpenSettings: () -> Void
    private let onOpenWorkbench: (String?) -> Void
    private let onOpenTask: (String) -> Void
    private let onRebuildProjection: () -> Void
    private let onQuit: () -> Void

    private var panel: FloatingPanel?
    private var host: NSHostingView<AnyView>?
    private weak var statusButton: NSStatusBarButton?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    init(
        model: AppModel,
        onNewChat: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenWorkbench: @escaping (String?) -> Void,
        onOpenTask: @escaping (String) -> Void,
        onRebuildProjection: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.model = model
        self.onNewChat = onNewChat
        self.onOpenSettings = onOpenSettings
        self.onOpenWorkbench = onOpenWorkbench
        self.onOpenTask = onOpenTask
        self.onRebuildProjection = onRebuildProjection
        self.onQuit = onQuit
        super.init()
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.hide() }
        }
    }

    deinit {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func show(from button: NSStatusBarButton) {
        statusButton = button
        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        let size = NSSize(
            width: max(fitted.width, 1),
            height: max(fitted.height, 1)
        )
        let window = button.window
        let buttonRect = window?.convertToScreen(button.convert(button.bounds, to: nil))
            ?? NSRect(x: 0, y: 0, width: 24, height: 24)
        let screen = window?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let inset = StatusMenuMetrics.shadowInset
        // 卡片左缘对齐图标左缘（面板左缘再减去阴影留白）；太靠右时向左夹回屏内。
        let maxPanelX = visible.maxX - size.width
        let panelX = min(max(buttonRect.minX - inset, visible.minX), max(visible.minX, maxPanelX))
        // 卡片顶边在图标底边下方 cardGap 处；面板顶边再加回阴影留白。
        let cardTopY = buttonRect.minY - StatusMenuMetrics.cardGap
        let origin = NSPoint(x: panelX, y: cardTopY + inset - size.height)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        installMonitors()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
        removeMonitors()
    }

    private func ensurePanel() -> FloatingPanel {
        if let panel { return panel }
        let root = AnyView(
            StatusMenuContentView(
                model: model,
                onNewChat: onNewChat,
                onOpenSettings: onOpenSettings,
                onOpenWorkbench: onOpenWorkbench,
                onOpenTask: onOpenTask,
                onRebuildProjection: onRebuildProjection,
                onQuit: onQuit,
                onDismiss: { [weak self] in self?.hide() }
            )
        )
        let made = FirstMouseHostingView(rootView: root)
        let inset = StatusMenuMetrics.shadowInset
        let panel = FloatingPanel(
            size: NSSize(width: 300 + inset * 2, height: 280 + inset * 2)
        )
        panel.contentView = made
        panel.hasShadow = false
        panel.onCancel = { [weak self] in self?.hide() }
        host = made
        self.panel = panel
        return panel
    }

    private func installMonitors() {
        removeMonitors()
        // 点面板外 / 别的窗口 / Esc：收起；点到状态栏图标本身留给 statusItemClicked 处理，
        // 否则同一次右键会先被这里收起、随后 action 又把它弹开，变成关不掉。
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.hide()
                    return nil
                }
                return event
            }
            if event.window === panel { return event }
            if let statusWindow = self.statusButton?.window, event.window === statusWindow {
                return event
            }
            self.hide()
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in self?.hide() }
        }
    }

    private func removeMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }
}
