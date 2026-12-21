import SwiftUI
import MangoZCore

/// P3.8：「工作账单」弹窗内容——顶部摘要 + 思考原文（仅内存）+ 可滚动的工具调用明细。
/// 数据源：账本按回合折出的 `TurnBill` + `AppModel` 内存里的实时计数 / 思考原文（运行中实时长出）。
struct WorkBillView: View {
    @EnvironmentObject private var model: AppModel
    /// P3.8：思考原文单独观察（M 时间流不因思考增量重算）
    @EnvironmentObject private var reasoningStore: LiveReasoningStore
    let turn: String

    @State private var failedOnly = false
    @State private var expanded: Set<Int64> = []

    private var bill: TurnBill? {
        ToolFeed.bill(turn: turn, events: model.feedEvents)
    }

    private var live: LiveActivity? {
        guard let live = model.liveActivity, live.turn == turn else { return nil }
        return live
    }

    private var thinkingCount: Int? {
        if let live, live.thinkingCount > 0 {
            return max(live.thinkingCount, bill?.thinkingCount ?? 0)
        }
        return bill?.thinkingCount
    }

    private var toolCount: Int {
        max(live?.toolCount ?? 0, bill?.toolCount ?? 0)
    }

    private var failedCount: Int {
        bill?.failedCount ?? 0
    }

    private var allRows: [ToolFeedRow] {
        bill?.rows ?? []
    }

    private var rows: [ToolFeedRow] {
        failedOnly ? allRows.filter(\.failed) : allRows
    }

    private var reasoning: String? {
        guard reasoningStore.turn == turn,
              !reasoningStore.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return reasoningStore.text
    }

    private var isRunning: Bool {
        model.isWriting && model.liveTurnID == turn
    }

    private var timeRange: String {
        guard let bill else { return "" }
        let start = TimeText.hhmm(fromISO: bill.startedAt)
        let end = TimeText.hhmm(fromISO: bill.endedAt)
        if start.isEmpty { return "" }
        if end.isEmpty || end == start { return start }
        return "\(start)–\(end)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(ZTheme.lineSoft)
            summaryBar
                .padding(.top, 12)
                .padding(.horizontal, 20)

            if let reasoning {
                reasoningBlock(reasoning)
                    .padding(.top, 12)
                    .padding(.horizontal, 20)
            }

            filterBar
                .padding(.top, 12)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)

            Divider().overlay(ZTheme.lineSoft)

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if rows.isEmpty {
                        Text(emptyText)
                            .font(ZTheme.sans(11))
                            .foregroundStyle(ZTheme.muted)
                            .padding(.vertical, 18)
                    } else {
                        ForEach(rows, id: \.seq) { row in
                            rowView(row)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 360, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity, alignment: .topLeading)
        .background(ZTheme.paper)
    }

    private var emptyText: String {
        if failedOnly { return "没有失败的调用" }
        if isRunning { return "还没有工具调用…" }
        return "这次没有工具调用"
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("工作账单")
                .font(ZTheme.sans(15, .semibold))
                .foregroundStyle(ZTheme.ink)
            if isRunning {
                Text("进行中")
                    .font(ZTheme.mono(9, .medium))
                    .foregroundStyle(ZTheme.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ZTheme.greenSoft)
                    )
            }
            Spacer(minLength: 8)
            if !timeRange.isEmpty {
                Text(timeRange)
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private var summaryBar: some View {
        HStack(spacing: 8) {
            if let thinkingCount {
                chip("思考 \(thinkingCount) 次", color: ZTheme.ink2)
            }
            chip("工具调用 \(toolCount) 次", color: ZTheme.ink2)
            if failedCount > 0 {
                chip("失败 \(failedCount)", color: ZTheme.amber)
            }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.mono(10, .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(hex: 0x14171E, opacity: 0.05))
            )
    }

    private func reasoningBlock(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("思考原文 · 只在这次回复里看得到，不存档")
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
            ScrollView(.vertical) {
                Text(text)
                    .font(ZTheme.mono(10.5))
                    .foregroundStyle(ZTheme.ink2)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .frame(maxHeight: 140)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0x14171E, opacity: 0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ZTheme.lineSoft, lineWidth: 1)
            )
        }
    }

    private var filterBar: some View {
        HStack(spacing: 14) {
            filterTab("全部", count: allRows.count, selected: !failedOnly) {
                failedOnly = false
            }
            filterTab("只看失败", count: failedCount, selected: failedOnly) {
                failedOnly = true
            }
            Spacer(minLength: 0)
        }
    }

    private func filterTab(
        _ title: String, count: Int, selected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(ZTheme.sans(11, selected ? .semibold : .regular))
                    .foregroundStyle(selected ? ZTheme.ink : ZTheme.muted)
                Text("\(count)")
                    .font(ZTheme.mono(9.5, .medium))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.bottom, 3)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(selected ? ZTheme.green : Color.clear)
                    .frame(height: 1.5)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) \(count)")
    }

    // MARK: - 调用明细行

    private func rowView(_ row: ToolFeedRow) -> some View {
        let detail = row.detailText
        let isExpanded = expanded.contains(row.seq)
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                guard !detail.isEmpty else { return }
                if isExpanded {
                    expanded.remove(row.seq)
                } else {
                    expanded.insert(row.seq)
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !detail.isEmpty {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 7, weight: .semibold))
                            .foregroundStyle(ZTheme.muted.opacity(0.8))
                            .frame(width: 9, alignment: .center)
                    } else {
                        Color.clear.frame(width: 9, height: 1)
                    }
                    if row.failed {
                        Text(row.message ?? row.title)
                            .font(ZTheme.sans(11, .medium))
                            .foregroundStyle(ZTheme.amber)
                            .lineLimit(isExpanded ? nil : 3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(row.title)
                            .font(ZTheme.mono(11))
                            .foregroundStyle(row.inFlight ? ZTheme.ink2 : ZTheme.muted)
                            .lineLimit(isExpanded ? nil : 3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            .disabled(detail.isEmpty)
            .help(detail.isEmpty ? row.title : "点开看参数与结果")
            .accessibilityLabel(row.title)

            if row.failed, !detail.isEmpty {
                Text(isExpanded ? "收起" : "看详情")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .padding(.leading, 15)
            }
            if isExpanded, !detail.isEmpty {
                Text(detail)
                    .font(ZTheme.mono(10))
                    .foregroundStyle(ZTheme.ink2)
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hex: 0x14171E, opacity: 0.035))
                    )
                    .padding(.leading, 15)
            }
            if let blob = row.blob {
                MessageBlobView(ref: blob, root: model.dataRoot, reloadToken: model.feedEvents.count)
                    .padding(.leading, 15)
            }
        }
    }
}
