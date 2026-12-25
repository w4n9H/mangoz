import AppKit
import SwiftUI
import MangoZCore

/// P8.3 工作台独立窗口（照 [WB] `docs/raw/mangoz-workbench-ui-v0.1.html`）：
/// 顶栏（工作台 + 状态摘要 + 新建任务）· 中断恢复横幅 · 左队列（筛选 / 模型徽标 / 状态胶囊）·
/// 右详情（概览 / diff 两个页签）· 底栏操作随状态变 + 合并确认条 · 空状态 · toast · 新建弹窗。
/// 只展示确定拿得到的信息：无花费 / 预算 / 日志页签 / 活动流 / 测试结果。
struct WorkbenchView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var store: WorkbenchStore

    @State private var hoveredTaskID: String?
    @State private var hoveredLineKey: String?
    @FocusState private var focusedField: NewTaskField?

    private enum NewTaskField: Hashable {
        case title, prompt
    }

    private static let sidebarWidth: CGFloat = 212

    var body: some View {
        ZStack {
            ZTheme.paper
            VStack(spacing: 0) {
                topBar
                if store.recoveryCount > 0 {
                    recoveryBanner
                }
                Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
                if store.tasks.isEmpty {
                    emptyState
                } else {
                    HStack(spacing: 0) {
                        sidebar
                            .frame(width: Self.sidebarWidth)
                        Rectangle().fill(ZTheme.lineSoft).frame(width: 1)
                        detail
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            toastOverlay
            if store.showNewTask {
                newTaskOverlay
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .background(ZTheme.paper)
        .onAppear {
            store.refreshMeta()
            store.loadDiffIfNeeded(force: true)
        }
        .onExitCommand {
            if store.showNewTask {
                store.closeNewTask()
            } else if store.commentAnchor != nil {
                store.cancelComment()
            } else if store.discardConfirmTaskID != nil {
                store.cancelDiscardConfirm()
            }
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 9) {
            Text("工")
                .font(ZTheme.mono(12, .semibold))
                .foregroundStyle(ZTheme.onGreen)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.green))
            VStack(alignment: .leading, spacing: 2) {
                Text("工作台")
                    .font(ZTheme.sans(13.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Text(summaryText)
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            let reviewCount = store.tasks.filter { $0.status == .needsReview }.count
            if reviewCount > 0 {
                WBButton(title: "合并全部（\(reviewCount)）", kind: .soft, small: true, enabled: !store.busy) {
                    store.mergeAllReviewable()
                }
                .help("依次把待确认任务合并到当前分支（--no-ff，不 push；冲突的留下不动）")
            }
            WBButton(title: "＋ 新建任务", kind: .primary) {
                store.openNewTask()
            }
            .keyboardShortcut("n", modifiers: .command)
            .help("新建任务（⌘N）")
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 11)
        .background(ZTheme.paper)
    }

    private var summaryText: String {
        let running = store.tasks.filter { $0.status == .running || $0.status == .queued }.count
        let review = store.tasks.filter { $0.status == .needsReview }.count
        let failed = store.tasks.filter { $0.status == .failed }.count
        var parts = ["\(running) 个在跑"]
        if review > 0 { parts.append("\(review) 个等你确认") }
        if failed > 0 { parts.append("\(failed) 个失败") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 中断恢复横幅

    private var recoveryBanner: some View {
        let interrupted = store.tasks.filter { $0.status == .interrupted }.count
        let queued = store.tasks.filter { $0.status == .queued }.count
        return HStack(alignment: .top, spacing: 8) {
            Text("!")
                .font(ZTheme.mono(10, .semibold))
                .foregroundStyle(ZTheme.amber)
                .frame(width: 16, height: 16)
                .background(Circle().fill(ZTheme.amber.opacity(0.16)))
            VStack(alignment: .leading, spacing: 5) {
                Text("发现 \(store.recoveryCount) 个未完成任务（\(interrupted) 已中断 · \(queued) 排队）— 重启后不会自动开跑")
                    .font(ZTheme.sans(11, .medium))
                    .foregroundStyle(Color(hex: 0x8A5527))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    WBButton(title: "全部接上", kind: .primary, small: true) {
                        store.resumeAll()
                    }
                    WBButton(title: "逐个处理", kind: .plain, small: true) {
                        store.handleOneByOne()
                    }
                    WBButton(
                        title: store.discardAllArmed ? "确认全部丢弃" : "全部丢弃",
                        kind: .danger, small: true
                    ) {
                        store.requestDiscardAll()
                    }
                    .help(store.discardAllArmed ? "再点一次确认：删除这些任务的 worktree 与分支" : "两次点击：先解锁确认，再真正丢弃")
                    if store.busy {
                        Text("处理中…")
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ZTheme.amber.opacity(0.12))
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.amber.opacity(0.22)).frame(height: 1)
        }
    }

    // MARK: - 左栏队列

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(WorkbenchStore.Filter.allCases) { item in
                    Button {
                        store.filter = item
                    } label: {
                        Text(item.title)
                            .font(ZTheme.sans(10.5, store.filter == item ? .semibold : .regular))
                            .foregroundStyle(store.filter == item ? ZTheme.green : ZTheme.muted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(store.filter == item ? ZTheme.green.opacity(0.09) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(store.filter == item ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 6)

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(store.filteredTasks, id: \.taskID) { task in
                        taskRow(task)
                    }
                    if store.filteredTasks.isEmpty {
                        Text("这个分组里没有任务")
                            .font(ZTheme.sans(10.5))
                            .foregroundStyle(ZTheme.muted)
                            .padding(.vertical, 18)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)

            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("worktree：~/.mangoz/worktrees/")
                Text("并行上限 \(store.config.concurrency) · 同仓库可并行 · 不自动 push")
            }
            .font(ZTheme.mono(8.5))
            .foregroundStyle(ZTheme.muted)
            .lineLimit(2)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(hex: 0xFBF9F3))
    }

    private func taskRow(_ task: WorkTask) -> some View {
        let selected = store.selectedTaskID == task.taskID
        let hovered = hoveredTaskID == task.taskID
        return Button {
            store.select(task.taskID)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    WBStatusPill(status: task.status)
                    WBModelBadge(modelID: task.model)
                    Spacer(minLength: 0)
                }
                Text(task.title.isEmpty ? "（无标题）" : task.title)
                    .font(ZTheme.sans(11.5, .medium))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(task.taskID) · \(repoName(task.repo)) · \(elapsedText(task))")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? ZTheme.green.opacity(0.09) : (hovered ? Color.white.opacity(0.7) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? ZTheme.green.opacity(0.38) : Color.clear, lineWidth: 1)
            )
            .overlay(alignment: .leading) {
                if selected {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(ZTheme.greenDeep)
                        .frame(width: 2.5)
                        .padding(.vertical, 7)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoveredTaskID = $0 ? task.taskID : (hoveredTaskID == task.taskID ? nil : hoveredTaskID) }
        .help(task.title)
    }

    // MARK: - 右栏详情

    @ViewBuilder
    private var detail: some View {
        if let task = store.selectedTask {
            VStack(spacing: 0) {
                detailHead(task)
                detailTabs(task)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if store.tab == .overview {
                            overviewBody(task)
                        } else {
                            diffBody(task)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 11)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .background(ZTheme.paper)
                if store.tab == .diff, let anchor = store.commentAnchor {
                    inlineCommentBar(anchor)
                }
                footer(task)
            }
        } else {
            Text("从左侧选一个任务，或点右上角「＋ 新建任务」")
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHead(_ task: WorkTask) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(task.title.isEmpty ? "（无标题）" : task.title)
                    .font(ZTheme.sans(14.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                WBFlowLayout(spacing: 5, lineSpacing: 5) {
                    metaChip("任务", task.taskID)
                    metaChip("仓库", repoName(task.repo), help: task.repo)
                    metaChip("分支", task.branch.isEmpty ? "—" : task.branch)
                    metaChip("耗时", elapsedText(task))
                    metaChip("模型", WorkTools.modelLabel(task.model))
                }
                if !task.worktree.isEmpty {
                    HStack(spacing: 4) {
                        Text("worktree")
                            .font(ZTheme.mono(8.5, .semibold))
                            .foregroundStyle(ZTheme.muted)
                        Text(task.worktree)
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.ink2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(task.worktree)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.white.opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(ZTheme.line, lineWidth: 1)
                    )
                }
            }
            Spacer(minLength: 0)
            WBStatusPill(status: task.status)
                .padding(.top, 2)
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 8)
    }

    private func metaChip(_ key: String, _ value: String, help: String? = nil) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(ZTheme.mono(8.5, .semibold))
                .foregroundStyle(ZTheme.muted)
            Text(value)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.ink2)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.white.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .help(help ?? value)
    }

    private func detailTabs(_ task: WorkTask) -> some View {
        let fileCount = store.diff?.files.count ?? 0
        return HStack(spacing: 2) {
            detailTabButton("概览", tab: .overview, count: nil)
            detailTabButton("Diff", tab: .diff, count: fileCount > 0 ? fileCount : nil)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    private func detailTabButton(_ title: String, tab: WorkbenchStore.Tab, count: Int?) -> some View {
        let active = store.tab == tab
        return Button {
            store.setTab(tab)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(ZTheme.sans(11, active ? .semibold : .regular))
                    .foregroundStyle(active ? ZTheme.green : ZTheme.muted)
                if let count {
                    Text("\(count)")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                }
            }
            .padding(.horizontal, 9)
            .padding(.top, 7)
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(active ? ZTheme.green : Color.clear)
                    .frame(height: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: - 概览

    @ViewBuilder
    private func overviewBody(_ task: WorkTask) -> some View {
        if let sandbox = store.sandbox, !sandbox.sandboxed {
            banner("!", tone: .rose, text: "未沙箱：\(sandbox.summary)")
        } else if let sandbox = store.sandbox, !sandbox.available {
            banner("×", tone: .rose, text: "沙箱不可用：\(sandbox.reason ?? "sandbox-exec 自检失败")（任务会失败为 sandbox_unavailable，不会裸跑）")
        }
        statusBanner(task)
        summaryCards(task)
        let files = store.diff?.files ?? []
        if !files.isEmpty {
            sectionTitle("改动的文件")
            VStack(spacing: 4) {
                ForEach(files, id: \.path) { file in
                    HStack(spacing: 7) {
                        Text(file.path)
                            .font(ZTheme.mono(9.5))
                            .foregroundStyle(ZTheme.ink2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.path)
                        Spacer(minLength: 0)
                        if file.binary {
                            Text("binary")
                                .font(ZTheme.mono(9))
                                .foregroundStyle(ZTheme.muted)
                        } else {
                            Text("+\(file.additions)")
                                .font(ZTheme.mono(9.5))
                                .foregroundStyle(ZTheme.green)
                            Text("−\(file.deletions)")
                                .font(ZTheme.mono(9.5))
                                .foregroundStyle(ZTheme.rose)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.6))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(ZTheme.lineSoft, lineWidth: 1)
                    )
                }
            }
        }
        sectionTitle("任务说明")
        VStack(alignment: .leading, spacing: 8) {
            Text("任务单")
                .font(ZTheme.mono(8.5, .semibold))
                .foregroundStyle(ZTheme.muted)
            Text(task.prompt.isEmpty ? "（未记录任务单）" : task.prompt)
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink2)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if !task.instructions.isEmpty {
                Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
                ForEach(Array(task.instructions.enumerated()), id: \.offset) { index, instruction in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("追加要求 \(index + 1)")
                            .font(ZTheme.mono(8.5, .semibold))
                            .foregroundStyle(ZTheme.muted)
                        Text(instruction)
                            .font(ZTheme.sans(11))
                            .foregroundStyle(ZTheme.ink2)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            if let last = task.lastResult, !last.isEmpty, task.status == .failed || task.status == .paused || task.status == .interrupted {
                Text("上次结果：\(last)")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ZTheme.lineSoft, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func statusBanner(_ task: WorkTask) -> some View {
        switch task.status {
        case .merged:
            banner("✓", tone: .green, text: mergedBannerText(task))
        case .discarded:
            banner("–", tone: .muted, text: "已丢弃；worktree 与分支已删除，任务记录保留。")
        case .archived:
            banner("·", tone: .muted, text: "已归档；任务记录保留，worktree 仍保留。")
        case .needsReview:
            if task.errorCode == "merge_conflict" {
                let conflicts = task.lastResult.map { "：\($0)" } ?? ""
                banner("!", tone: .rose, text: "合并有冲突，未执行（主分支未动）\(conflicts)。解决后可「返工」或直接丢弃。")
            } else {
                banner("!", tone: .amber, text: "改完了，等你审 diff。合并回当前分支是 --no-ff、不 push（git 有提交、账本有记录）。")
            }
        case .failed:
            banner("×", tone: .rose, text: "执行失败：\(WorkTools.errorLabel(task.errorCode ?? ""))。可「继续」接着干（新会话，附任务单 + 当前 diff 摘要），或直接丢弃。")
        case .queued:
            let running = store.tasks.filter { $0.status == .running }.count
            banner("…", tone: .muted, text: "排队中：并行槽位已满（\(running) / \(store.config.concurrency) 在跑），前面有任务结束会自动开始。")
        case .paused:
            banner("‖", tone: .muted, text: "已暂停：进程已停，worktree 与改动保留。点「继续」会在同一分支接着干（新会话，附任务单 + 当前 diff 摘要）。")
        case .interrupted:
            banner("!", tone: .amber, text: "上次退出时被中断：worktree 与改动保留。点「继续」接上（新会话，附任务单 + 当前 diff 摘要）。")
        case .running:
            banner("i", tone: .muted, text: "worker 在独立 worktree 里跑（沙箱只允许写它）；结束后状态变「待你确认」，并在这里看改动。Diff 直接由本地 git 现算。")
        }
    }

    private func mergedBannerText(_ task: WorkTask) -> String {
        var text = "已合并到当前分支（--no-ff，未 push）。worktree 与分支保留，归档后可清理。"
        if let commit = task.mergeCommit, !commit.isEmpty {
            text += " merge commit：\(commit.prefix(8))"
        }
        return text
    }

    private func summaryCards(_ task: WorkTask) -> some View {
        let summary = store.diff
        let files = summary?.files.count ?? 0
        let diffText: String
        if let summary, files > 0 {
            diffText = "+\(summary.additions) −\(summary.deletions)"
        } else if store.diffLoading {
            diffText = "生成中"
        } else {
            diffText = "—"
        }
        let fileText = files > 0 ? "\(files) 个" : (store.diffLoading ? "…" : "—")
        return HStack(spacing: 7) {
            statCard("用时", elapsedText(task), tone: .normal)
            statCard("改动文件", fileText, tone: files > 0 ? .normal : .muted)
            statCard("Diff", diffText, tone: files > 0 ? .green : .muted)
        }
    }

    private func statCard(_ key: String, _ value: String, tone: StatTone) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(key)
                .font(ZTheme.mono(8, .medium))
                .foregroundStyle(ZTheme.muted)
                .lineLimit(1)
            Text(value)
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(tone.color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(0.78))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private enum StatTone {
        case normal, green, muted
        var color: Color {
            switch self {
            case .normal: return ZTheme.ink
            case .green: return ZTheme.green
            case .muted: return ZTheme.muted
            }
        }
    }

    private enum BannerTone {
        case amber, green, rose, muted

        var foreground: Color {
            switch self {
            case .amber: return Color(hex: 0x8A5527)
            case .green: return ZTheme.greenDeep
            case .rose: return Color(hex: 0x8D4E52)
            case .muted: return ZTheme.ink2
            }
        }

        var background: Color {
            switch self {
            case .amber: return ZTheme.amber.opacity(0.13)
            case .green: return ZTheme.green.opacity(0.09)
            case .rose: return ZTheme.rose.opacity(0.12)
            case .muted: return ZTheme.muted.opacity(0.10)
            }
        }

        var border: Color {
            switch self {
            case .amber: return ZTheme.amber.opacity(0.25)
            case .green: return ZTheme.green.opacity(0.18)
            case .rose: return ZTheme.rose.opacity(0.22)
            case .muted: return ZTheme.line
            }
        }
    }

    private func banner(_ mark: String, tone: BannerTone, text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text(mark)
                .font(ZTheme.mono(9, .semibold))
                .foregroundStyle(tone.foreground)
                .frame(width: 14, alignment: .center)
                .padding(.top, 1)
            Text(text)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(tone.foreground)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tone.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tone.border, lineWidth: 1)
        )
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(9, .semibold))
            .foregroundStyle(ZTheme.muted)
            .padding(.top, 2)
    }

    // MARK: - Diff 页签

    @ViewBuilder
    private func diffBody(_ task: WorkTask) -> some View {
        if let error = store.diffError {
            banner("×", tone: .rose, text: "算 diff 失败：\(error)")
        }
        if store.diffLoading && store.diff == nil {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在算 diff…")
                    .font(ZTheme.sans(11))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        } else if let summary = store.diff, !summary.isEmpty {
            HStack(spacing: 7) {
                Text("\(summary.files.count) 个文件")
                    .foregroundStyle(ZTheme.muted)
                Text("+\(summary.additions)")
                    .foregroundStyle(ZTheme.green)
                Text("−\(summary.deletions)")
                    .foregroundStyle(ZTheme.rose)
                Spacer(minLength: 0)
                Text("基准 \(shortSHA(task.baseline)) · 未合并")
                    .foregroundStyle(ZTheme.muted)
            }
            .font(ZTheme.mono(9))
            ForEach(summary.files, id: \.path) { file in
                diffFileCard(task: task, file: file)
            }
            if task.status == .needsReview {
                banner("i", tone: .amber, text: "点任意一行可以写评论，底部「带着评论返工」会把这些评论一起发给它（新会话）。合并前先点底部「合并」。")
            }
        } else if store.diffError == nil {
            emptyDiffBox(task)
        }
    }

    private func diffFileCard(task: WorkTask, file: DiffFile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text(file.path)
                    .font(ZTheme.mono(9.5, .semibold))
                    .foregroundStyle(ZTheme.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.path)
                Spacer(minLength: 0)
                if file.binary {
                    Text("binary")
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.muted)
                } else {
                    Text("+\(file.additions)")
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.green)
                    Text("−\(file.deletions)")
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.rose)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color(hex: 0xFBF8F0))

            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)

            if file.binary {
                Text("（二进制文件，不显示逐行 diff）")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                    .padding(9)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(file.hunks.enumerated()), id: \.offset) { hunkIndex, hunk in
                        diffLineRow(
                            file: file, line: hunk.header, kind: .hunk,
                            key: "\(file.path)#h\(hunkIndex)#head"
                        )
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { lineIndex, line in
                            diffLineRow(
                                file: file, line: line, kind: diffLineKind(line),
                                key: "\(file.path)#h\(hunkIndex)#l\(lineIndex)"
                            )
                        }
                    }
                }
                .padding(.vertical, 5)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.82))
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private enum DiffLineKind {
        case add, del, hunk, context
    }

    private func diffLineKind(_ line: String) -> DiffLineKind {
        if line.hasPrefix("+") { return .add }
        if line.hasPrefix("-") { return .del }
        if line.hasPrefix("@@") { return .hunk }
        return .context
    }

    private func diffLineRow(file: DiffFile, line: String, kind: DiffLineKind, key: String) -> some View {
        let hovered = hoveredLineKey == key
        return HStack(spacing: 4) {
            Text(line.isEmpty ? " " : line)
                .font(ZTheme.mono(10))
                .foregroundStyle(lineForeground(kind))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if kind != .hunk && hovered {
                Text("评论")
                    .font(ZTheme.mono(8.5, .semibold))
                    .foregroundStyle(ZTheme.green)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(ZTheme.green.opacity(0.12))
                    )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(lineBackground(kind, hovered: hovered && kind != .hunk))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hoveredLineKey = key
            } else if hoveredLineKey == key {
                hoveredLineKey = nil
            }
        }
        .onTapGesture {
            if kind != .hunk {
                store.beginComment(path: file.path, line: line)
            }
        }
        .help(kind == .hunk ? "" : "点这一行写评论（返工时一起发给它）")
    }

    private func lineForeground(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .add: return Color(hex: 0x245748)
        case .del: return Color(hex: 0x8D4E52)
        case .hunk: return ZTheme.muted
        case .context: return ZTheme.ink2
        }
    }

    private func lineBackground(_ kind: DiffLineKind, hovered: Bool) -> Color {
        if hovered { return ZTheme.green.opacity(0.15) }
        switch kind {
        case .add: return ZTheme.green.opacity(0.075)
        case .del: return ZTheme.rose.opacity(0.085)
        case .hunk: return Color(hex: 0xF7F3EA)
        case .context: return .clear
        }
    }

    private func emptyDiffBox(_ task: WorkTask) -> some View {
        VStack(spacing: 4) {
            Text("还没有 diff")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink2)
            Text(emptyDiffReason(task))
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.35))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .foregroundStyle(ZTheme.line)
        )
    }

    private func emptyDiffReason(_ task: WorkTask) -> String {
        switch task.status {
        case .running: return "任务还在跑，改动出来后会自动出现在这里。"
        case .queued: return "排队中，轮到就开跑（worktree 已建好）。"
        case .paused: return "已暂停，目前没有文件改动。继续后可以接着改。"
        default: return "这个任务没有产出文件改动。"
        }
    }

    private func inlineCommentBar(_ anchor: WorkbenchStore.CommentAnchor) -> some View {
        let excerpt = anchor.line.count > 54 ? String(anchor.line.prefix(54)) + "…" : anchor.line
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text("评论")
                    .font(ZTheme.mono(8.5, .semibold))
                    .foregroundStyle(ZTheme.green)
                Text("\(anchor.path)「\(excerpt)」")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                TextField("对这一行想说点什么…", text: $store.commentDraft)
                    .textFieldStyle(.plain)
                    .font(ZTheme.sans(11))
                    .foregroundStyle(ZTheme.ink)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(ZTheme.line, lineWidth: 1)
                    )
                    .onSubmit { store.addComment() }
                WBButton(title: "添加", kind: .soft, small: true) { store.addComment() }
                WBButton(title: "取消", kind: .plain, small: true) { store.cancelComment() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ZTheme.green.opacity(0.05))
        .overlay(alignment: .top) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    // MARK: - 底栏

    @ViewBuilder
    private func footer(_ task: WorkTask) -> some View {
        VStack(spacing: 0) {
            if store.discardConfirmTaskID == task.taskID {
                discardConfirmBar(task)
            }
            if !store.comments.isEmpty {
                commentsRow()
            }
            footerActions(task)
            let hint = footerHint(task)
            if !hint.isEmpty {
                Text(hint)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(ZTheme.paper)
        .overlay(alignment: .top) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    private func commentsRow() -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 5) {
                Text("待返工评论")
                    .font(ZTheme.mono(8.5, .semibold))
                    .foregroundStyle(ZTheme.muted)
                ForEach(store.comments) { comment in
                    HStack(spacing: 4) {
                        Text("\(comment.path)：\(comment.note)")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.greenDeep)
                            .lineLimit(1)
                        Button {
                            store.removeComment(comment.id)
                        } label: {
                            Text("×")
                                .font(ZTheme.mono(9, .semibold))
                                .foregroundStyle(ZTheme.muted)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ZTheme.green.opacity(0.09))
                    )
                    .help(comment.note)
                }
            }
            .padding(.horizontal, 12)
        }
        .scrollIndicators(.hidden)
        .padding(.top, 7)
    }

    private func discardConfirmBar(_ task: WorkTask) -> some View {
        let tone = BannerTone.rose
        return HStack(spacing: 8) {
            Text("丢弃 \(task.taskID)？会删除 worktree 与分支（任务记录保留，不能撤销）。")
                .font(ZTheme.sans(10.5, .medium))
                .foregroundStyle(tone.foreground)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            WBButton(title: "取消", kind: .plain, small: true) { store.cancelDiscardConfirm() }
            WBButton(title: "确认丢弃", kind: .danger, small: true, enabled: !store.busy) {
                store.confirmDiscard()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tone.background)
        .overlay(alignment: .top) { Rectangle().fill(tone.border).frame(height: 1) }
    }

    @ViewBuilder
    private func footerActions(_ task: WorkTask) -> some View {
        HStack(spacing: 7) {
            switch task.status {
            case .running:
                Spacer(minLength: 0)
                WBButton(title: "停止", kind: .danger, enabled: !store.busy) { store.stopSelected() }
            case .queued:
                Spacer(minLength: 0)
                WBButton(title: "取消排队", kind: .plain, enabled: !store.busy) { store.beginDiscardConfirm() }
            case .paused, .failed, .interrupted:
                steerField("继续时补一句要求（可选）…")
                WBButton(title: "丢弃", kind: .danger, enabled: !store.busy) { store.beginDiscardConfirm() }
                WBButton(title: "继续", kind: .primary, enabled: !store.busy) { store.continueSelected() }
            case .needsReview:
                steerField("哪里要重做？补一句给它的返工要求…")
                WBButton(title: returnTitleLabel, kind: .plain, enabled: !store.busy) { store.continueSelected() }
                WBButton(title: "丢弃", kind: .danger, enabled: !store.busy) { store.beginDiscardConfirm() }
                WBButton(title: "合并", kind: .primary, enabled: !store.busy) { store.mergeSelected() }
                    .help("直接合并到当前分支（--no-ff，不 push；worktree 与分支保留，git 与账本留痕）")
            case .merged, .discarded:
                Text("任务已结束 · \(task.status == .merged ? "已合并到当前分支（未 push）" : "已丢弃")")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.muted)
                Spacer(minLength: 0)
                WBButton(title: "看 diff", kind: .plain, small: true) { store.setTab(.diff) }
                WBButton(title: "归档", kind: .plain, small: true, enabled: !store.busy) { store.archiveSelected() }
            case .archived:
                Text("任务已归档 · worktree 与分支仍保留")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.muted)
                Spacer(minLength: 0)
                WBButton(title: "看 diff", kind: .plain, small: true) { store.setTab(.diff) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var returnTitleLabel: String {
        store.comments.isEmpty ? "返工" : "带着评论返工（\(store.comments.count)）"
    }

    private func steerField(_ placeholder: String) -> some View {
        TextField(placeholder, text: $store.steerText)
            .textFieldStyle(.plain)
            .font(ZTheme.sans(11))
            .foregroundStyle(ZTheme.ink)
            .padding(.horizontal, 9)
            .frame(height: 29)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.72))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .onSubmit {
                if store.selectedCanContinue { store.continueSelected() }
            }
    }

    private func footerHint(_ task: WorkTask) -> String {
        switch task.status {
        case .running:
            return "运行在独立 worktree · 不 push · 合并由你点 · 要补要求先停止"
        case .queued:
            return "排队中 · 轮到就开跑"
        case .paused:
            return "已暂停 · worktree 与改动保留 · 继续 = 新会话附现状摘要"
        case .failed:
            return "失败不自动重试 · 继续会开新会话并附上当前 diff 摘要"
        case .interrupted:
            return "上次被中断 · worktree 与改动保留 · 继续 = 新会话附现状摘要"
        case .needsReview:
            return "合并会改动当前分支（不 push）；冲突时停下等你 · 直接点「合并」即可"
        case .merged:
            return "已合并且未 push · worktree 与分支保留"
        case .discarded:
            return "已丢弃 · worktree 与分支已删除"
        case .archived:
            return "已归档 · worktree 仍保留"
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 10) {
            Text("还没有任务")
                .font(ZTheme.serif(15, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("从对话里让\(model.selfProfile.pronoun)派一条活，或直接在这里新建任务；\n每个任务在独立 Git worktree 里跑，合并由你点、--no-ff 不 push。")
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink2)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            WBButton(title: "＋ 新建任务", kind: .primary) {
                store.openNewTask()
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Toast

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = store.toast {
            VStack {
                Spacer()
                Text(toast)
                    .font(ZTheme.sans(10.5, .medium))
                    .foregroundStyle(Color(hex: 0xF8FCFA))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(ZTheme.ink))
                    .padding(.bottom, 74)
            }
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    // MARK: - 新建任务弹窗

    private var newTaskOverlay: some View {
        ZStack {
            ZTheme.shadow.opacity(0.36)
                .contentShape(Rectangle())
                .onTapGesture { store.closeNewTask() }
            newTaskCard
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
        }
    }

    private var newTaskCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("新建任务")
                .font(ZTheme.serif(14, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("任务会在独立 Git worktree 里执行；合并回主分支由你点，--no-ff、不 push。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            fieldLabel("任务标题")
            TextField("例如：给 search 接口加指数退避，并补 2 个测试", text: $store.newTitle)
                .textFieldStyle(.plain)
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink)
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(focusedField == .title ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
                )
                .focused($focusedField, equals: .title)

            fieldLabel("任务目标")
            TextEditor(text: $store.newPrompt)
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 5)
                .padding(.vertical, 5)
                .frame(height: 76)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(focusedField == .prompt ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
                )
                .focused($focusedField, equals: .prompt)

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    fieldLabel("仓库")
                    WBCompactMenu(
                        title: repoMenuTitle,
                        width: 188,
                        options: store.repoOptions.map { path in
                            (id: path, label: URL(fileURLWithPath: path).lastPathComponent)
                        },
                        selected: store.newRepoPath
                    ) { store.newRepoPath = $0 }
                }
                VStack(alignment: .leading, spacing: 4) {
                    fieldLabel("模型（便宜档干活）")
                    modelPicker
                }
            }

            Text(newTaskHint)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(newTaskHintIsWarning ? ZTheme.rose : ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 1)

            if let error = store.newTaskError {
                Text(error)
                    .font(ZTheme.sans(10.5, .medium))
                    .foregroundStyle(ZTheme.rose)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 7) {
                Spacer(minLength: 0)
                WBButton(title: "取消", kind: .plain) { store.closeNewTask() }
                    .keyboardShortcut(.cancelAction)
                WBButton(
                    title: store.creating ? "正在创建…" : "开始任务",
                    kind: .primary,
                    enabled: !store.creating && !store.models.isEmpty
                ) {
                    store.createTask()
                }
            }
            .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: 470, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous).fill(ZTheme.paper)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .shadow(color: ZTheme.shadow.opacity(0.30), radius: 24, x: 0, y: 10)
        .onAppear {
            if store.newTitle.isEmpty { focusedField = .title }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(9, .medium))
            .foregroundStyle(ZTheme.muted)
    }

    private var repoMenuTitle: String {
        guard !store.newRepoPath.isEmpty else { return "选择仓库…" }
        return URL(fileURLWithPath: store.newRepoPath).lastPathComponent
    }

    @ViewBuilder
    private var modelPicker: some View {
        let options = store.models
        if options.isEmpty {
            Text("还没有可用模型（先在设置 → 模型与思考 → 工作台配好 key）")
                .font(ZTheme.sans(10))
                .foregroundStyle(ZTheme.rose)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 220, alignment: .leading)
        } else {
            HStack(spacing: 5) {
                ForEach(options, id: \.id) { option in
                    let selected = store.newModelID == option.id
                    Button {
                        store.newModelID = option.id
                    } label: {
                        Text(option.displayName)
                            .font(ZTheme.mono(9.5, .semibold))
                            .foregroundStyle(selected ? ZTheme.green : ZTheme.ink2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? ZTheme.green.opacity(0.11) : Color.white.opacity(0.6))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(selected ? ZTheme.green : ZTheme.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(option.displayName)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var newTaskHint: String {
        var parts: [String] = []
        if let sandbox = store.sandbox {
            if !sandbox.sandboxed || !sandbox.available {
                parts.append("沙箱：\(sandbox.summary)")
            } else {
                parts.append("沙箱：可用（只写本任务 worktree，不 push）")
            }
        } else {
            parts.append("沙箱：检测中…")
        }
        parts.append("完成 / 需要决定时通知你")
        return parts.joined(separator: " · ")
    }

    private var newTaskHintIsWarning: Bool {
        guard let sandbox = store.sandbox else { return false }
        return !sandbox.sandboxed || !sandbox.available
    }

    // MARK: - 小工具

    private func repoName(_ path: String) -> String {
        path.isEmpty ? "—" : URL(fileURLWithPath: path).lastPathComponent
    }

    private func shortSHA(_ sha: String) -> String {
        sha.isEmpty ? "—" : String(sha.prefix(8))
    }

    private func elapsedText(_ task: WorkTask) -> String {
        let seconds = task.durationSeconds
        if seconds <= 0 {
            if task.status == .running { return "进行中" }
            return "—"
        }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m \(String(format: "%02ds", secs))" }
        return "\(secs)s"
    }
}

// MARK: - 共用小组件

private enum WBButtonKind {
    case primary, plain, soft, danger, ghost
}

private struct WBButton: View {
    let title: String
    var kind: WBButtonKind = .plain
    var small: Bool = false
    var enabled: Bool = true
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button {
            if enabled { action() }
        } label: {
            Text(title)
                .font(ZTheme.sans(small ? 10.5 : 11, .semibold))
                .foregroundStyle(foreground)
                .lineLimit(1)
                .padding(.horizontal, small ? 8 : 10)
                .padding(.vertical, small ? 5 : 6)
                .background(
                    RoundedRectangle(cornerRadius: small ? 6 : 7, style: .continuous)
                        .fill(background)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: small ? 6 : 7, style: .continuous)
                        .strokeBorder(border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovered = $0 }
        .accessibilityLabel(title)
    }

    private var foreground: Color {
        switch kind {
        case .primary: return ZTheme.onGreen
        case .plain: return ZTheme.ink2
        case .soft: return ZTheme.green
        case .danger: return ZTheme.rose
        case .ghost: return ZTheme.muted
        }
    }

    private var background: Color {
        switch kind {
        case .primary: return hovered ? ZTheme.greenDeep : ZTheme.green
        case .plain: return hovered ? Color(hex: 0xFBF9F3) : ZTheme.surface
        case .soft: return ZTheme.green.opacity(hovered ? 0.15 : 0.09)
        case .danger: return ZTheme.rose.opacity(hovered ? 0.18 : 0.12)
        case .ghost: return hovered ? ZTheme.green.opacity(0.08) : .clear
        }
    }

    private var border: Color {
        switch kind {
        case .primary: return .clear
        case .plain: return hovered ? Color(hex: 0xD7CFBE) : ZTheme.line
        case .soft: return ZTheme.green.opacity(0.22)
        case .danger: return ZTheme.rose.opacity(0.25)
        case .ghost: return .clear
        }
    }
}

private struct WBStatusPill: View {
    let status: WorkTaskStatus

    var body: some View {
        HStack(spacing: 4) {
            if status == .running {
                PulseDot(color: ZTheme.green)
            } else {
                Circle().fill(foreground).frame(width: 5, height: 5)
            }
            Text(status.displayName)
                .font(ZTheme.mono(8, .medium))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(background))
    }

    private var foreground: Color {
        switch status {
        case .running: return ZTheme.green
        case .needsReview, .interrupted: return ZTheme.amber
        case .failed: return ZTheme.rose
        case .merged: return ZTheme.green
        case .paused: return Color(hex: 0x4B5B6B)
        case .queued, .discarded, .archived: return ZTheme.muted
        }
    }

    private var background: Color {
        switch status {
        case .running, .merged: return ZTheme.green.opacity(0.09)
        case .needsReview, .interrupted: return ZTheme.amber.opacity(0.13)
        case .failed: return ZTheme.rose.opacity(0.12)
        case .paused: return Color(hex: 0x4B5B6B).opacity(0.10)
        case .queued, .discarded, .archived: return ZTheme.muted.opacity(0.10)
        }
    }
}

private struct WBModelBadge: View {
    let modelID: String

    var body: some View {
        Text(WorkerModelCatalog.option(forID: modelID)?.displayName ?? (modelID.isEmpty ? "—" : modelID))
            .font(ZTheme.mono(8, .semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(background))
            .help(modelID.isEmpty ? "未记录模型" : (modelID))
    }

    private var foreground: Color {
        switch modelID {
        case "deepseek-flash": return ZTheme.green
        case "minimax-m3.1-flash": return Color(hex: 0x2A7A8C)
        case "minimax-m4": return Color(hex: 0x7A5B9A)
        default: return ZTheme.muted
        }
    }

    private var background: Color {
        switch modelID {
        case "deepseek-flash": return ZTheme.green.opacity(0.09)
        case "minimax-m3.1-flash": return Color(hex: 0x2A7A8C).opacity(0.12)
        case "minimax-m4": return Color(hex: 0x7A5B9A).opacity(0.12)
        default: return ZTheme.muted.opacity(0.10)
        }
    }
}

/// 工作台新建弹窗用的下拉（同设置层 `CompactMenu` 口径：扁平触发 + popover 选项）。
private struct WBCompactMenu: View {
    let title: String
    let width: CGFloat
    let options: [(id: String, label: String)]
    let selected: String
    let onPick: (String) -> Void

    @State private var open = false
    @State private var hovered = false

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(ZTheme.sans(11, .medium))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 6.5, weight: .semibold))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.horizontal, 8)
            .frame(width: width, height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovered || open ? ZTheme.lineSoft : ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                if options.isEmpty {
                    Text("没有可用的仓库根（先在设置 → 工作区授权根添加）")
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                } else {
                    ForEach(options, id: \.id) { option in
                        Button {
                            open = false
                            onPick(option.id)
                        } label: {
                            HStack(spacing: 6) {
                                Text(option.label)
                                    .font(ZTheme.sans(10.5, option.id == selected ? .semibold : .regular))
                                    .foregroundStyle(option.id == selected ? ZTheme.green : ZTheme.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if option.id == selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(ZTheme.green)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .frame(minWidth: max(width, 120), alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(option.id == selected ? ZTheme.green.opacity(0.10) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.label)
                    }
                }
            }
            .padding(4)
            .background(ZTheme.paper)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 元信息胶囊的自动换行布局（窄窗下不把标题顶出去）。
private struct WBFlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxWidth: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxWidth = max(maxWidth, x - spacing)
        }
        return CGSize(width: proposal.width ?? maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > bounds.width {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
