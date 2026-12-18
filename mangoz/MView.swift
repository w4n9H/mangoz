import SwiftUI
import MangoZCore

/// M 贴边面板（宽 360 pt，对齐 `docs/raw/mangoz-ui-prototype-v0.2.html` `.m-panel`）。
/// 头部（头像 / MangoZ / 状态 / 工具）· 消息流（按日分隔 / 用户右绿泡 / AI 左白泡）· 输入条 · 底栏。
/// P1 无审批卡 / 主动提醒 / 来源按钮（P2+ 接）；麦克风 / 图片按钮 P2a 加。
struct MView: View {
    @EnvironmentObject private var model: AppModel
    let onCollapse: () -> Void
    let onPinToggle: () -> Void

    @State private var draft = ""
    @State private var sendHovered = false
    @FocusState private var inputFocused: Bool

    private static let maxBubbleWidth: CGFloat = ZLayout.mBubbleMaxWidth

    private var canSubmit: Bool {
        !model.isWriting && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            stream
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            composer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LeftRoundedRectangle(radius: 18).fill(ZTheme.paper))
        .overlay(
            LeftRoundedRectangle(radius: 18)
                .stroke(ZTheme.line, lineWidth: 1)
        )
        .shadow(color: Color(hex: 0x14171E, opacity: 0.30), radius: 26, x: -12, y: 4)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                inputFocused = true
            }
        }
        .onChange(of: model.focusTick) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                inputFocused = true
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 9) {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    Circle()
                        .fill(ZTheme.green)
                        .frame(width: 34, height: 34)
                    Text("Z")
                        .font(ZTheme.serif(16, .bold))
                        .foregroundStyle(Color(hex: 0xF7FBF9))
                        .frame(width: 34, height: 34)
                    Circle()
                        .fill(ZTheme.dot)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(ZTheme.paper, lineWidth: 2))
                        .offset(x: 1.5, y: 1.5)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("MangoZ")
                        .font(ZTheme.sans(12.5, .semibold))
                        .foregroundStyle(ZTheme.ink)
                    HStack(spacing: 6) {
                        PulseDot(color: model.statusIsAlert ? ZTheme.amber : ZTheme.green)
                        Text(model.statusText)
                            .font(ZTheme.sans(10.5))
                            .foregroundStyle(model.statusIsAlert ? ZTheme.amber : ZTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minWidth: 0)

            HStack(spacing: 2) {
                ToolButton(
                    icon: .layers,
                    active: false,
                    enabled: false,
                    help: "她记得的你（P5 接叙事层）",
                    action: {}
                )
                ToolButton(
                    icon: .pin,
                    active: model.pinned,
                    enabled: true,
                    help: model.pinned ? "取消钉住" : "钉住",
                    action: onPinToggle
                )
                ToolButton(
                    icon: .chevronRight,
                    active: false,
                    enabled: true,
                    help: "缩回",
                    action: onCollapse
                )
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

    // MARK: - 消息流

    private var stream: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    let rows = streamRows()
                    if rows.isEmpty {
                        DayLine(day: TimeText.dayLine(fromISO: nil))
                        Text("今天还没有聊过")
                            .font(ZTheme.sans(11.5))
                            .foregroundStyle(ZTheme.muted)
                            .padding(.top, 2)
                    } else {
                        ForEach(rows) { row in
                            switch row.kind {
                            case .day(let day):
                                DayLine(day: day)
                            case .message(let message):
                                messageRow(message)
                            }
                        }
                    }
                    if model.isWriting {
                        typingRow
                    }
                    Color.clear
                        .frame(height: 0)
                        .id("m-stream-bottom")
                }
                .padding(.top, 10)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { scrollToBottom(proxy, animated: false) }
            .onChange(of: model.messages.count) { _, _ in scrollToBottom(proxy, animated: true) }
            .onChange(of: model.isWriting) { _, _ in scrollToBottom(proxy, animated: true) }
            .onChange(of: model.focusTick) { _, _ in scrollToBottom(proxy, animated: false) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo("m-stream-bottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("m-stream-bottom", anchor: .bottom)
            }
        }
    }

    private func streamRows() -> [StreamRow] {
        var rows: [StreamRow] = []
        var lastDay: String?
        for message in model.messages {
            let day = TimeText.dayLine(fromISO: message.ts)
            if day != lastDay {
                rows.append(StreamRow(id: "day-\(rows.count)", kind: .day(day)))
                lastDay = day
            }
            rows.append(StreamRow(id: "msg-\(message.seq)", kind: .message(message)))
        }
        return rows
    }

    @ViewBuilder
    private func messageRow(_ message: ProjectedMessage) -> some View {
        if message.role == "user" {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                bubbleText(message, baseColor: ZTheme.userText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        UnevenRoundedRectangle(
                            cornerRadii: .init(
                                topLeading: 13, bottomLeading: 13,
                                bottomTrailing: 5, topTrailing: 13
                            ),
                            style: .continuous
                        )
                        .fill(ZTheme.userBubble)
                    )
                    .frame(maxWidth: Self.maxBubbleWidth, alignment: .trailing)
            }
        } else {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    aiName
                    bubbleText(message, baseColor: ZTheme.ink)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Self.aiShape.fill(Color.white))
                .overlay(Self.aiShape.strokeBorder(ZTheme.line, lineWidth: 1))
                .shadow(color: Color(hex: 0x14171E, opacity: 0.10), radius: 7, x: 0, y: 4)
                .frame(maxWidth: Self.maxBubbleWidth, alignment: .leading)
                Spacer(minLength: 0)
            }
        }
    }

    private var typingRow: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                aiName
                TypingDots()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Self.aiShape.fill(Color.white))
            .overlay(Self.aiShape.strokeBorder(ZTheme.line, lineWidth: 1))
            .shadow(color: Color(hex: 0x14171E, opacity: 0.10), radius: 7, x: 0, y: 4)
            .frame(maxWidth: Self.maxBubbleWidth, alignment: .leading)
            Spacer(minLength: 0)
        }
    }

    private var aiName: some View {
        Text("MANGOZ")
            .font(ZTheme.mono(8.5, .semibold))
            .tracking(8.5 * 0.08)
            .foregroundStyle(ZTheme.green)
            .padding(.bottom, 4)
    }

    private static let aiShape = UnevenRoundedRectangle(
        cornerRadii: .init(topLeading: 13, bottomLeading: 5, bottomTrailing: 13, topTrailing: 13),
        style: .continuous
    )

    private func bubbleText(_ message: ProjectedMessage, baseColor: Color) -> some View {
        var attr = AttributedString(message.text)
        attr.font = ZTheme.sans(13)
        attr.foregroundColor = baseColor
        let time = TimeText.hhmm(fromISO: message.ts)
        let stampText = time.isEmpty ? "  §\(message.seq)" : "  \(time) · §\(message.seq)"
        var stamp = AttributedString(stampText)
        stamp.font = ZTheme.mono(9)
        stamp.foregroundColor = ZTheme.muted
        attr.append(stamp)
        return Text(attr)
            .lineSpacing(3.5)
            .multilineTextAlignment(.leading)
            .help("账本第 \(message.seq) 行")
    }

    // MARK: - 输入条（P1 仅 input + 发送；麦克风 / 图片 P2a）

    private var composer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                TextField(
                    "",
                    text: $draft,
                    prompt: Text("跟她说点什么…").foregroundColor(ZTheme.placeholder)
                )
                .textFieldStyle(.plain)
                .font(ZTheme.sans(13))
                .foregroundStyle(ZTheme.ink)
                .focused($inputFocused)
                .disabled(model.isWriting)
                .onSubmit(submit)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .accessibilityLabel("跟她说点什么")

                Button(action: submit) {
                    HStack(spacing: 4) {
                        Text("发送")
                            .font(ZTheme.sans(11.5, .semibold))
                        ZIcon(kind: .arrowUp, size: 12)
                    }
                    .foregroundStyle(ZTheme.onGreen)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(sendHovered ? ZTheme.greenDeep : ZTheme.green)
                    )
                    .offset(y: sendHovered ? -1 : 0)
                }
                .buttonStyle(.plain)
                .onHover { sendHovered = $0 }
                .accessibilityLabel("发送")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.white))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(inputFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(ZTheme.green.opacity(inputFocused ? 0.08 : 0), lineWidth: 3)
                    .padding(-3)
            )

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(ZTheme.green).frame(width: 5, height: 5)
                    Text("替你办 · 先问我")
                        .font(ZTheme.sans(10, .medium))
                        .foregroundStyle(ZTheme.muted)
                }
                .help("P3 接审批")
                Spacer(minLength: 0)
                Text("ESC 缩回")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(Color(hex: 0xACA79B))
            }
            .padding(.top, 6)
            .padding(.horizontal, 2)
        }
        .padding(.top, 8)
        .padding(.horizontal, 14)
        .padding(.bottom, 11)
        .background(Color(hex: 0xFFFDF9, opacity: 0.94))
        .overlay(alignment: .top) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    private func submit() {
        guard canSubmit else { return }
        let text = draft
        Task {
            let ok = await model.send(text, channel: "m")
            if ok { draft = "" }
        }
    }

    private struct StreamRow: Identifiable {
        enum Kind {
            case day(String)
            case message(ProjectedMessage)
        }
        let id: String
        let kind: Kind
    }
}

