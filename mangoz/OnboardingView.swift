import SwiftUI
import MangoZCore

/// P6.6：M 面板内的 onboarding 引导 / 关系初始编辑（替换对话区与输入条）。
/// 暖纸底沿用 `ZTheme`；开场自介 → 首启 3 题（称呼 / 沟通风格 / 主动程度，进度 `n/3`）→ 连接器占位 → 完成
/// 写 `system(onboarding)`（`source = .onboarding`）+ 第一封信；编辑态「完善关系初始」预填全部 7 题，保存 / 取消。
struct OnboardingView: View {
    @EnvironmentObject private var model: AppModel

    private enum Step: Equatable {
        case opening
        case question(Int)
        case connector
    }

    @State private var step: Step = .opening
    @State private var answers = OnboardingAnswers()
    @State private var didPrepare = false
    @State private var showCancelConfirm = false

    private var editing: Bool { model.onboardingEditing }
    /// 首启只问 3 题；编辑态（完善关系初始）看全部 7 题。
    private var questions: [OnboardingQuestion] {
        editing ? OnboardingFlow.questions : OnboardingFlow.essentialQuestions
    }
    private var submitting: Bool { model.onboardingSubmitting }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    if editing {
                        editContent
                    } else {
                        switch step {
                        case .opening:
                            openingContent
                        case .question(let index):
                            questionPage(index)
                        case .connector:
                            connectorPage
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .background(ZTheme.paper)
        .onAppear { prepareIfNeeded() }
        .onChange(of: model.onboardingEditing) { _, editing in
            if editing {
                answers = model.onboardingAnswers ?? OnboardingAnswers()
                didPrepare = true
            } else {
                answers = OnboardingAnswers()
                step = .opening
                didPrepare = false
            }
        }
        .overlay {
            if showCancelConfirm {
                ZConfirmOverlay(
                    dialog: ZConfirmDialog(
                        title: "取消编辑关系初始？",
                        message: "这次改的不会写进账本。",
                        confirmTitle: "不保存",
                        action: {
                            showCancelConfirm = false
                            model.cancelOnboardingEditing()
                        }
                    ),
                    onCancel: { showCancelConfirm = false }
                )
            }
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(ZTheme.green).frame(width: 26, height: 26)
                Text("Z")
                    .font(ZTheme.serif(12, .bold))
                    .foregroundStyle(Color(hex: 0xF7FBF9))
            }
            Text(editing ? "完善关系初始" : "认识一下")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Spacer(minLength: 0)
            if editing {
                Button {
                    showCancelConfirm = true
                } label: {
                    ghostLabel("取消")
                }
                .buttonStyle(.plain)
                .disabled(submitting)
                .accessibilityLabel("取消编辑")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    // MARK: - 开场

    private var openingContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 8) {
                ZStack {
                    Circle().fill(ZTheme.green).frame(width: 28, height: 28)
                    Text("Z")
                        .font(ZTheme.serif(12.5, .bold))
                        .foregroundStyle(Color(hex: 0xF7FBF9))
                }
                Text(OnboardingFlow.opening)
                    .font(ZTheme.sans(12.5))
                    .foregroundStyle(ZTheme.ink)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(ZTheme.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(ZTheme.line, lineWidth: 1)
                    )
            }
            Text("约 1 分钟 · 3 个小问题 · 全部可跳过 · 以后都能改")
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
                .padding(.leading, 36)

            privacyCard

            VStack(spacing: 8) {
                Button {
                    step = .question(0)
                } label: {
                    primaryLabel("开始")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(submitting)

                Button {
                    Task { await model.submitOnboarding(.allSkipped()) }
                } label: {
                    ghostLabel("跳过全部")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .disabled(submitting)
            }
            .padding(.top, 4)

            if let notice = model.onboardingNotice {
                noticeLine(notice)
            }
        }
    }

    /// P9.4：首启隐私与费用说明（紧凑卡，不占步骤、不写账本；编辑态不显示）。
    private var privacyCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(OnboardingFlow.privacyTitle)
                .font(ZTheme.mono(9, .semibold))
                .foregroundStyle(ZTheme.ink2)
            ForEach(Array(OnboardingFlow.privacyPoints.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .top, spacing: 5) {
                    Text("·")
                        .font(ZTheme.sans(10.5, .semibold))
                        .foregroundStyle(ZTheme.green)
                    Text(point)
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(2)
                }
            }
            Text("费用口径：\(ModelPricing.estimateNote)")
                .font(ZTheme.mono(8))
                .foregroundStyle(ZTheme.muted)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .padding(.leading, 36)
    }

    // MARK: - 单题页（首启）

    private func questionPage(_ index: Int) -> some View {
        let question = questions[index]
        return VStack(alignment: .leading, spacing: 10) {
            Text("\(index + 1)/\(questions.count)")
                .font(ZTheme.mono(9.5, .semibold))
                .foregroundStyle(ZTheme.muted)
            questionBlock(question, onSubmit: {
                if canAdvance(question) { advance(from: index) }
            })
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button {
                    skipQuestion(question)
                    advance(from: index)
                } label: {
                    ghostLabel("跳过")
                }
                .buttonStyle(.plain)
                .disabled(submitting)

                Button {
                    advance(from: index)
                } label: {
                    primaryLabel(index == questions.count - 1 ? "完成设置" : "下一步")
                }
                .buttonStyle(.plain)
                .disabled(!canAdvance(question) || submitting)
                .opacity(canAdvance(question) ? 1 : 0.45)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)

            if let notice = model.onboardingNotice {
                noticeLine(notice)
            }
        }
    }

