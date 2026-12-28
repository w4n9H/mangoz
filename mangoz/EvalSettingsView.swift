import SwiftUI
import MangoZCore

/// P7.7 设置层「评估」页签（§9.3）：
/// 狗粮档选择 + 该档能力开关说明 · 本周闸门摘要（`GateReport`）·「跑一次周报」· 红线降级横幅 +「恢复默认」。
/// 视觉与设置层其余分类一致：紧凑行 / 卡片（9pt 圆角、9/7 内边距、8 号标签、9.5 号按钮）。
struct EvalSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var dialog: ZConfirmDialog?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("评估与狗粮档")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("狗粮档决定这一周\(model.selfProfile.pronoun)能用哪些能力；周报周一清晨自动跑，也可以手动跑一次。")
                .font(ZTheme.sans(9.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)

            if let notice = model.evalNotice {
                noticeBar(notice)
                    .padding(.top, 6)
            }

            stageBlock
                .padding(.top, 10)
            capabilityBlock
                .padding(.top, 10)
            gateBlock
                .padding(.top, 10)
            runBlock
                .padding(.top, 8)
            if !model.activeEvalPolicy.isEmpty {
                redlineBanner
                    .padding(.top, 10)
            }
            scorecardLink
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - 狗粮档

    private var stageBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("狗粮档")
                .font(ZTheme.sans(11, .semibold))
                .foregroundStyle(ZTheme.ink)
            ForEach(DogfoodProfile.allCases, id: \.self) { stage in
                stageRow(stage)
            }
        }
    }

    private func stageRow(_ stage: DogfoodProfile) -> some View {
        let selected = model.dogfoodStage == stage
        return Button {
            guard !selected else { return }
            Task { await model.setDogfoodStage(stage) }
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Circle()
                    .strokeBorder(selected ? ZTheme.green : ZTheme.line, lineWidth: selected ? 3.5 : 1)
                    .frame(width: 10, height: 10)
                    .padding(.top, 1.5)
                VStack(alignment: .leading, spacing: 0) {
                    Text(stage.title)
                        .font(ZTheme.sans(10.5, .semibold))
                        .foregroundStyle(selected ? ZTheme.green : ZTheme.ink)
                    Text(stage.summary)
                        .font(ZTheme.mono(8))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? ZTheme.green.opacity(0.07) : ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("切到 \(stage.title)（写一条 system(eval profile)，即时生效）")
        .accessibilityLabel("狗粮档 \(stage.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var capabilityBlock: some View {
        let caps = model.evalCapabilities
        let rows: [(String, Bool)] = [
            ("连接器读", caps.connectorRead),
            ("连接器写 / 订阅", caps.connectorWrite),
            ("心跳", caps.heartbeat),
            ("影子心跳（只记不说）", caps.heartbeatShadow),
            ("清晨简报", caps.morningBrief),
            ("自定唤醒", caps.selfScheduledWake),
            ("承诺抽屉", caps.promiseDrawer),
            ("周记", caps.weeklyReview),
            ("夜间提案", caps.nightlyProposals),
            ("成长修订", caps.revisionTools),
            ("关系页签", caps.friendDrawer),
            ("记分卡", caps.scorecard),
            ("记分卡送报", caps.deliverScorecard),
        ]
        return VStack(alignment: .leading, spacing: 4) {
            Text("这一档的开关（\(model.dogfoodStage.title)）")
                .font(ZTheme.sans(10.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            LazyVGrid(
                columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                alignment: .leading, spacing: 3
            ) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    HStack(spacing: 3) {
                        Text(row.1 ? "开" : "关")
                            .font(ZTheme.mono(7.5, .semibold))
                            .foregroundStyle(row.1 ? ZTheme.green : ZTheme.muted)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 0.5)
                            .background(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill((row.1 ? ZTheme.green : ZTheme.muted).opacity(0.12))
                            )
                        Text(row.0)
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(row.1 ? ZTheme.ink2 : ZTheme.muted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
        }
    }

    // MARK: - 本周闸门摘要

    private var gateBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("本周闸门摘要")
                .font(ZTheme.sans(10.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            if let card = model.scorecard, let gate = card.gate {
                HStack(spacing: 5) {
                    Text("第 \(gate.week) 周 · \(gate.stage.title)")
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.ink2)
                    tag(gate.passed ? "过" : "未过", color: gate.passed ? ZTheme.green : ZTheme.rose)
                    Spacer(minLength: 0)
                }
                if let reason = gate.reason, !reason.isEmpty {
                    Text(reason)
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(gate.passed ? ZTheme.muted : ZTheme.rose)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(gate.checks, id: \.key) { check in
                    gateCheckRow(check)
                }
            } else if let card = model.scorecard {
                Text("第 \(card.week) 周记分卡没有闸门（重新跑一次周报）")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            } else {
                Text("周报还没跑过；周一清晨自动跑，也可以现在「跑一次周报」。")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func gateCheckRow(_ check: GateCheck) -> some View {
        let pending = !check.passed && check.detail.contains("未评估")
        let badgeText: String = pending ? "待下周" : (check.passed ? "过" : "未过")
        let badgeColor: Color = pending ? ZTheme.amber : (check.passed ? ZTheme.green : ZTheme.rose)
        return HStack(alignment: .top, spacing: 5) {
            Text(badgeText)
                .font(ZTheme.mono(7.5, .semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 3.5)
                .padding(.vertical, 0.5)
                .background(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(badgeColor.opacity(0.12))
                )
                .frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text("\(check.label)：\(check.value)")
                    .font(ZTheme.sans(10))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if !check.detail.isEmpty {
                    Text(check.detail)
                        .font(ZTheme.mono(8))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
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

    // MARK: - 跑一次周报

    private var runBlock: some View {
        HStack(spacing: 6) {
            Button {
                Task { await model.runScorecard(force: true) }
            } label: {
                Text(model.scorecardRunning ? "正在算…" : "跑一次周报")
                    .font(ZTheme.sans(9.5, .semibold))
                    .foregroundStyle(ZTheme.onGreen)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(model.scorecardRunning ? ZTheme.green.opacity(0.5) : ZTheme.green)
                    )
            }
            .buttonStyle(.plain)
            .disabled(model.scorecardRunning)
            .fixedSize()
            .help("手动重算上一完整 ISO 周的记分卡（同周幂等，红线动作不重复）")
            .accessibilityLabel("跑一次周报")

            if let card = model.scorecard {
                Text("最近周报：第 \(card.week) 周")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 红线降级横幅

    private var redlineBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text("红线降级进行中")
                    .font(ZTheme.sans(10.5, .semibold))
                    .foregroundStyle(ZTheme.rose)
                Spacer(minLength: 0)
            }
            Text(policySummary(model.activeEvalPolicy))
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if !model.evalRedlines.isEmpty {
                ForEach(Array(model.evalRedlines.suffix(3).enumerated()), id: \.offset) { _, record in
                    Text("第 \(record.week) 周 · \(record.id) · \(record.action)")
                        .font(ZTheme.mono(8))
                        .foregroundStyle(ZTheme.muted)
                }
            }
            Text("降级不是惩罚，是回到上一个安全版本；恢复默认只清 policy，不改 onboarding 答案。")
                .font(ZTheme.mono(8))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                dialog = ZConfirmDialog(
                    title: "恢复默认？",
                    message: "会清空红线降级（暂停主动开口 / 静默覆盖 / 日上限减半），回到关系初始里的偏好；红线记录保留在账本。",
                    confirmTitle: "恢复默认",
                    destructive: true,
                    action: {
                        dialog = nil
                        Task { await model.restoreEvalPolicy() }
                    }
                )
            } label: {
                Text("恢复默认")
                    .font(ZTheme.sans(9.5, .semibold))
                    .foregroundStyle(ZTheme.rose)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(ZTheme.rose.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(ZTheme.rose.opacity(0.25), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("清空红线降级 policy")
            .accessibilityLabel("恢复默认")
            .padding(.top, 1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(ZTheme.rose.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.rose.opacity(0.35), lineWidth: 1)
        )
    }

    private func policySummary(_ policy: EvalPolicy) -> String {
        var parts: [String] = []
        if let until = policy.proactivePausedUntil {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .current
            formatter.dateFormat = "MM-dd HH:mm"
            parts.append("主动开口暂停至 \(formatter.string(from: until))")
        }
        if let start = policy.quietStart, let end = policy.quietEnd {
            parts.append("静默时段 \(start)–\(end)")
        }
        if let limit = policy.proactiveDailyLimit {
            parts.append("主动开口日上限 \(limit)")
        }
        if let version = policy.thresholdVersion {
            parts.append("阈值版本 \(version)")
        }
        return parts.isEmpty ? "policy 已设置" : parts.joined(separator: " · ")
    }

    // MARK: - 记分卡入口

    private var scorecardLink: some View {
        HStack(spacing: 6) {
            Text("记分卡在叙事层 → 记分卡页签")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            Spacer(minLength: 0)
            Button {
                model.openNarrative()
                model.setNarrativeTab(.scorecard)
            } label: {
                Text("去看记分卡")
                    .font(ZTheme.sans(9.5, .semibold))
                    .foregroundStyle(ZTheme.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(ZTheme.green.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(ZTheme.green.opacity(0.25), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("打开叙事层「记分卡」页签")
            .accessibilityLabel("去看记分卡")
        }
    }

    // MARK: - 小部件

    private func noticeBar(_ text: String) -> some View {
        let isError = text.contains("没") || text.contains("连不上") || text.contains("不能")
        let color = isError ? ZTheme.rose : ZTheme.green
        return HStack(spacing: 5) {
            Text(text)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("×") { model.clearEvalNotice() }
                .buttonStyle(.plain)
                .font(ZTheme.sans(10, .semibold))
                .foregroundStyle(ZTheme.muted)
                .accessibilityLabel("关掉提示")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.08))
        )
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.mono(7.5, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(color.opacity(0.12))
            )
            .fixedSize()
    }
}
