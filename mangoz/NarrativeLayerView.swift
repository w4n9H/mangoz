import SwiftUI
import AppKit
import MangoZCore

/// P5.7 叙事层（M 的第二层，不新开窗）：`今天` / `承诺` / `朋友` / `状态` 四段 + 底部小字。
/// 只读为主：只有承诺操作 / 朋友事实菜单 / 设置开关 / 命令行才让账本多行。
struct NarrativeLayerView: View {
    @EnvironmentObject private var model: AppModel

    @State private var expandedGroups: Set<String> = []
    @State private var rawSeq: Int64?
    @State private var selectedPersonID: String?
    @State private var manageMode = false
    @State private var selectedCommitments: Set<String> = []
    @State private var rescheduleID: String?
    @State private var rescheduleText = ""
    @State private var correctFactID: String?
    @State private var correctText = ""
    @State private var confirmDialog: ConfirmDialog?

    private struct ConfirmDialog: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let confirmTitle: String
        let action: () -> Void
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            if let notice = model.narrativeNotice {
                noticeBar(notice)
            }
            Group {
                switch model.narrativeTab {
                case .today: todaySection
                case .commitments: commitmentsSection
                case .people: peopleSection
                case .states: statesSection
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .background(ZTheme.paper)
        .alert(item: $confirmDialog) { dialog in
            Alert(
                title: Text(dialog.title),
                message: Text(dialog.message),
                primaryButton: .destructive(Text(dialog.confirmTitle)) { dialog.action() },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    // MARK: - 顶部 / 底部

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(NarrativeTab.allCases, id: \.self) { tab in
                let selected = model.narrativeTab == tab
                Button {
                    model.setNarrativeTab(tab)
                    rawSeq = nil
                    selectedPersonID = nil
                    manageMode = false
                    selectedCommitments = []
                    rescheduleID = nil
                    correctFactID = nil
                } label: {
                    Text(tab.title)
                        .font(ZTheme.sans(11.5, selected ? .semibold : .regular))
                        .foregroundStyle(selected ? ZTheme.green : ZTheme.muted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(selected ? ZTheme.greenSoft : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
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
        Text("ESC 回对话 · 原文都在 ~/.mangoz/ledger")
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

    // MARK: - 今天（折叠事流）

    private var todaySection: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if model.narrativeDays.isEmpty {
                        emptyState("今天还没有过什么")
                    } else {
                        ForEach(model.narrativeDays, id: \.day) { day in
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
            // 默认贴底：LazyVStack 的底标在 onAppear 时尚未实例化，单靠 scrollTo 会落到中间
            .defaultScrollAnchor(.bottom)
            .scrollContentBackground(.hidden)
            .background(ZTheme.paper)
            .onAppear {
                DispatchQueue.main.async {
                    proxy.scrollTo("narrative-bottom", anchor: .bottom)
                }
            }
            .onChange(of: model.narrativeDays.count) { _, _ in
                DispatchQueue.main.async {
                    proxy.scrollTo("narrative-bottom", anchor: .bottom)
                }
            }
        }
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
                    Text(group.timeLabel)
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.muted)
                    Text(group.headline)
                        .font(ZTheme.sans(11, .medium))
                        .foregroundStyle(ZTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    if isWeekly { tag("周记", color: ZTheme.amber) }
                    Spacer(minLength: 0)
                    if let range = group.seqRange {
                        Text(range.lowerBound == range.upperBound
                             ? "seq \(range.lowerBound)"
                             : "seq \(range.lowerBound)-\(range.upperBound)")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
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
                .strokeBorder(isWeekly ? ZTheme.amber.opacity(0.6) : ZTheme.line, lineWidth: 1)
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
                        .foregroundStyle(ZTheme.green)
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
                                ghostButton("管理")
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
                        tag(card.kindLabel, color: ZTheme.green)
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
                        primaryButton("完成")
                    }
                    .buttonStyle(.plain)
                    .help("标为已兑现")
                    Button {
                        confirmDialog = ConfirmDialog(
                            title: "放弃这条承诺？",
                            message: "「\(card.title)」会进「已放弃」；之后不再提醒。",
                            confirmTitle: "放弃",
                            action: { model.dropCommitment(card.id) }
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
                primaryButton("确定")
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
        confirmDialog = ConfirmDialog(
            title: "放弃所选的 \(ids.count) 条承诺？",
            message: "它们会进「已放弃」；之后不再提醒。",
            confirmTitle: "放弃所选",
            action: {
                model.dropCommitments(ids)
                manageMode = false
                selectedCommitments = []
            }
        )
    }

    // MARK: - 朋友

    private var peopleSection: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                if model.peopleBoard.hidden {
                    emptyState(PeopleBoard.hiddenNotice)
                    Text("去设置里重新显示")
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.muted)
                } else if let id = selectedPersonID,
                          let card = model.peopleBoard.people.first(where: { $0.id == id }) {
                    personDetail(card)
                } else {
                    if model.peopleBoard.people.isEmpty {
                        emptyState("朋友抽屉还是空的")
                    } else {
                        ForEach(model.peopleBoard.people, id: \.id) { card in
                            personRow(card)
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
                                tag(privacy, color: ZTheme.rose)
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
                Button("隐藏这个人") {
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
                    tag(privacy, color: ZTheme.rose)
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
                            color: row.isInference ? ZTheme.amber : ZTheme.green
                        )
                    }
                    HStack(spacing: 6) {
                        Text("seq \(row.seq)")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.green)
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
                        confirmDialog = ConfirmDialog(
                            title: "降权这条记忆？",
                            message: "它还在，只是以后更少被想起。",
                            confirmTitle: "降权",
                            action: { model.demoteFact(row.factID) }
                        )
                    }
                    Button("失效") {
                        confirmDialog = ConfirmDialog(
                            title: "让这条记忆失效？",
                            message: "以后不再参与回忆；原句仍在账本。",
                            confirmTitle: "失效",
                            action: { model.expireMemory(row.factID) }
                        )
                    }
                    Button("删除") {
                        confirmDialog = ConfirmDialog(
                            title: "从记忆里删除？",
                            message: "删除只是不再记得，原文仍在账本；要抹掉原文用 mangozctl scrub。",
                            confirmTitle: "删除",
                            action: { model.deleteMemory(row.factID) }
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
                        model.correctFact(row.factID, statement: text)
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

    // MARK: - 状态

    private var statesSection: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(StatusPageKind.allCases, id: \.self) { kind in
                    statusCard(kind)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(ZTheme.paper)
    }

    private var statusContext: StatusPageContext {
        let summary = model.reconcileSummary
        return StatusPageContext(
            hours: summary?.absenceHours,
            catchUpCount: summary?.total
        )
    }

    private func statusCard(_ kind: StatusPageKind) -> some View {
        let copy = StatusPages.render(kind, context: statusContext)
        let live = model.liveStatusKinds.contains(kind)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(copy.title)
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                if live {
                    tag("当前", color: ZTheme.amber)
                }
                Spacer(minLength: 0)
            }
            Text(copy.body)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Text("下一步：" + copy.nextSteps.joined(separator: " · "))
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(live ? ZTheme.amber.opacity(0.5) : ZTheme.line, lineWidth: 1)
        )
    }
}
