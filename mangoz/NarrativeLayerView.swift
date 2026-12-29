import SwiftUI
import AppKit
import MangoZCore

/// P10.2 叙事层（M 的第二层，不新开窗）：头部「她记得的你」+ 硬性页签
/// （今天 / 承诺 / 用户模型 / 自记）；关系与情景记忆、习惯（2026-12-29 并入）在用户模型页内分段。
/// 只读为主：只有承诺操作 / 事实菜单 / 自唤醒取消 / 设置开关 / 命令行才让账本多行。
enum UserModelSegment: String, CaseIterable, Hashable {
    case aboutYou
    case people
    case episodes
    case procedures

    var title: String {
        switch self {
        case .aboutYou: return "关于你"
        case .people: return "你认识的人"
        case .episodes: return "情景记忆"
        case .procedures: return "习惯"
        }
    }
}

struct NarrativeLayerView: View {
    @EnvironmentObject private var model: AppModel

    @State private var expandedGroups: Set<String> = []
    @State private var rawSeq: Int64?
    @State private var selectedPersonID: String?
    /// 情景记忆段：当前展开正文的那条
    @State private var expandedEpisodeID: String?
    @State private var manageMode = false
    @State private var selectedCommitments: Set<String> = []
    @State private var rescheduleID: String?
    @State private var rescheduleText = ""
    @State private var correctFactID: String?
    @State private var correctText = ""
    /// 习惯段：正在改的那条（点「修改」进入内联编辑；三份草稿）
    @State private var editingProcedureID: String?
    @State private var procedureNameDraft = ""
    @State private var procedureWhenDraft = ""
    @State private var procedureStepsDraft = ""
    @State private var confirmDialog: ZConfirmDialog?
    /// 「今天」默认只看最近 1 小时；点「更早 1 小时」递增
    @State private var todayWindowHours = 1
    /// 用户模型页：页内两段（关于你 / 你认识的人）
    @State private var userModelSegment: UserModelSegment = .aboutYou
    /// 关系初始明细默认收起
    @State private var onboardingDetailExpanded = false
    /// 「她问过你的」默认收起
    @State private var questionsExpanded = false
    /// 「修订历史」外层折叠（默认收起）与内层「展开全部」（默认最近 3 条）
    @State private var revisionHistoryOpen = false
    @State private var revisionHistoryExpanded = false
    /// 「已隐藏的人 / 宠物」折叠
    @State private var hiddenPeopleExpanded = false
    private static let revisionHistoryCollapsedCount = 3

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            if let notice = model.narrativeNotice {
                noticeBar(notice)
            }
            Group {
                switch model.narrativeTab {
                case .today: todaySection
                case .commitments: commitmentsSection
                case .userModel: userModelSection
                case .selfNotes: selfNotesSection
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .background(ZTheme.paper)
        .overlay {
            if let dialog = confirmDialog {
                ZConfirmOverlay(dialog: dialog, onCancel: { confirmDialog = nil })
            }
        }
    }

    // MARK: - 头部（对齐 raw 原型）

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                model.closeNarrative()
                model.requestInputFocus()
            } label: {
                ZIcon(kind: .chevronLeft, size: 14)
                    .foregroundStyle(ZTheme.ink2)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("返回对话层")
            .accessibilityLabel("返回对话层")

            Text("\(model.selfProfile.pronoun)记得的你")
                .font(ZTheme.serif(15, .semibold))
                .foregroundStyle(ZTheme.ink)
            Spacer(minLength: 0)
            if model.exportingArchive {
                Text("导出中…")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            }
            Button {
                exportFromHeader()
            } label: {
                ZIcon(kind: .export, size: 15)
                    .foregroundStyle(model.exportingArchive ? ZTheme.muted : ZTheme.green)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.exportingArchive)
            .help("带走：导出包（.mangozpack）")
            .accessibilityLabel("导出包")
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func exportFromHeader() {
        ExportPanel.chooseDestination(model: model) { url in
            Task { @MainActor in
                model.showNarrativeNotice(nil)
                let error = await model.exportArchive(to: url, includeBlobs: false)
                if let error { model.showNarrativeNotice(error) }
            }
        }
    }

    // MARK: - 页签条（P7.1：共用 LayerTabBar；高频前四 + 溢出三角滑动）

    private var tabBar: some View {
        LayerTabBar(
            tabs: NarrativeTab.visible(stage: model.dogfoodStage),
            title: { $0.title },
            selected: model.narrativeTab,
            coordinateSpaceName: "layer-tabs-narrative",
            onSelect: { tab in
                resetTabScopedState()
                model.setNarrativeTab(tab)
            }
        )
    }

    private func resetTabScopedState() {
        confirmDialog = nil
        rawSeq = nil
        selectedPersonID = nil
        expandedEpisodeID = nil
        manageMode = false
        selectedCommitments = []
        rescheduleID = nil
        correctFactID = nil
        editingProcedureID = nil
        todayWindowHours = 1
        userModelSegment = .aboutYou
        onboardingDetailExpanded = false
        questionsExpanded = false
        revisionHistoryOpen = false
        revisionHistoryExpanded = false
        hiddenPeopleExpanded = false
    }

    private func noticeBar(_ text: String) -> some View {
        HStack(spacing: 6) {
            Text(text)
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.rose)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("×") { model.clearNarrativeNotice() }
                .buttonStyle(.plain)
                .font(ZTheme.sans(11, .semibold))
                .foregroundStyle(ZTheme.muted)
                .accessibilityLabel("关掉提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(ZTheme.rose.opacity(0.08))
    }

    private var footer: some View {
        Text("ESC 回对话")
            .font(ZTheme.mono(9))
            .foregroundStyle(ZTheme.muted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(ZTheme.paper.opacity(0.94))
            .overlay(alignment: .top) {
                Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            }
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.sans(11.5))
            .foregroundStyle(ZTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.mono(8.5, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(color.opacity(0.12))
            )
            .fixedSize()
    }

    private func ghostButton(_ title: String, color: Color = ZTheme.muted) -> some View {
        Text(title)
            .font(ZTheme.sans(10.5, .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
    }

    private func primaryButton(_ title: String, color: Color = ZTheme.green) -> some View {
        Text(title)
            .font(ZTheme.sans(10.5, .semibold))
            .foregroundStyle(ZTheme.onGreen)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color)
            )
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func sectionHeader(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(ZTheme.serif(13, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text(subtitle)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionFooter(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(8.5))
            .foregroundStyle(ZTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }

    // MARK: - 今天（今日一页 + 折叠事流 + 原始档案概览）

    private var todaySection: some View {
        VStack(spacing: 0) {
            trustCard
            archiveOverview
            todayScopeBar
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    // 只铺当前窗口（默认最近 1 小时，点「更早」才往前加一段），不把整天几百上千组塞进
                    // 一次布局；全量 VStack 也避免 LazyVStack 只按已实例化前缀估算高度导致的空白 / 旧账本
                    let slice = model.todayNarrativeSlice(hours: todayWindowHours)
                    VStack(alignment: .leading, spacing: 10) {
                        if slice.days.isEmpty {
                            emptyState("今天还没有过什么")
                        } else {
                            ForEach(slice.days, id: \.day) { day in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(day.label)
                                        .font(ZTheme.sans(10.5, .semibold))
                                        .foregroundStyle(ZTheme.ink2)
                                        .padding(.top, 2)
                                    ForEach(day.groups, id: \.id) { group in
                                        groupView(group)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Color.clear.frame(height: 1).id("narrative-bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .scrollContentBackground(.hidden)
                .background(ZTheme.paper)
                .onAppear { scrollTodayToBottom(proxy) }
                .onChange(of: model.narrativeGroupCount) { _, _ in
                    scrollTodayToBottom(proxy)
                }
            }
        }
    }

    /// 「今天」范围条：最近 N 小时 / 全部 · 条数 + 「更早 1 小时」增量展开。
    private var todayScopeBar: some View {
        let slice = model.todayNarrativeSlice(hours: todayWindowHours)
        return HStack(spacing: 8) {
            Text(todayScopeText(slice))
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if slice.shownGroups < slice.totalGroups {
                Button {
                    todayWindowHours = model.nextTodayWindowHours(after: todayWindowHours)
                } label: {
                    Text("更早 1 小时")
                        .font(ZTheme.sans(10, .medium))
                        .foregroundStyle(ZTheme.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(ZTheme.greenSoft)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("再往前看 1 小时（也可继续点）")
                .accessibilityLabel("再看更早 1 小时")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(ZTheme.paper)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    private func todayScopeText(_ slice: LookbackFeed.RecentSlice) -> String {
        if slice.totalGroups == 0 { return "今天还没有过什么" }
        if slice.shownGroups >= slice.totalGroups { return "全部 \(slice.totalGroups) 条" }
        if slice.usedMinimum {
            return "最近 \(slice.hours) 小时内容较少 · 先看最近 \(slice.shownGroups) 条（共 \(slice.totalGroups) 条）"
        }
        return "最近 \(slice.hours) 小时 · \(slice.shownGroups) / \(slice.totalGroups) 条"
    }

    private func scrollTodayToBottom(_ proxy: ScrollViewProxy) {
        func jump() { proxy.scrollTo("narrative-bottom", anchor: .bottom) }
        DispatchQueue.main.async(execute: jump)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: jump)
    }

    // MARK: - 今日一页（P9.3 信任面：主动几次 / 为什么 / 花了多少 / 动了什么 / 能撤什么）

    private var trustCard: some View {
        let page = model.trustPage
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("今日一页")
                    .font(ZTheme.serif(12.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Spacer(minLength: 0)
                if page.spend != nil {
                    Text(ModelPricing.estimateNote)
                        .font(ZTheme.mono(8))
                        .foregroundStyle(ZTheme.muted)
                        .help("费用按今天的 token 用量 × 当前对话模型单价快照（\(ModelPricing.snapshotDate)，每百万 token 人民币估算价）加上生图每张单价，只在本机计算；实际以账单为准。")
                }
            }
            if page.isEmpty {
                Text("今天还没主动找过你，也没动过什么。")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.muted)
            } else {
                trustData(page)
            }
            trustRevocable(page)
            if model.usageDegradedToday {
                Text("今天用量到了预算：后台已降 Flash、主动已停；你发来的对话照常回，次日恢复。")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("预算与降级规则在 设置 → 模型 → 用量；只统计已入账的 token。")
            }
            Divider().overlay(ZTheme.lineSoft)
            trustActions
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ZTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    @ViewBuilder
    private func trustData(_ page: TrustPage) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("今天主动了几次")
                    .font(ZTheme.mono(8))
                    .foregroundStyle(ZTheme.muted)
                Text("\(page.proactiveCount) 次")
                    .font(ZTheme.serif(15, .semibold))
                    .foregroundStyle(page.proactiveCount > 0 ? ZTheme.green : ZTheme.ink2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text("估算花了多少")
                    .font(ZTheme.mono(8))
                    .foregroundStyle(ZTheme.muted)
                if let spend = page.spend {
                    Text(cnyText(spend.totalCNY))
                        .font(ZTheme.serif(15, .semibold))
                        .foregroundStyle(ZTheme.ink)
                    Text(spendDetail(spend))
                        .font(ZTheme.mono(8))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(1)
                } else {
                    Text("还没有记录")
                        .font(ZTheme.sans(11))
                        .foregroundStyle(ZTheme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !page.proactive.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                trustCaption("为什么")
                ForEach(page.proactive.prefix(3)) { entry in
                    HStack(alignment: .top, spacing: 5) {
                        Text(entry.timeLabel)
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                            .frame(width: 34, alignment: .leading)
                        tag(entry.kindLabel, color: ZTheme.ink2)
                        Text(entry.reason + (entry.summary.isEmpty ? "" : " · \(entry.summary)"))
                            .font(ZTheme.sans(10))
                            .foregroundStyle(ZTheme.ink2)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                        Spacer(minLength: 0)
                    }
                }
                if page.proactive.count > 3 {
                    trustCaption("还有 \(page.proactive.count - 3) 次")
                }
            }
        }

    }

    @ViewBuilder
    private func trustRevocable(_ page: TrustPage) -> some View {
        if !page.pendingApprovals.isEmpty || page.timeBox != nil || !page.connectorWrites.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                trustCaption("还能撤的")
                if let timeBox = page.timeBox {
                    HStack(spacing: 6) {
                        Text("时间盒还有 \(timeBox.remainingMinutes) 分钟（到 \(timeBox.untilLabel)）")
                            .font(ZTheme.sans(10))
                            .foregroundStyle(ZTheme.ink2)
                        Spacer(minLength: 0)
                        Button("结束时间盒") { model.endTimeBoxFromTrust() }
                            .buttonStyle(.plain)
                            .font(ZTheme.sans(10, .semibold))
                            .foregroundStyle(ZTheme.amber)
                            .help("立刻回到普通模式：写操作 / 外部动作重新出确认卡")
                    }
                }
                ForEach(page.pendingApprovals) { item in
                    HStack(spacing: 6) {
                        Text("\(item.timeLabel) \(item.toolLabel) · \(item.title)")
                            .font(ZTheme.sans(10))
                            .foregroundStyle(ZTheme.ink2)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("撤销") {
                            confirmDialog = ZConfirmDialog(
                                title: "撤销这条待执行操作？",
                                message: "\(item.toolLabel) · \(item.title)\n撤销后不会执行。",
                                confirmTitle: "撤销",
                                action: {
                                    confirmDialog = nil
                                    model.revokeTrustApproval(item.id)
                                }
                            )
                        }
                        .buttonStyle(.plain)
                        .font(ZTheme.sans(10, .semibold))
                        .foregroundStyle(ZTheme.rose)
                        .help("撤销后不会执行，只留一条拒绝记录")
                    }
                }
                ForEach(page.connectorWrites) { item in
                    HStack(spacing: 6) {
                        Text("\(item.name)：\(item.scopeTitles.joined(separator: "、"))")
                            .font(ZTheme.sans(10))
                            .foregroundStyle(ZTheme.ink2)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("收回写权限") {
                            confirmDialog = ZConfirmDialog(
                                title: "收回「\(item.name)」的写权限？",
                                message: "收回后只能读；下次要写会重新问你。",
                                confirmTitle: "收回",
                                action: {
                                    confirmDialog = nil
                                    model.revokeTrustConnectorWrite(item.id)
                                }
                            )
                        }
                        .buttonStyle(.plain)
                        .font(ZTheme.sans(10, .semibold))
                        .foregroundStyle(ZTheme.rose)
                        .help("收回后连接器退回到只读")
                    }
                }
            }
        }
    }

    private var trustActions: some View {
        let paused = model.proactivePausedText != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    model.pauseProactive(hours: 2)
                } label: {
                    trustActionLabel("暂停所有主动 2 小时")
                }
                .buttonStyle(.plain)
                .disabled(paused)
                .opacity(paused ? 0.4 : 1)
                .help(paused ? "已暂停中；到期会自动恢复，或点「恢复主动」。" : "暂停主动开口与心跳唤醒 2 小时；不会停掉你发起的对话。")
                .accessibilityLabel("暂停所有主动 2 小时")
                Button {
                    model.resumeProactive()
                } label: {
                    trustActionLabel("恢复主动")
                }
                .buttonStyle(.plain)
                .disabled(!paused)
                .opacity(paused ? 1 : 0.4)
                .help(paused ? "立刻恢复主动开口，不用等暂停到期；不会动其它评估策略。" : "现在没有暂停主动；先点「暂停所有主动 2 小时」再可恢复。")
                .accessibilityLabel("恢复主动")
                if model.isWriting {
                    Button {
                        model.stop()
                    } label: {
                        ghostButton("停止本次任务", color: ZTheme.rose)
                    }
                    .buttonStyle(.plain)
                    .help("立刻停下正在跑的这次任务")
                }
                Spacer(minLength: 0)
            }
            if let paused = model.proactivePausedText {
                Text(paused)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.amber)
            }
            Text("不会停掉你发起的对话")
                .font(ZTheme.mono(8))
                .foregroundStyle(ZTheme.muted)
        }
    }

    private func trustActionLabel(_ title: String) -> some View {
        Text(title)
            .font(ZTheme.sans(10, .semibold))
            .foregroundStyle(ZTheme.greenDeep)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(ZTheme.greenSoft)
            )
            .contentShape(Rectangle())
    }

    private func trustCaption(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(8, .semibold))
            .foregroundStyle(ZTheme.muted)
    }

    private func cnyText(_ value: Double) -> String {
        if value < 0.01 { return "不到 ¥0.01" }
        return String(format: "¥%.2f", value)
    }

    private func spendDetail(_ spend: TrustPage.Spend) -> String {
        if spend.imageCount > 0 { return "含生图 \(spend.imageCount) 张" }
        if spend.otherCNY > 0 { return "含按次记录 ¥\(String(format: "%.2f", spend.otherCNY))" }
        return "按今天用量估算"
    }

    private var archiveOverview: some View {
        let overview = model.archiveOverview
        return Text(overview.line)
            .font(ZTheme.mono(8.5))
            .foregroundStyle(ZTheme.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ZTheme.surface)
            .overlay(alignment: .bottom) {
                Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            }
            .help("可带走：右上导出 · 可删除：mangozctl scrub（硬删写壳留痕、不改旧行；ticks 只进折叠流，不计卷数）")
    }

    @ViewBuilder
    private func groupView(_ group: FeedGroup) -> some View {
        let expanded = expandedGroups.contains(group.id)
        let isWeekly = group.kind == .weekly
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard group.canExpand else { return }
                if expanded { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
            } label: {
                HStack(spacing: 6) {
                    Text(group.canExpand ? (expanded ? "▾" : "▸") : "·")
                        .font(ZTheme.mono(9.5))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize()
                    Text(group.timeLabel)
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(1)
                        .fixedSize()
                    Text(group.headline)
                        .font(ZTheme.sans(11, .medium))
                        .foregroundStyle(ZTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    if isWeekly { tag("周记", color: ZTheme.ink2) }
                    Spacer(minLength: 0)
                    if let range = group.seqRange {
                        Text(range.lowerBound == range.upperBound
                             ? "seq \(range.lowerBound)"
                             : "seq \(range.lowerBound)-\(range.upperBound)")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                        feedRowView(row)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func feedRowView(_ row: FeedRow) -> some View {
        let selected = row.seq != nil && rawSeq == row.seq
        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard let seq = row.seq else { return }
                rawSeq = selected ? nil : seq
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    Text(row.timeLabel)
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(width: 34, alignment: .leading)
                    Text(row.text)
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.ink2)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    Text(row.seq.map { "seq \($0)" } ?? "无 seq")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(1)
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if selected, let seq = row.seq {
                rawCard(for: seq)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func rawCard(for seq: Int64) -> some View {
        if let event = model.narrativeEvent(seq: seq) {
            let json: String = {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                return (try? encoder.encode(event)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            }()
            let payload = (try? LedgerCodec.encodePayloadText(event.payload)) ?? "{}"
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("seq \(event.seq) · \(event.type.rawValue) · \(event.source.rawValue)")
                        .font(ZTheme.mono(9, .semibold))
                        .foregroundStyle(ZTheme.ink2)
                    Spacer(minLength: 0)
                    Button("复制") { copyText(json) }
                        .buttonStyle(.plain)
                        .font(ZTheme.sans(10, .medium))
                        .foregroundStyle(ZTheme.green)
                        .accessibilityLabel("复制原文")
                }
                Text(event.ts)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .textSelection(.enabled)
                Text(payload)
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(hex: 0xF6F2E8))
            )
        } else {
            Text("这条原文不在账上（可能已抹除）")
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
                .padding(6)
        }
    }

    // MARK: - 承诺

    private var commitmentsSection: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                let board = model.commitmentBoard
                if board.isEmpty {
                    emptyState("还没有承诺")
                } else {
                    HStack(spacing: 8) {
                        if manageMode {
                            Text("已选 \(selectedCommitments.count)")
                                .font(ZTheme.mono(9.5))
                                .foregroundStyle(ZTheme.muted)
                        }
                        Spacer(minLength: 0)
                        if manageMode {
                            Button {
                                if selectedCommitments.isEmpty { manageMode = false }
                                else { confirmDropSelected() }
                            } label: {
                                primaryButton(
                                    selectedCommitments.isEmpty
                                        ? "退出管理" : "放弃所选（\(selectedCommitments.count)）",
                                    color: selectedCommitments.isEmpty ? ZTheme.muted : ZTheme.amber
                                )
                            }
                            .buttonStyle(.plain)
                            .help("放弃选中的承诺")
                        } else if !board.open.isEmpty {
                            Button {
                                manageMode = true
                                selectedCommitments = []
                            } label: {
                                ghostButton("批量管理")
                            }
                            .buttonStyle(.plain)
                            .help("批量放弃承诺")
                        }
                    }

                    if let rescheduleID {
                        rescheduleInput(rescheduleID)
                    }

                    if !board.open.isEmpty {
                        groupHeader("挂着的 \(board.open.count)")
                        ForEach(board.open, id: \.id) { card in
                            commitmentCard(card, open: true)
                        }
                    }
                    if !board.done.isEmpty {
                        groupHeader("已兑现 \(board.done.count)")
                        ForEach(board.done, id: \.id) { card in
                            commitmentCard(card, open: false)
                        }
                    }
                    if !board.dropped.isEmpty {
                        groupHeader("已放弃 \(board.dropped.count)")
                        ForEach(board.dropped, id: \.id) { card in
                            commitmentCard(card, open: false)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(ZTheme.paper)
    }

    private func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(ZTheme.sans(10.5, .semibold))
            .foregroundStyle(ZTheme.ink2)
            .padding(.top, 4)
    }

    private func commitmentCard(_ card: CommitmentCard, open: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                if open && manageMode {
                    Button {
                        if selectedCommitments.contains(card.id) {
                            selectedCommitments.remove(card.id)
                        } else {
                            selectedCommitments.insert(card.id)
                        }
                    } label: {
                        Image(systemName: selectedCommitments.contains(card.id)
                              ? "checkmark.square.fill" : "square")
                            .font(.system(size: 12))
                            .foregroundStyle(
                                selectedCommitments.contains(card.id) ? ZTheme.green : ZTheme.muted
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选中 \(card.title)")
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(card.title)
                            .font(ZTheme.sans(11.5, .semibold))
                            .foregroundStyle(ZTheme.ink)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                        tag(card.kindLabel, color: ZTheme.ink2)
                        if card.isOverdue { tag("逾期", color: ZTheme.amber) }
                    }
                    HStack(spacing: 6) {
                        if let due = card.dueLabel {
                            Text("到期 \(due)")
                                .font(ZTheme.mono(9))
                                .foregroundStyle(ZTheme.muted)
                        }
                        if card.remindCount > 0 {
                            Text(card.remindLabel)
                                .font(ZTheme.mono(9))
                                .foregroundStyle(ZTheme.muted)
                        }
                        if let next = card.nextWakeLabel {
                            Text(next)
                                .font(ZTheme.mono(9))
                                .foregroundStyle(ZTheme.muted)
                        }
                    }
                    Text(card.sourceLabel)
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                }
                Spacer(minLength: 0)
            }
            if let closed = card.closedLabel {
                Text(closed)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            }
            if let note = card.note {
                Text("备注：\(note)")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if open && !manageMode {
                HStack(spacing: 6) {
                    Button {
                        model.completeCommitment(card.id)
                    } label: {
                        primaryButton("标为已完成")
                    }
                    .buttonStyle(.plain)
                    .help("标为已兑现")
                    Button {
                        confirmDialog = ZConfirmDialog(
                            title: "放弃这条承诺？",
                            message: "「\(card.title)」会进「已放弃」；之后不再提醒。",
                            confirmTitle: "放弃",
                            action: { confirmDialog = nil; model.dropCommitment(card.id) }
                        )
                    } label: {
                        ghostButton("放弃")
                    }
                    .buttonStyle(.plain)
                    .help("放弃承诺（写一条 prospect(dropped)）")
                    Menu {
                        Button("1 小时后") { rescheduleAfter(card, seconds: 3600) }
                        Button("今晚 21:00") { rescheduleAt(card, hour: 21, minute: 0, tomorrow: false) }
                        Button("明早 09:00") { rescheduleAt(card, hour: 9, minute: 0, tomorrow: true) }
                        Button("自定义 HH:mm…") {
                            rescheduleID = card.id
                            rescheduleText = ""
                        }
                    } label: {
                        ghostButton("改期…")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func rescheduleInput(_ id: String) -> some View {
        HStack(spacing: 6) {
            Text("改期到")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
            TextField("HH:mm", text: $rescheduleText)
                .textFieldStyle(.plain)
                .font(ZTheme.mono(10.5))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(width: 66)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
            Button {
                guard let dueAt = nextHHMM(rescheduleText) else {
                    model.setNarrativeTab(.commitments)
                    return
                }
                model.rescheduleCommitment(id, dueAt: dueAt)
                rescheduleID = nil
            } label: {
                primaryButton("改期")
            }
            .buttonStyle(.plain)
            Button {
                rescheduleID = nil
            } label: {
                ghostButton("取消")
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private func rescheduleAfter(_ card: CommitmentCard, seconds: TimeInterval) {
        let date = Date().addingTimeInterval(seconds)
        model.rescheduleCommitment(card.id, dueAt: Timestamp.string(from: date))
    }

    private func rescheduleAt(_ card: CommitmentCard, hour: Int, minute: Int, tomorrow: Bool) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let base = tomorrow ? Date().addingTimeInterval(86_400) : Date()
        var components = calendar.dateComponents([.year, .month, .day], from: base)
        components.hour = hour
        components.minute = minute
        components.second = 0
        let date = calendar.date(from: components) ?? Date().addingTimeInterval(3600)
        model.rescheduleCommitment(card.id, dueAt: Timestamp.string(from: date))
    }

    private func nextHHMM(_ text: String) -> String? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = Date()
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = minute
        components.second = 0
        guard var date = calendar.date(from: components) else { return nil }
        if date <= now {
            date = calendar.date(byAdding: .day, value: 1, to: date) ?? date
        }
        return Timestamp.string(from: date)
    }

    private func confirmDropSelected() {
        let ids = model.commitmentBoard.open.map(\.id).filter { selectedCommitments.contains($0) }
        guard !ids.isEmpty else {
            manageMode = false
            return
        }
        confirmDialog = ZConfirmDialog(
            title: "放弃所选的 \(ids.count) 条承诺？",
            message: "它们会进「已放弃」；之后不再提醒。",
            confirmTitle: "放弃所选",
            action: {
                confirmDialog = nil
                model.dropCommitments(ids)
                manageMode = false
                selectedCommitments = []
            }
        )
    }

    /// 已隐藏的人 / 宠物（折叠展开后列）：隐藏后仍可在这里恢复真名，数据没删。
    private var hiddenPeopleList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("不在「你认识的人」里显示，数据还在；点 × 重新显示。")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            ForEach(model.peopleBoard.hiddenPeople) { person in
                HStack(spacing: 6) {
                    Text(person.name)
                        .font(ZTheme.sans(11.5))
                        .foregroundStyle(ZTheme.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button {
                        model.unhidePerson(person.id)
                    } label: {
                        Text("×")
                            .font(ZTheme.sans(11.5, .semibold))
                            .foregroundStyle(ZTheme.muted)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Color(hex: 0x14171E, opacity: 0.05)))
                    }
                    .buttonStyle(.plain)
                    .help("重新显示 \(person.name)")
                    .accessibilityLabel("重新显示 \(person.name)")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
            }
        }
    }

    private func personRow(_ card: PersonCard) -> some View {
        HStack(spacing: 9) {
            Button {
                selectedPersonID = card.id
                correctFactID = nil
            } label: {
                HStack(spacing: 9) {
                    ZStack {
                        Circle().fill(ZTheme.greenSoft)
                        Text(card.initial)
                            .font(ZTheme.serif(13, .bold))
                            .foregroundStyle(ZTheme.green)
                    }
                    .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(card.name)
                                .font(ZTheme.sans(12, .semibold))
                                .foregroundStyle(ZTheme.ink)
                            if let rel = card.rel {
                                Text(rel)
                                    .font(ZTheme.sans(10))
                                    .foregroundStyle(ZTheme.muted)
                            }
                            if let privacy = card.privacyLabel {
                                tag(privacy, color: ZTheme.ink2)
                            }
                        }
                        Text(card.factCountLabel)
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("隐藏 TA") {
                    if selectedPersonID == card.id { selectedPersonID = nil }
                    model.hidePerson(card.id)
                }
            } label: {
                Text("…")
                    .font(ZTheme.sans(13, .semibold))
                    .foregroundStyle(ZTheme.muted)
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func personDetail(_ card: PersonCard) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Button {
                    selectedPersonID = nil
                    correctFactID = nil
                } label: {
                    Text("‹ 返回")
                        .font(ZTheme.sans(11, .medium))
                        .foregroundStyle(ZTheme.green)
                }
                .buttonStyle(.plain)
                Text(card.name)
                    .font(ZTheme.sans(12.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                if let rel = card.rel {
                    Text(rel)
                        .font(ZTheme.sans(10))
                        .foregroundStyle(ZTheme.muted)
                }
                if let privacy = card.privacyLabel {
                    tag(privacy, color: ZTheme.ink2)
                }
                Spacer(minLength: 0)
            }
            if card.timeline.isEmpty {
                emptyState(PeopleBoard.emptyFactsNotice)
            } else {
                ForEach(card.timeline, id: \.factID) { row in
                    factRow(row)
                }
            }
        }
    }

    private func factRow(_ row: PersonFactRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(row.statement)
                            .font(ZTheme.sans(11.5))
                            .foregroundStyle(ZTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        tag(
                            row.originLabel,
                            color: row.isInference ? ZTheme.amber : ZTheme.ink2
                        )
                    }
                    HStack(spacing: 6) {
                        Text("seq \(row.seq)")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                        if let day = row.observedDay {
                            Text(day)
                                .font(ZTheme.mono(8.5))
                                .foregroundStyle(ZTheme.muted)
                        }
                    }
                }
                Spacer(minLength: 0)
                Menu {
                    Button("纠正…") {
                        correctFactID = row.factID
                        correctText = row.statement
                    }
                    Button("降权") {
                        confirmDialog = ZConfirmDialog(
                            title: "降权这条记忆？",
                            message: "它还在，只是以后更少被想起。",
                            confirmTitle: "降权",
                            action: { confirmDialog = nil; model.demoteFact(row.factID) }
                        )
                    }
                    Button("失效") {
                        confirmDialog = ZConfirmDialog(
                            title: "让这条记忆失效？",
                            message: "以后不再参与回忆；原句仍在账本。",
                            confirmTitle: "失效",
                            action: { confirmDialog = nil; model.expireMemory(row.factID) }
                        )
                    }
                    Button("删除") {
                        confirmDialog = ZConfirmDialog(
                            title: "从记忆里删除？",
                            message: "删除只是不再记得，原文仍在账本；要抹掉原文用 mangozctl scrub。",
                            confirmTitle: "删除",
                            action: { confirmDialog = nil; model.deleteMemory(row.factID) }
                        )
                    }
                } label: {
                    Text("…")
                        .font(ZTheme.sans(13, .semibold))
                        .foregroundStyle(ZTheme.muted)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            if correctFactID == row.factID {
                factCorrectionEditor(row.factID)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func factCorrectionEditor(_ factID: String) -> some View {
        HStack(spacing: 6) {
            TextField("改成…", text: $correctText)
                .textFieldStyle(.plain)
                .font(ZTheme.sans(11))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(ZTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
            Button {
                let text = correctText
                correctFactID = nil
                model.correctFact(factID, statement: text)
            } label: {
                primaryButton("保存")
            }
            .buttonStyle(.plain)
            Button {
                correctFactID = nil
            } label: {
                ghostButton("取消")
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 用户模型（她眼中的你 · 关于你 / 你认识的人 / 情景记忆 / 习惯 四段）

    /// 关系段随能力档隐藏；情景记忆 / 习惯属记忆与用户习惯，不随关系隐藏。
    private var segmentTabs: [UserModelSegment] {
        model.evalCapabilities.friendDrawer
            ? UserModelSegment.allCases
            : [.aboutYou, .episodes, .procedures]
    }

    private func segmentLabel(_ seg: UserModelSegment) -> String {
        switch seg {
        case .aboutYou: return seg.title
        case .people: return "\(seg.title) · \(model.peopleBoard.people.count)"
        case .episodes: return "\(seg.title) · \(model.episodesBoard.episodes.count)"
        case .procedures: return "\(seg.title) · \(model.proceduresBoard.procedures.count)"
        }
    }

    private func segmentAccessibilityLabel(_ seg: UserModelSegment) -> String {
        switch seg {
        case .aboutYou: return seg.title
        case .people: return "你认识的人，\(model.peopleBoard.people.count) 人"
        case .episodes: return "情景记忆，\(model.episodesBoard.episodes.count) 条"
        case .procedures: return "习惯，\(model.proceduresBoard.procedures.count) 条"
        }
    }

    private var userModelSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                sectionHeader(
                    UserModelBoard.heading(pronoun: model.selfProfile.pronoun),
                    subtitle: UserModelBoard.subtitle
                )
                HStack(spacing: 4) {
                    ForEach(segmentTabs, id: \.self) { seg in
                        let selected = userModelSegment == seg
                        Button {
                            userModelSegment = seg
                            selectedPersonID = nil
                            expandedEpisodeID = nil
                            correctFactID = nil
                            editingProcedureID = nil
                        } label: {
                            Text(segmentLabel(seg))
                                .font(ZTheme.sans(11, selected ? .semibold : .regular))
                                .foregroundStyle(selected ? ZTheme.green : ZTheme.muted)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(selected ? ZTheme.greenSoft : Color.clear)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(segmentAccessibilityLabel(seg))
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) {
                Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 9) {
                    switch userModelSegment {
                    case .aboutYou: aboutYouContent
                    case .people: peopleContent
                    case .episodes: episodesContent
                    case .procedures: proceduresContent
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
            .background(ZTheme.paper)
        }
    }

    @ViewBuilder
    private var aboutYouContent: some View {
        onboardingSummaryRow
        if !model.revisionBoard.pending.isEmpty {
            sectionHeader("待审修订", subtitle: "\(model.selfProfile.pronoun)提的改动，你点头才生效")
            ForEach(model.revisionBoard.pending, id: \.id) { row in
                revisionPendingCard(row)
            }
        }
        sectionHeader(
            "\(model.selfProfile.pronoun)记得的你 · \(model.userModelBoard.facts.count) 条",
            subtitle: "事实 · 来源 · 置信度"
        )
        if model.userModelBoard.isEmpty {
            emptyState(UserModelBoard.emptyNotice)
        } else {
            ForEach(model.userModelBoard.facts, id: \.factID) { row in
                userModelCard(row)
            }
        }
        sectionFooter(UserModelBoard.footer)
        if !model.questionLedger.isEmpty {
            collapseRow(
                title: "\(model.selfProfile.pronoun)问过你的",
                count: model.questionLedger.count,
                expanded: $questionsExpanded
            )
            if questionsExpanded {
                ForEach(Array(model.questionLedger.suffix(5)), id: \.id) { row in
                    questionLedgerRow(row)
                }
            }
        }
        collapseRow(
            title: "修订历史",
            count: model.revisionBoard.history.count,
            expanded: $revisionHistoryOpen
        )
        if revisionHistoryOpen {
            let history = model.revisionBoard.history
            if history.isEmpty {
                emptyState("还没有修订记录")
            } else {
                let shown = revisionHistoryExpanded
                    ? history
                    : Array(history.prefix(Self.revisionHistoryCollapsedCount))
                ForEach(shown, id: \.id) { row in
                    revisionHistoryRow(row)
                }
                if history.count > Self.revisionHistoryCollapsedCount {
                    Button {
                        revisionHistoryExpanded.toggle()
                    } label: {
                        ghostButton(
                            revisionHistoryExpanded
                                ? "收起"
                                : "展开全部（共 \(history.count) 条）",
                            color: ZTheme.green
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revisionHistoryExpanded ? "收起修订历史" : "展开全部修订历史")
                }
            }
        }
    }

    @ViewBuilder
    private var peopleContent: some View {
        if model.peopleBoard.hidden {
            emptyState(PeopleBoard.hiddenNotice)
            Button {
                model.openSettingsLayer(tab: .narrative)
            } label: {
                ghostButton("去设置里重新显示", color: ZTheme.green)
            }
            .buttonStyle(.plain)
            .help("打开设置 → 记忆与成长 → 回顾与数据")
            .accessibilityLabel("去设置里重新显示")
        } else if let id = selectedPersonID,
                  let card = model.peopleBoard.people.first(where: { $0.id == id }) {
            personDetail(card)
        } else {
            if model.peopleBoard.people.isEmpty {
                emptyState("还没记下你认识的人或宠物")
            } else {
                ForEach(model.peopleBoard.people, id: \.id) { card in
                    personRow(card)
                }
            }
        }
        if !model.peopleBoard.hidden && !model.peopleBoard.hiddenPeople.isEmpty {
            collapseRow(
                title: "已隐藏",
                count: model.peopleBoard.hiddenPeople.count,
                expanded: $hiddenPeopleExpanded
            )
            if hiddenPeopleExpanded {
                hiddenPeopleList
            }
        }
    }

    // MARK: - 情景记忆（用户模型页第三段，P10.2 补丁加回）

    @ViewBuilder
    private var episodesContent: some View {
        sectionHeader(
            "\(EpisodesBoard.heading) · \(model.episodesBoard.episodes.count) 条",
            subtitle: EpisodesBoard.subtitle
        )
        if model.episodesBoard.isEmpty {
            emptyState(EpisodesBoard.emptyNotice)
        } else {
            ForEach(model.episodesBoard.episodes, id: \.id) { row in
                episodeCard(row)
            }
        }
        sectionFooter(EpisodesBoard.footer)
    }

    private func episodeCard(_ row: EpisodeRow) -> some View {
        let expanded = expandedEpisodeID == row.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    expandedEpisodeID = expanded ? nil : row.id
                } label: {
                    HStack(alignment: .top, spacing: 7) {
                        Text(row.dayLabel)
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                            .frame(width: 36, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title)
                                .font(ZTheme.sans(11.5, .semibold))
                                .foregroundStyle(ZTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                                .layoutPriority(1)
                            Text(row.seqLabel)
                                .font(ZTheme.mono(8.5))
                                .foregroundStyle(ZTheme.muted)
                        }
                        Spacer(minLength: 0)
                        Text(expanded ? "▾" : "▸")
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(expanded ? "收起情景摘要" : "展开情景摘要")
                .accessibilityLabel("\(row.dayLabel) \(row.title)，\(expanded ? "已展开" : "已收起")")
                Menu {
                    Button("失效") {
                        confirmDialog = ZConfirmDialog(
                            title: "让这条情景失效？",
                            message: "以后不再参与回忆；原文仍在账本。",
                            confirmTitle: "失效",
                            action: {
                                confirmDialog = nil
                                expandedEpisodeID = nil
                                model.expireMemory(row.id)
                            }
                        )
                    }
                    Button("删除") {
                        confirmDialog = ZConfirmDialog(
                            title: "从记忆里删除这条情景？",
                            message: "删除只是不再记得，原文仍在账本；要抹掉原文用 mangozctl scrub。",
                            confirmTitle: "删除",
                            action: {
                                confirmDialog = nil
                                expandedEpisodeID = nil
                                model.deleteMemory(row.id)
                            }
                        )
                    }
                } label: {
                    Text("…")
                        .font(ZTheme.sans(13, .semibold))
                        .foregroundStyle(ZTheme.muted)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("情景记忆操作（失效 / 删除）")
                .accessibilityLabel("情景记忆操作")
            }
            if expanded {
                Text(row.body)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    /// 折叠入口：单行「标题 · N ▸」，点开才列内容。
    private func collapseRow(title: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button {
            expanded.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Text("· \(count)")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                Spacer(minLength: 0)
                Text(expanded.wrappedValue ? "▴" : "▸")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded.wrappedValue ? "收起\(title)" : "展开\(title)，\(count) 条")
    }

    // MARK: - 关系初始 / 待审修订 / 修订历史 / 提问台账（P6.6 §9.4）

    private func onboardingDigest(
        _ answers: OnboardingAnswers
    ) -> (summary: String, detailLines: [String], allSkipped: Bool) {
        let skipped = Set(answers.skipped)
        let allSkipped = OnboardingAnswers.allSkipFields.allSatisfy { skipped.contains($0) }
        var summary = "称呼：\(answers.name ?? "未填")"
        if !skipped.contains("reply_style") { summary += " · 沟通：\(answers.replyStyle.label)" }
        summary += " · 主动：\(answers.proactive.label)"
        var detailLines: [String] = []
        if !skipped.contains("focus"), let focus = answers.focus {
            detailLines.append("在忙：\(focus)")
        }
        if !skipped.contains("answer_length") {
            detailLines.append("回答：\(answers.answerLength.label)")
        }
        if !skipped.contains("presence") {
            detailLines.append("存在感：\(answers.presence.label)")
        }
        if !skipped.contains("quiet_start"), !skipped.contains("quiet_end") {
            detailLines.append("静默：\(answers.quietStart)–\(answers.quietEnd)")
        }
        if OnboardingFlow.followUpSkipFields.contains(where: { skipped.contains($0) }) {
            detailLines.append("其余 4 题：可随时补，不填用默认值。")
        }
        return (summary, detailLines, allSkipped)
    }

    @ViewBuilder
    private var onboardingSummaryRow: some View {
        if let answers = model.onboardingAnswers {
            let digest = onboardingDigest(answers)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("关系初始")
                        .font(ZTheme.serif(12.5, .semibold))
                        .foregroundStyle(ZTheme.ink)
                    Text(digest.summary)
                        .font(ZTheme.sans(11))
                        .foregroundStyle(ZTheme.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button {
                        onboardingDetailExpanded.toggle()
                    } label: {
                        ghostButton(onboardingDetailExpanded ? "收起详情" : "查看详情")
                    }
                    .buttonStyle(.plain)
                    .help("展开 / 收起关系初始的其余答案")
                    .accessibilityLabel(onboardingDetailExpanded ? "收起关系初始详情" : "展开关系初始详情")
                    Button {
                        model.beginOnboardingEditing()
                    } label: {
                        ghostButton("改关系初始…")
                    }
                    .buttonStyle(.plain)
                    .help("完善关系初始（写一条新的 onboarding）")
                    .accessibilityLabel("改关系初始")
                }
                if onboardingDetailExpanded {
                    if let day = model.onboardingDayOne {
                        Text("Day 1 · \(day)")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                    }
                    if digest.allSkipped {
                        Text("都跳过了，随时可改")
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                    } else {
                        ForEach(digest.detailLines, id: \.self) { line in
                            Text(line)
                                .font(ZTheme.mono(9.5))
                                .foregroundStyle(ZTheme.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
        } else {
            Button {
                model.beginOnboardingEditing()
            } label: {
                HStack(spacing: 6) {
                    Text("关系初始")
                        .font(ZTheme.serif(12.5, .semibold))
                        .foregroundStyle(ZTheme.ink)
                    Text("还没填 · 去完善…")
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.muted)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("填写关系初始")
            .accessibilityLabel("填写关系初始")
        }
    }

    private func evidenceLine(_ evidence: [Int64]) -> some View {
        HStack(spacing: 4) {
            Text("Evidence:")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            if evidence.isEmpty {
                Text("无")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            } else {
                ForEach(evidence, id: \.self) { seq in
                    Button {
                        rawSeq = rawSeq == seq ? nil : seq
                    } label: {
                        Text("seq \(seq)")
                            .font(ZTheme.mono(8.5, .semibold))
                            .foregroundStyle(rawSeq == seq ? ZTheme.green : ZTheme.ink2)
                    }
                    .buttonStyle(.plain)
                    .help("看这条证据的原文")
                    .accessibilityLabel("查看证据 seq \(seq)")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func revisionPendingCard(_ row: RevisionProposalRow) -> some View {
        let frozen = model.revisionBoard.isFrozen
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                tag(row.label, color: ZTheme.amber)
                Text(row.summary)
                    .font(ZTheme.sans(11.5))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
            }
            evidenceLine(row.evidence)
            Text("提出于 seq \(row.createdSeq)\(monthDaySuffix(row.createdAt))")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            if let rawSeq, row.evidence.contains(rawSeq) {
                rawCard(for: rawSeq)
            }
            if row.hasOpenCard {
                Text("在对话里等你确认（30 分钟内有效）")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.amber)
            } else {
                HStack(spacing: 6) {
                    Button {
                        model.acceptProposal(row.id)
                    } label: {
                        primaryButton("接受")
                    }
                    .buttonStyle(.plain)
                    .disabled(frozen)
                    .opacity(frozen ? 0.45 : 1)
                    .help("接受这条修订并生效")
                    .accessibilityLabel("接受修订：\(row.summary)")
                    Button {
                        confirmDialog = ZConfirmDialog(
                            title: "拒绝这条修订？",
                            message: "\(row.summary)\n拒绝后不会生效，记录留在修订历史里。",
                            confirmTitle: "拒绝",
                            action: { confirmDialog = nil; model.rejectProposal(row.id) }
                        )
                    } label: {
                        ghostButton("拒绝")
                    }
                    .buttonStyle(.plain)
                    .disabled(frozen)
                    .opacity(frozen ? 0.45 : 1)
                    .help("拒绝这条修订（写一条 growth(reject)）")
                    .accessibilityLabel("拒绝修订：\(row.summary)")
                    Spacer(minLength: 0)
                }
            }
            if frozen {
                Text("成长已冻结：先解冻再审")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.amber)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.amber.opacity(0.45), lineWidth: 1)
        )
    }

    private func revisionHistoryRow(_ row: RevisionProposalRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                tag(row.label, color: ZTheme.ink2)
                Text(row.summary)
                    .font(ZTheme.sans(11.5))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                tag(historyStatusLabel(row.status), color: historyStatusColor(row.status))
            }
            HStack(spacing: 6) {
                if let reason = historyReasonLabel(row.decidedReason) {
                    Text(reason)
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                }
                if let seq = row.decidedSeq {
                    Text("决定于 seq \(seq)")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                }
                Spacer(minLength: 0)
            }
            evidenceLine(row.evidence)
            if let rawSeq, row.evidence.contains(rawSeq) {
                rawCard(for: rawSeq)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func historyStatusLabel(_ status: String) -> String {
        switch status {
        case "accepted": return "已接受"
        case "rejected": return "已拒绝"
        case "expired": return "已过期"
        default: return status
        }
    }

    private func historyStatusColor(_ status: String) -> Color {
        switch status {
        case "accepted": return ZTheme.ink2
        case "rejected": return ZTheme.muted
        case "expired": return ZTheme.muted
        default: return ZTheme.muted
        }
    }

    private func historyReasonLabel(_ reason: String?) -> String? {
        guard let reason, !reason.isEmpty else { return nil }
        switch reason {
        case "budget": return "原因：超预算"
        case "expired": return "原因：7 天无人处理"
        case "user_rejected": return nil
        default:
            if reason.hasPrefix("drift_probe") { return "原因：漂移探针冻结" }
            return "原因：\(reason)"
        }
    }

    private func questionLedgerRow(_ row: QuestionLedgerRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Text(row.question)
                    .font(ZTheme.sans(11.5))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                tag(row.stateLabel, color: questionStateColor(row.state))
            }
            if let answer = row.answerSummary, !answer.isEmpty {
                Text("你答：\(answer)")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func questionStateColor(_ state: QuestionLedgerRow.State) -> Color {
        switch state {
        case .pending: return ZTheme.amber
        case .answered: return ZTheme.ink2
        case .expired: return ZTheme.muted
        }
    }

    private func monthDaySuffix(_ iso: String?) -> String {
        guard let iso, iso.count >= 10 else { return "" }
        let chars = Array(iso)
        return " · \(String(chars[5..<10]))"
    }

    private func userModelCard(_ row: UserModelFactRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(row.statement)
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            HStack(spacing: 6) {
                Text(row.sourceLabel)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                Text(row.confidenceLabel)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                tag(userModelValidityText(row), color: validityColor(row))
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Button {
                    correctFactID = row.factID
                    correctText = row.statement
                } label: {
                    ghostButton("纠正")
                }
                .buttonStyle(.plain)
                .help("改成你现在的说法（写一条 correction）")
                if row.weight < 0.9 || row.origin != "user_said" {
                    Button {
                        confirmDialog = ZConfirmDialog(
                            title: promoteButtonConfirm(row),
                            message: promoteButtonMessage(row),
                            confirmTitle: promoteButtonLabel(row),
                            destructive: false,
                            action: { confirmDialog = nil; model.promoteFact(row.factID) }
                        )
                    } label: {
                        ghostButton(promoteButtonLabel(row), color: ZTheme.green)
                    }
                    .buttonStyle(.plain)
                    .help(promoteButtonHelp(row))
                    .accessibilityLabel("\(promoteButtonLabel(row))：\(row.statement)")
                }
                Button {
                    confirmDialog = ZConfirmDialog(
                        title: "降权这条记忆？",
                        message: "它还在，只是以后更少被想起。",
                        confirmTitle: "降权",
                        action: { confirmDialog = nil; model.demoteFact(row.factID) }
                    )
                } label: {
                    ghostButton("降权")
                }
                .buttonStyle(.plain)
                .help("降权（写一条 forget(demote)）")
                Button {
                    confirmDialog = ZConfirmDialog(
                        title: "从记忆里删除？",
                        message: "删除只是不再记得，原文仍在账本；要抹掉原文用 mangozctl scrub。",
                        confirmTitle: "删除",
                        action: { confirmDialog = nil; model.deleteMemory(row.factID) }
                    )
                } label: {
                    ghostButton("删除")
                }
                .buttonStyle(.plain)
                .help("软删这条记忆（写一条 forget(delete)）")
                Spacer(minLength: 0)
            }
            if correctFactID == row.factID {
                factCorrectionEditor(row.factID)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    /// 推断条被降权后，有效期标签不能把 `inference` 来源吃掉（否则「确认」按钮来源不明）。
    private func userModelValidityText(_ row: UserModelFactRow) -> String {
        row.isInference && row.isDemoted ? "推断 · 已降权" : row.validityLabel
    }

    /// 按钮文案跟卡面显示一致：只有「推断 · 待确认」才叫「确认」；已降权 / 其它都叫「提权」。
    private func promoteButtonLabel(_ row: UserModelFactRow) -> String {
        row.isInference && !row.isDemoted ? "确认" : "提权"
    }

    private func promoteButtonHelp(_ row: UserModelFactRow) -> String {
        row.isInference && !row.isDemoted
            ? "确认这条推断（写一条 correction，成为你说过的话，权重 1.0）"
            : "提权（写一条 correction：成为你说过的话，权重 1.0）"
    }

    private func promoteButtonConfirm(_ row: UserModelFactRow) -> String {
        row.isInference && !row.isDemoted ? "确认这条推断？" : "提权这条记忆？"
    }

    private func promoteButtonMessage(_ row: UserModelFactRow) -> String {
        row.isInference && !row.isDemoted
            ? "它会成为你说过的话，权重回到 1.0；旧条留在账本里，标为已替代。"
            : "它会成为你说过的话，权重回到 1.0；旧条留在账本里，标为已替代。"
    }

    private func validityColor(_ row: UserModelFactRow) -> Color {
        switch userModelValidityText(row) {
        case "已降权", "推断 · 已降权": return ZTheme.rose
        case "推断 · 待确认": return ZTheme.amber
        case "长期有效": return ZTheme.ink2
        default: return ZTheme.muted
        }
    }

    // MARK: - 习惯（原「程序」；2026-12-29 起为「用户模型」页内第 4 段）

    @ViewBuilder
    private var proceduresContent: some View {
        sectionHeader(ProceduresBoard.heading, subtitle: ProceduresBoard.subtitle)
        if model.proceduresBoard.isEmpty {
            emptyState(ProceduresBoard.emptyNotice)
        } else {
            ForEach(model.proceduresBoard.procedures, id: \.id) { card in
                procedureCard(card)
            }
        }
        sectionFooter(ProceduresBoard.footer)
    }

    /// 习惯卡（2026-12-29 加用户操作）：底部「修改」进入内联编辑（名称 / 何时用 / 步骤一行一条），
    /// 「移除」二次确认后写 `forget(delete)`（软删，原文仍在账本）。
    private func procedureCard(_ card: ProcedureCard) -> some View {
        let editing = editingProcedureID == card.id
        return VStack(alignment: .leading, spacing: 5) {
            Text(card.name)
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            if !card.whenToUse.isEmpty {
                Text(card.whenToUse)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !card.steps.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(card.steps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(step)")
                            .font(ZTheme.mono(9.5))
                            .foregroundStyle(ZTheme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 1)
            }
            if let sourceLabel = card.sourceLabel {
                Text(sourceLabel)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            }
            HStack(spacing: 6) {
                Button {
                    beginProcedureEdit(card)
                } label: {
                    ghostButton("修改")
                }
                .buttonStyle(.plain)
                .help("改名 / 改什么时候用 / 改步骤（写一条 procedural_edit）")
                .accessibilityLabel("修改习惯：\(card.name)")
                Button {
                    confirmDialog = ZConfirmDialog(
                        title: "移除这个习惯？",
                        message: "移除后她不再按这套步骤做事；原文仍在账本。",
                        confirmTitle: "移除",
                        action: {
                            confirmDialog = nil
                            editingProcedureID = nil
                            model.deleteMemory(card.id)
                        }
                    )
                } label: {
                    ghostButton("移除")
                }
                .buttonStyle(.plain)
                .help("软删这条习惯（写一条 forget(delete)）")
                .accessibilityLabel("移除习惯：\(card.name)")
                Spacer(minLength: 0)
            }
            if editing {
                procedureEditor(card)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func beginProcedureEdit(_ card: ProcedureCard) {
        editingProcedureID = card.id
        procedureNameDraft = card.name
        procedureWhenDraft = card.whenToUse
        procedureStepsDraft = card.steps.joined(separator: "\n")
    }

    private func procedureEditor(_ card: ProcedureCard) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            procedureField("习惯名", text: $procedureNameDraft)
            procedureField("什么时候用", text: $procedureWhenDraft)
            VStack(alignment: .leading, spacing: 2) {
                Text("步骤（一行一步）")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                TextEditor(text: $procedureStepsDraft)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .frame(height: 72)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(ZTheme.line, lineWidth: 1)
                    )
            }
            HStack(spacing: 6) {
                let trimmedName = procedureNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                Button {
                    let name = trimmedName
                    guard !name.isEmpty else { return }
                    let steps = procedureStepsDraft
                        .split(whereSeparator: \.isNewline)
                        .map { String($0).trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let when = procedureWhenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    editingProcedureID = nil
                    model.updateProcedure(id: card.id, name: name, whenToUse: when, steps: steps)
                } label: {
                    primaryButton("保存")
                }
                .buttonStyle(.plain)
                .disabled(trimmedName.isEmpty)
                .help(trimmedName.isEmpty ? "习惯名不能为空" : "保存修改（写一条 procedural_edit）")
                .accessibilityLabel("保存习惯修改")
                Button {
                    editingProcedureID = nil
                } label: {
                    ghostButton("取消")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消修改习惯")
                Spacer(minLength: 0)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.lineSoft.opacity(0.45))
        )
    }

    private func procedureField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(ZTheme.sans(10.5))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
    }

    // MARK: - 自记（P11：她的自记 + 自唤醒；只读，自唤醒可取消）

    private var selfNotesSection: some View {
        let board = model.selfNotesBoard
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                sectionHeader(SelfNotesBoard.heading, subtitle: SelfNotesBoard.subtitle)
                if board.isEmpty {
                    emptyState(SelfNotesBoard.emptyNotice)
                } else {
                    if board.open.isEmpty {
                        emptyState(SelfNotesBoard.openEmpty)
                    } else {
                        groupHeader("\(SelfNotesBoard.openHeading) \(board.open.count)")
                        ForEach(board.open, id: \.id) { card in
                            selfNoteCard(card)
                        }
                    }
                }

                selfWakeSection

                if !board.closed.isEmpty {
                    groupHeader("\(SelfNotesBoard.closedHeading) \(board.closed.count)")
                    ForEach(board.closed, id: \.id) { card in
                        selfNoteCard(card)
                    }
                }
                sectionFooter(SelfNotesBoard.footer)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(ZTheme.paper)
    }

    private func selfNoteCard(_ card: SelfNoteCard) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                tag(card.kindLabel, color: card.isOpen ? ZTheme.green : ZTheme.ink2)
                if let status = card.statusLabel {
                    tag(status, color: ZTheme.muted)
                }
                Spacer(minLength: 4)
                if let created = card.createdLabel, !created.isEmpty {
                    Text(created)
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                }
            }
            Text(card.text)
                .font(ZTheme.sans(11))
                .foregroundStyle(ZTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if card.expireLabel != nil || card.sourceLabel != nil {
                HStack(spacing: 8) {
                    if let expire = card.expireLabel {
                        Text(expire)
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                    }
                    if let source = card.sourceLabel {
                        Text(source)
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private var selfWakeSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionHeader(
                "自唤醒",
                subtitle: "今日已受理 \(model.selfWakeUsedToday) / \(WakeLimits.selfWakeDailyLimit) · 她自己定的醒来时间"
            )
            if model.armedWakes.isEmpty {
                emptyState("还没有约下的自唤醒")
            } else {
                ForEach(model.armedWakes, id: \.id) { wake in
                    selfWakeRow(wake)
                }
            }
            sectionFooter("取消不影响自记；设置 → 记忆与成长里也能取消。")
        }
        .padding(.top, 2)
    }

    private func selfWakeRow(_ wake: ProjectedWake) -> some View {
        let isSelfNote = wake.ownerKind == WakeOwnerKind.selfNote.rawValue
        let because = wake.because.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = because.count > 18 ? String(because.prefix(18)) + "…" : because
        var helpParts = [because.isEmpty ? "没写理由" : because]
        let check = wake.check.trimmingCharacters(in: .whitespacesAndNewlines)
        if !check.isEmpty { helpParts.append("检查：\(check)") }
        if let text = model.selfNoteText(id: wake.selfNoteID), !text.isEmpty {
            helpParts.append("自记：\(text)")
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(Self.selfWakeTimeLabel(wake.dueAt))
                    .font(ZTheme.mono(10, .semibold))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize()
                tag(isSelfNote ? "自记" : "承诺", color: isSelfNote ? ZTheme.green : ZTheme.ink2)
                Spacer(minLength: 4)
                Button {
                    model.cancelArmedWake(id: wake.id)
                } label: {
                    ghostButton("取消", color: ZTheme.ink2)
                }
                .buttonStyle(.plain)
                .help(isSelfNote ? "取消这条自唤醒（不影响自记）" : "取消这条自唤醒")
                .accessibilityLabel("取消自唤醒")
            }
            Text(short.isEmpty ? "没写理由" : short)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .help(helpParts.joined(separator: "\n"))
    }

    /// 自唤醒时间（今日 `HH:mm`；明日 `明天 HH:mm`；更远 `MM-dd HH:mm`）。
    private static func selfWakeTimeLabel(_ iso: String, now: Date = Date()) -> String {
        guard let date = Timestamp.parse(iso) else { return iso }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        let clock = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return clock }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return "明天 \(clock)"
        }
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

}