private struct DayLine: View {
    let day: String

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1).frame(maxWidth: .infinity)
            Text(day)
                .font(ZTheme.mono(9.5, .medium))
                .tracking(0.48)
                .foregroundStyle(ZTheme.muted)
                .fixedSize()
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1).frame(maxWidth: .infinity)
        }
        .padding(.bottom, 1)
    }
}

private struct ToolButton: View {
    let icon: ZIcon.Kind
    let active: Bool
    let enabled: Bool
    let help: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button {
            if enabled { action() }
        } label: {
            ZIcon(kind: icon, size: 16)
                .foregroundStyle(iconColor)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(background)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 && enabled }
        .help(help)
        .accessibilityLabel(help)
    }

    private var highlighted: Bool { active || (enabled && hovered) }

    private var iconColor: Color {
        if !enabled { return ZTheme.muted.opacity(0.45) }
        return highlighted ? ZTheme.green : ZTheme.muted
    }

    private var background: Color {
        highlighted ? ZTheme.greenSoft : Color.clear
    }
}

private struct PulseDot: View {
    let color: Color
    @State private var animate = false

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(0.35))
                .frame(width: 6, height: 6)
                .scaleEffect(animate ? 2.2 : 1)
                .opacity(animate ? 0 : 1)
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
        }
        .frame(width: 6, height: 6)
        .onAppear {
            withAnimation(.easeOut(duration: 1.9).repeatForever(autoreverses: false)) {
                animate = true
            }
        }
    }
}

private struct TypingDots: View {
    @State private var animating = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color(hex: 0x9AA39E))
                    .frame(width: 5, height: 5)
                    .opacity(animating ? 1 : 0.25)
                    .animation(
                        .easeInOut(duration: 0.6)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.18),
                        value: animating
                    )
            }
        }
        .frame(height: 16)
        .onAppear { animating = true }
    }
}