    // MARK: - 连接器占位

    private var connectorPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接器")
                .font(ZTheme.serif(16, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text(OnboardingFlow.connectorPlaceholder)
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
            Button {
                submitCurrent()
            } label: {
                primaryLabel(submitting ? "保存中…" : "完成设置")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(submitting)
            .keyboardShortcut(.defaultAction)
            if let notice = model.onboardingNotice {
                noticeLine(notice)
            }
        }
    }

    // MARK: - 编辑态（完善关系初始：预填全部七题）

    private var editContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            questionCards(OnboardingFlow.essentialQuestions, startIndex: 0)
            VStack(alignment: .leading, spacing: 4) {
                Text("再补 4 题")
                    .font(ZTheme.mono(9, .semibold))
                    .foregroundStyle(ZTheme.ink2)
                Text("可随时补，不填用默认值。")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.top, 2)
            questionCards(OnboardingFlow.followUpQuestions, startIndex: OnboardingFlow.essentialQuestions.count)
            HStack(spacing: 8) {
                Button {
                    showCancelConfirm = true
                } label: {
                    ghostLabel("取消")
                }
                .buttonStyle(.plain)
                .disabled(submitting)
                Spacer(minLength: 0)
                Button {
                    submitCurrent()
                } label: {
                    primaryLabel(submitting ? "保存中…" : "保存关系初始")
                }
                .buttonStyle(.plain)
                .disabled(!canSave || submitting)
                .opacity(canSave ? 1 : 0.45)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)

            if let notice = model.onboardingNotice {
                noticeLine(notice)
            }
        }
    }

    private func questionCards(_ items: [OnboardingQuestion], startIndex: Int) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { offset, question in
            let index = startIndex + offset
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("\(index + 1)/\(questions.count)")
                        .font(ZTheme.mono(8.5, .semibold))
                        .foregroundStyle(ZTheme.muted)
                    Spacer(minLength: 0)
                }
                questionBlock(question, onSubmit: {
                    if canSave { submitCurrent() }
                })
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
    }

    // MARK: - 题目控件

    private func questionBlock(
        _ question: OnboardingQuestion,
        onSubmit: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.title)
                .font(ZTheme.serif(16, .semibold))
                .foregroundStyle(ZTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(question.hint)
                .font(ZTheme.sans(11))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            questionControl(question, onSubmit: onSubmit)
        }
    }

    @ViewBuilder
    private func questionControl(
        _ question: OnboardingQuestion,
        onSubmit: @escaping () -> Void
    ) -> some View {
        switch question.kind {
        case .singleLine(let maxLength):
            singleLineField(for: question.id, maxLength: maxLength, onSubmit: onSubmit)
        case .timeRange:
            timeRangeFields(onSubmit: onSubmit)
        case .proactiveChoice:
            proactiveChoices
        case .replyStyleChoice:
            replyStyleChoices
        case .answerLengthChoice:
            answerLengthChoices
        case .presenceChoice:
            presenceChoices
        }
    }

    private func singleLineField(
        for key: String, maxLength: Int, onSubmit: @escaping () -> Void
    ) -> some View {
        let binding = textBinding(for: key, maxLength: maxLength)
        return TextField("写一句，或者跳过", text: binding)
            .textFieldStyle(.plain)
            .font(ZTheme.sans(12.5))
            .foregroundStyle(ZTheme.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .onSubmit(onSubmit)
    }

    private func timeRangeFields(onSubmit: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                timeField(label: "起", text: timeBinding(isStart: true))
                Text("到")
                    .font(ZTheme.sans(11))
                    .foregroundStyle(ZTheme.muted)
                timeField(label: "止", text: timeBinding(isStart: false))
            }
            if !quietValid {
                Text("起止时间要写成 HH:mm，且不能相同")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.rose)
            }
        }
        .onSubmit(onSubmit)
    }

    private func timeField(label: String, text: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(ZTheme.mono(9.5, .semibold))
                .foregroundStyle(ZTheme.muted)
            TextField("HH:mm", text: text)
                .textFieldStyle(.plain)
                .font(ZTheme.mono(12.5, .medium))
                .foregroundStyle(ZTheme.ink)
                .frame(width: 64)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func choiceCard(
        label: String, detail: String, selected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? ZTheme.green : ZTheme.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(ZTheme.sans(12, .semibold))
                        .foregroundStyle(ZTheme.ink)
                    Text(detail)
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? ZTheme.green.opacity(0.08) : ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected ? ZTheme.green.opacity(0.55) : ZTheme.line, lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var replyStyleChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(OnboardingReplyStyle.allCases, id: \.self) { option in
                choiceCard(
                    label: option.label, detail: option.detail,
                    selected: answers.replyStyle == option
                ) {
                    answers.replyStyle = option
                    answers.skipped.removeAll { $0 == "reply_style" }
                }
                .accessibilityLabel("沟通风格：\(option.label)")
            }
        }
    }

    private var answerLengthChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(OnboardingAnswerLength.allCases, id: \.self) { option in
                choiceCard(
                    label: option.label, detail: option.detail,
                    selected: answers.answerLength == option
                ) {
                    answers.answerLength = option
                    answers.skipped.removeAll { $0 == "answer_length" }
                }
                .accessibilityLabel("回答长度：\(option.label)")
            }
        }
    }

    private var presenceChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(OnboardingPresence.allCases, id: \.self) { option in
                choiceCard(
                    label: option.label, detail: option.detail,
                    selected: answers.presence == option
                ) {
                    answers.presence = option
                    answers.skipped.removeAll { $0 == "presence" }
                }
                .accessibilityLabel("存在感：\(option.label)")
            }
        }
    }

    private var proactiveChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(OnboardingProactive.allCases, id: \.self) { option in
                choiceCard(
                    label: option.label, detail: option.detail,
                    selected: answers.proactive == option
                ) {
                    answers.proactive = option
                    answers.skipped.removeAll { $0 == "proactive" }
                }
                .accessibilityLabel("主动程度：\(option.label)")
            }
        }
    }

    // MARK: - 底部小字

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            Text("不想答就跳过；答案只存在本机账本，随时能在设置里改")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
        }
    }

    private func noticeLine(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(9.5))
            .foregroundStyle(ZTheme.rose)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 按钮外观

    private func primaryLabel(_ title: String) -> some View {
        Text(title)
            .font(ZTheme.sans(12, .semibold))
            .foregroundStyle(ZTheme.onGreen)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.green)
            )
    }

    private func ghostLabel(_ title: String) -> some View {
        Text(title)
            .font(ZTheme.sans(11.5, .medium))
            .foregroundStyle(ZTheme.ink2)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
    }

    // MARK: - 绑定 / 校验 / 动作

    private func prepareIfNeeded(force: Bool = false) {
        guard force || !didPrepare else { return }
        didPrepare = true
        if editing {
            answers = model.onboardingAnswers ?? OnboardingAnswers()
        }
    }

    private var canSave: Bool {
        quietValid
    }

    private var quietValid: Bool {
        guard let start = RelationPreferences.parseMinuteOfDay(answers.quietStart),
              let end = RelationPreferences.parseMinuteOfDay(answers.quietEnd)
        else { return false }
        return start != end
    }

    private func canAdvance(_ question: OnboardingQuestion) -> Bool {
        switch question.kind {
        case .singleLine, .proactiveChoice, .replyStyleChoice, .answerLengthChoice, .presenceChoice:
            return true
        case .timeRange:
            return quietValid
        }
    }

    private func advance(from index: Int) {
        if index + 1 < questions.count {
            step = .question(index + 1)
        } else {
            if !editing { markFollowUpsUnanswered() }
            step = .connector
        }
    }

    /// 首启只问 3 题：其余 4 题没填的字段记入 skipped（默认值仍生效，之后可在「完善关系初始」补）。
    private func markFollowUpsUnanswered() {
        let merged = Set(answers.skipped).union(OnboardingFlow.followUpSkipFields)
        answers.skipped = merged.sorted()
    }

    private func skipQuestion(_ question: OnboardingQuestion) {
        switch question.kind {
        case .singleLine:
            for field in question.skipFields {
                switch field {
                case "name": answers.name = nil
                case "focus": answers.focus = nil
                case "avoid": answers.avoid = nil
                case "ritual": answers.ritual = nil
                default: break
                }
            }
        case .timeRange:
            answers.quietStart = OnboardingAnswers.defaultQuietStart
            answers.quietEnd = OnboardingAnswers.defaultQuietEnd
        case .proactiveChoice:
            answers.proactive = .balanced
        case .replyStyleChoice:
            answers.replyStyle = .conclusionFirst
        case .answerLengthChoice:
            answers.answerLength = .concise
        case .presenceChoice:
            answers.presence = .adaptive
        }
        let merged = Set(answers.skipped).union(question.skipFields)
        answers.skipped = merged.sorted()
    }

    private func textBinding(for key: String, maxLength: Int) -> Binding<String> {
        Binding(
            get: {
                switch key {
                case "name": return answers.name ?? ""
                case "focus": return answers.focus ?? ""
                case "avoid": return answers.avoid ?? ""
                case "ritual": return answers.ritual ?? ""
                default: return ""
                }
            },
            set: { newValue in
                let clipped = String(newValue.prefix(maxLength))
                let trimmed = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
                let value: String? = trimmed.isEmpty ? nil : clipped
                switch key {
                case "name": answers.name = value
                case "focus": answers.focus = value
                case "avoid": answers.avoid = value
                case "ritual": answers.ritual = value
                default: break
                }
                answers.skipped.removeAll { $0 == key }
            }
        )
    }

    private func timeBinding(isStart: Bool) -> Binding<String> {
        Binding(
            get: { isStart ? answers.quietStart : answers.quietEnd },
            set: { newValue in
                let clipped = String(newValue.prefix(5))
                if isStart {
                    answers.quietStart = clipped
                    answers.skipped.removeAll { $0 == "quiet_start" }
                } else {
                    answers.quietEnd = clipped
                    answers.skipped.removeAll { $0 == "quiet_end" }
                }
            }
        )
    }

    /// 提交前再走一遍 `OnboardingAnswers` 构造校验（裁剪 / 清洗 / 合法 skipped）。
    private var normalizedAnswers: OnboardingAnswers {
        OnboardingAnswers(
            name: answers.name,
            focus: answers.focus,
            replyStyle: answers.replyStyle,
            answerLength: answers.answerLength,
            presence: answers.presence,
            avoid: answers.avoid,
            quietStart: answers.quietStart,
            quietEnd: answers.quietEnd,
            ritual: answers.ritual,
            proactive: answers.proactive,
            skipped: answers.skipped
        )
    }

    private func submitCurrent() {
        guard !submitting else { return }
        let payload = normalizedAnswers
        Task { await model.submitOnboarding(payload) }
    }
}
