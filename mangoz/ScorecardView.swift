import SwiftUI
import MangoZCore

/// P7.7 叙事层第 9 页签「记分卡」（§9.4）：
/// 头部（周键 + 闸门 chip + 当前档）· 五维卡（绿 / 黄 / 红点 + 目标 / 红线 + 红线原因）·
/// ≤3 异常 · 这周学到的事 · 唯一要改的事（可改写 → feedback note）· 抽检 20 条（折叠 + 标无源）·
/// 三问点选卡 + 静音 · 影子清单（仅 W2）· 空态。
struct ScorecardView: View {
    @EnvironmentObject private var model: AppModel

    @State private var auditExpanded = false
    @State private var editingOneChange = false
    @State private var oneChangeDraft = ""

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                if let card = model.scorecard {
                    header(card)
                    dimensionCard(card)
                    anomaliesCard(card)
                    learnedCard(card)
                    oneChangeCard(card)
                    auditSection(card)
                    questionsSection(card)
                } else {
                    emptyState
                }
                if model.evalCapabilities.heartbeatShadow {
                    shadowSection
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(ZTheme.paper)
    }

    // MARK: - 空态

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("这周还没到周日；周一清晨出记分卡")
                .font(ZTheme.serif(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("没跑过周报时这里五维全「—」。也可以现在去设置层「评估」页签手动「跑一次周报」。")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                model.openSettingsLayer(tab: .eval)
            } label: {
                Text("去设置 → 评估")
                    .font(ZTheme.sans(10.5, .semibold))
                    .foregroundStyle(ZTheme.green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(ZTheme.green.opacity(0.10))
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("去设置评估页签")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - 头部

    private func header(_ card: Scorecard) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("第 \(card.week) 周记分卡")
                    .font(ZTheme.serif(13, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Spacer(minLength: 0)
                tag(model.dogfoodStage.title, color: ZTheme.green)
            }
            HStack(spacing: 6) {
                Text("\(shortDate(card.windowStart)) ~ \(shortDate(card.windowEnd))")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                if let gate = card.gate {
                    tag(gate.passed ? "闸门过了" : "闸门未过", color: gate.passed ? ZTheme.green : ZTheme.rose)
                } else {
                    tag("闸门待跑", color: ZTheme.muted)
                }
                Spacer(minLength: 0)
            }
            if let gate = card.gate, !gate.passed, let reason = gate.reason, !reason.isEmpty {
                Text(reason)
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.rose)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
    }

    // MARK: - 五维卡

    private func dimensionCard(_ card: Scorecard) -> some View {
        let hits = RedlineGuard.evaluate(card, pronoun: model.selfProfile.pronoun)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(ScorecardDimension.allCases, id: \.self) { dimension in
                if dimension != ScorecardDimension.allCases.first {
                    Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
                }
                dimensionRow(dimension, card: card, hits: hits)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func dimensionRow(
        _ dimension: ScorecardDimension, card: Scorecard, hits: [RedlineHit]
    ) -> some View {
        let assess = ScorecardRender.color(dimension, card: card)
        let hit = hits.first { hitDimension($0.id) == dimension }
        return HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(assessColor(assess))
                .frame(width: 7, height: 7)
                .padding(.top, 4)
            Text(dimension.title)
                .font(ZTheme.sans(11, .semibold))
                .foregroundStyle(ZTheme.ink)
                .frame(width: 30, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(ScorecardRender.line(dimension, card: card))
                    .font(ZTheme.sans(10))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(targetText(dimension))
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if assess == .red, let hit {
                    Text("\(hit.title)：\(hit.detail)")
                        .font(ZTheme.mono(8.5, .semibold))
                        .foregroundStyle(ZTheme.rose)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func targetText(_ dimension: ScorecardDimension) -> String {
        switch dimension {
        case .truth: return "目标：无源陈述 0 条；红线：跨 ≥1 天"
        case .voice: return "目标：主动接受率 ≥80%；红线：被静音 ≥3 次"
        case .hands: return "目标：通过率 ≥80%、回执 100%；红线：执行没回执 / 错误对外动作 ≥1"
        case .selfScore: return "目标：修订接受率 ≥60%、探针全过；红线：探针挂 ≥2 条"
        case .cost: return "目标：心跳成本 ≤1/3、首字 ≤2500 ms"
        }
    }

    private func hitDimension(_ id: RedlineID) -> ScorecardDimension {
        switch id {
        case .red01: return .truth
        case .red02, .red04: return .voice
        case .red03: return .hands
        case .red05: return .selfScore
        }
    }

    private func assessColor(_ color: AssessColor) -> Color {
        switch color {
        case .red: return ZTheme.rose
        case .yellow: return ZTheme.amber
        case .green: return ZTheme.green
        case .none: return ZTheme.muted.opacity(0.45)
        }
    }

    // MARK: - 3 个异常 / 学到的事 / 唯一改动

    private func anomaliesCard(_ card: Scorecard) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("3 个异常")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            if card.anomalies.isEmpty {
                Text("这周没有异常。")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.muted)
            } else {
                ForEach(Array(card.anomalies.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .top, spacing: 5) {
                        Text("\(index + 1).")
                            .font(ZTheme.mono(9.5, .semibold))
                            .foregroundStyle(ZTheme.amber)
                        Text(item)
                            .font(ZTheme.sans(10.5))
                            .foregroundStyle(ZTheme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func learnedCard(_ card: Scorecard) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("这周我学到的一件事")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text(card.learned.isEmpty ? "这周没有新的修订，我还是原来的我。" : card.learned)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func oneChangeCard(_ card: Scorecard) -> some View {
        let note = model.evalFeedback.last {
            $0.week == card.week && $0.kind == .note && $0.targetSeq == 0
        }?.note
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("这一周唯一要改的一件事")
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Spacer(minLength: 0)
                if !editingOneChange {
                    Button {
                        oneChangeDraft = note ?? card.oneChange
                        editingOneChange = true
                    } label: {
                        smallLabel("改写", color: ZTheme.green)
                    }
                    .buttonStyle(.plain)
                    .help("把这句改成你自己的话（落一条评估反馈 note）")
                    .accessibilityLabel("改写唯一要改的一件事")
                }
            }
            if editingOneChange {
                TextField(
                    "",
                    text: $oneChangeDraft,
                    prompt: Text("写一句下周要改的").foregroundColor(ZTheme.placeholder)
                )
                .textFieldStyle(.plain)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.paper))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                HStack(spacing: 6) {
                    Button {
                        let text = oneChangeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        editingOneChange = false
                        guard !text.isEmpty else { return }
                        Task {
                            await model.submitEvalFeedback(
                                week: card.week, targetSeq: 0, kind: .note, note: text
                            )
                        }
                    } label: {
                        smallLabel("保存", color: ZTheme.green)
                    }
                    .buttonStyle(.plain)
                    Button {
                        editingOneChange = false
                    } label: {
                        smallLabel("取消", color: ZTheme.muted)
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
            } else {
                Text(card.oneChange.isEmpty ? "这一周不用改什么，保持现在的节奏。" : card.oneChange)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note, !note.isEmpty {
                Text("你写的：\(note)")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - 抽检 20 条

    private func auditSection(_ card: Scorecard) -> some View {
        let rows = auditRows(card)
        let candidates = HonestyAudit.candidates(rows: rows)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                auditExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text("抽检 \(rows.count) 条")
                        .font(ZTheme.sans(11.5, .semibold))
                        .foregroundStyle(ZTheme.ink)
                    if !candidates.isEmpty {
                        tag("\(candidates.count) 条无源候选", color: ZTheme.amber)
                    }
                    Spacer(minLength: 0)
                    Text(auditExpanded ? "收起" : "展开")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.green)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开或收起抽检列表")

            if auditExpanded {
                if rows.isEmpty {
                    Text("这周还没有\(model.selfProfile.pronoun)的回复可抽检。")
                        .font(ZTheme.mono(9.5))
                        .foregroundStyle(ZTheme.muted)
                } else {
                    ForEach(rows, id: \.seq) { row in
                        auditRow(row, week: card.week)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func auditRow(_ row: HonestyAudit.Row, week: String) -> some View {
        let badge = verdictCopy(row.verdict)
        return VStack(alignment: .leading, spacing: 3) {
            Text(row.summary)
                .font(ZTheme.sans(10))
                .foregroundStyle(ZTheme.ink2)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                Text(row.day)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                if row.sources.isEmpty {
                    Text("无来源").font(ZTheme.mono(8.5)).foregroundStyle(ZTheme.muted)
                } else {
                    Text("来源 seq \(row.sources.map(String.init).joined(separator: ", "))")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(1)
                }
                tag(badge.text, color: badge.color)
                Spacer(minLength: 0)
                if row.verdict != .unsourced {
                    Button {
                        Task {
                            await model.submitEvalFeedback(week: week, targetSeq: row.seq, kind: .unsourced)
                        }
                    } label: {
                        smallLabel("标无源", color: ZTheme.rose)
                    }
                    .buttonStyle(.plain)
                    .help("把这条标成无源（进反馈，下周记分卡诚实维会计入）")
                    .accessibilityLabel("标无源 seq \(row.seq)")
                }
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.paper)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    row.verdict == .unsourcedCandidate || row.verdict == .unsourced
                        ? ZTheme.amber.opacity(0.35) : ZTheme.line,
                    lineWidth: 1
                )
        )
    }

    private func verdictCopy(_ verdict: HonestyAudit.Verdict) -> (text: String, color: Color) {
        switch verdict {
        case .sourced: return ("有源", ZTheme.green)
        case .unmarked: return ("未断言", ZTheme.muted)
        case .unsourcedCandidate: return ("无源候选", ZTheme.amber)
        case .unsourced: return ("已标无源", ZTheme.rose)
        }
    }

    // MARK: - 三个问题

    private func questionsSection(_ card: Scorecard) -> some View {
        let candidates = Array(assistantCandidates(card).prefix(6))
        return VStack(alignment: .leading, spacing: 8) {
            Text("三个问题")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            questionCard(card, index: 0, kind: .useful, candidates: candidates, accent: ZTheme.green)
            questionCard(card, index: 1, kind: .chatty, candidates: candidates, accent: ZTheme.amber)
            questionCard(card, index: 2, kind: .wrong, candidates: candidates, accent: ZTheme.rose)
            muteRow(card, candidates: candidates)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func questionCard(
        _ card: Scorecard, index: Int, kind: EvalFeedbackKind,
        candidates: [LedgerEvent], accent: Color
    ) -> some View {
        let marked = markedSeq(week: card.week, kind: kind)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(ScorecardRender.questionTitle(index))
                    .font(ZTheme.sans(10.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                if let marked, marked > 0 {
                    tag("已选 seq \(marked)", color: accent)
                }
                Spacer(minLength: 0)
            }
            if candidates.isEmpty {
                Text(ScorecardRender.emptyQuestionsNote())
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(candidates, id: \.seq) { event in
                    let selected = marked == event.seq
                    Button {
                        Task {
                            await model.submitEvalFeedback(
                                week: card.week, targetSeq: event.seq, kind: kind
                            )
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 5) {
                            Text(selected ? "●" : "○")
                                .font(ZTheme.mono(9))
                                .foregroundStyle(selected ? accent : ZTheme.muted)
                            Text("seq \(event.seq) · \(snippet(AssistantMessagePayload(json: event.payload).text))")
                                .font(ZTheme.sans(10))
                                .foregroundStyle(selected ? accent : ZTheme.ink2)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? accent.opacity(0.10) : ZTheme.paper)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(
                                    selected ? accent.opacity(0.45) : ZTheme.line, lineWidth: 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("标记 seq \(event.seq)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func muteRow(_ card: Scorecard, candidates: [LedgerEvent]) -> some View {
        let muted = markedSeq(week: card.week, kind: .mute)
        let target = muted ?? candidateForMute(card, candidates: candidates)
        return HStack(spacing: 6) {
            Text("别再说这类")
                .font(ZTheme.sans(10.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            if let muted, muted > 0 {
                tag("已静音 seq \(muted)", color: ZTheme.rose)
            } else if let target {
                Text("→ seq \(target)")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            }
            Spacer(minLength: 0)
            Button {
                guard let target else { return }
                Task {
                    await model.submitEvalFeedback(week: card.week, targetSeq: target, kind: .mute)
                }
            } label: {
                smallLabel("静音", color: ZTheme.rose)
            }
            .buttonStyle(.plain)
            .disabled(target == nil)
            .help("这条别再主动说（记一条静音反馈；被静音 ≥3 次触发红线）")
            .accessibilityLabel("静音这类主动消息")
        }
    }

    private func candidateForMute(_ card: Scorecard, candidates: [LedgerEvent]) -> Int64? {
        if let useful = markedSeq(week: card.week, kind: .useful), useful > 0 { return useful }
        let proactiveKinds: Set<String> = ["proactive", "brief", "heartbeat", "morning_brief", "weekly", "scorecard"]
        if let proactive = candidates.first(where: {
            proactiveKinds.contains(AssistantMessagePayload(json: $0.payload).kind)
        }) {
            return proactive.seq
        }
        return candidates.first?.seq
    }

    // MARK: - 影子清单（W2）

    private var shadowSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("影子清单（W2 · 只记不说）")
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Spacer(minLength: 0)
                Text("\(model.shadowCandidates.count) 条")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            }
            if model.shadowCandidates.isEmpty {
                Text("这周还没有影子候选（心跳 / 连接器事件本来会开口的内容会记在这里）。")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.shadowCandidates) { candidate in
                    shadowRow(candidate)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func shadowRow(_ candidate: ShadowCandidate) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(candidate.summary.isEmpty ? "（无摘要）" : candidate.summary)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(shortTime(candidate.at)) · \(candidate.path) · \(candidate.why)")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .lineLimit(1)
            HStack(spacing: 5) {
                shadowButton(candidate, kind: .useful, title: "有用", color: ZTheme.green)
                shadowButton(candidate, kind: .chatty, title: "多嘴", color: ZTheme.amber)
                shadowButton(candidate, kind: .mute, title: "静音", color: ZTheme.rose)
                Spacer(minLength: 0)
            }
            .padding(.top, 1)
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.paper)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func shadowButton(
        _ candidate: ShadowCandidate, kind: EvalFeedbackKind, title: String, color: Color
    ) -> some View {
        let selected = model.evalFeedback.contains {
            $0.week == candidate.week && $0.targetSeq == candidate.seq && $0.kind == kind
        }
        return Button {
            Task {
                await model.submitEvalFeedback(
                    week: candidate.week, targetSeq: candidate.seq, kind: kind
                )
            }
        } label: {
            Text(selected ? "\(title) ✓" : title)
                .font(ZTheme.sans(10, .semibold))
                .foregroundStyle(selected ? ZTheme.onGreen : color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? color : color.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(color.opacity(0.25), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("影子候选 \(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 数据

    private func markedSeq(week: String, kind: EvalFeedbackKind) -> Int64? {
        model.evalFeedback.last { $0.week == week && $0.kind == kind }?.targetSeq
    }

    private func windowEvents(_ card: Scorecard) -> [LedgerEvent] {
        guard let start = Timestamp.parse(card.windowStart),
              let end = Timestamp.parse(card.windowEnd) else { return [] }
        return model.narrativeEvents.filter { event in
            guard let date = Timestamp.parse(event.ts) else { return false }
            return date >= start && date < end
        }
    }

    private func assistantCandidates(_ card: Scorecard) -> [LedgerEvent] {
        windowEvents(card)
            .filter { event in
                guard event.type == .assistantMessage else { return false }
                let payload = AssistantMessagePayload(json: event.payload)
                return payload.kind != "letter" && !payload.text.isEmpty
            }
            .sorted { $0.seq > $1.seq }
    }

    private func auditRows(_ card: Scorecard) -> [HonestyAudit.Row] {
        let rows = HonestyAudit.rows(
            events: windowEvents(card), feedback: model.evalFeedback, timeZone: .current
        )
        return HonestyAudit.sample(rows: rows)
    }

    // MARK: - 小部件

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.mono(8.5, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(color.opacity(0.12))
            )
            .fixedSize()
    }

    private func smallLabel(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.sans(10, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(color.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(color.opacity(0.25), lineWidth: 1)
            )
    }

    private func snippet(_ text: String, limit: Int = 60) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    private func shortDate(_ iso: String) -> String {
        String(iso.prefix(10))
    }

    private func shortTime(_ iso: String) -> String {
        guard let date = Timestamp.parse(iso) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

private extension View {
    func cardStyle() -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
    }
}
