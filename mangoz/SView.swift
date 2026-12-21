import SwiftUI
import MangoZCore

/// S 菜单栏小窗（322 pt，对齐 `docs/raw/mangoz-ui-prototype-v0.2.html` `.s-pop`）。
/// 顶部状态行 · 她最近一句 · 输入行 · 底部（静音占位 / 展开 M →）。P1 无「等你确认」条目。
struct SView: View {
    @EnvironmentObject private var model: AppModel
    let onExpandM: () -> Void
    let onOpenSettings: () -> Void
    /// P3.7：点「等你确认」行的「去看」→ 打开 M 并滚到最早到期的卡
    let onReviewPending: () -> Void
    @State private var draft = ""
    @State private var sendHovered = false
    @FocusState private var inputFocused: Bool

    private var canSubmit: Bool {
        !model.isWriting && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if model.onboardingNeeded {
                onboardingHint
            }
            if let reply = model.lastReply {
                replyLine(reply)
            }
            if let pending = model.pendingSummary {
                pendingLine(pending)
            }
            inputRow
            footer
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(width: 322, alignment: .leading)
        .background(
            // 阴影只挂背景形状，避免把内部内容阴影投到纸底上（同 MView）
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(ZTheme.paper)
                .shadow(color: ZTheme.shadow.opacity(0.24), radius: 26, x: 0, y: 13)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .padding(24) // 给阴影留画布（窗口透明）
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

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("她在这")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Spacer(minLength: 8)
            if model.statusOpensSettings {
                Button(action: onOpenSettings) {
                    statusLabel
                }
                .buttonStyle(.plain)
                .help("打开设置")
                .accessibilityLabel("打开设置")
            } else {
                statusLabel
            }
        }
    }

    /// P6.6 §4.6：S 小窗不显示引导；首启提示先去主面板完成第一次设置
    private var onboardingHint: some View {
        HStack(spacing: 8) {
            Text("先在主面板完成第一次设置")
                .font(ZTheme.sans(11.5))
                .foregroundStyle(ZTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onExpandM) {
                Text("去认识一下")
                    .font(ZTheme.sans(10.5, .semibold))
                    .underline()
                    .foregroundStyle(ZTheme.green)
            }
            .buttonStyle(.plain)
            .help("在 M 面板完成关系初始")
            .accessibilityLabel("去主面板完成关系初始")
        }
        .padding(.top, 8)
    }

    private var statusLabel: some View {
        Text(model.statusText)
            .font(ZTheme.mono(9.5, .medium))
            .foregroundStyle(model.statusIsAlert ? ZTheme.amber : ZTheme.green)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func replyLine(_ reply: String) -> some View {
        let time = model.lastReplyTime ?? ""
        let prefix = time.isEmpty ? "" : "\(time) · "
        return Text("“\(prefix)\(reply)”")
            .font(ZTheme.sans(12.3))
            .foregroundStyle(ZTheme.ink2)
            .lineSpacing(3)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 7)
            .padding(.bottom, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// P3.7：未决卡摘要行（在回复行下、输入行上）——不放批准 / 拒绝按钮，只指路去 M。
    private func pendingLine(_ pending: PendingSummary) -> some View {
        HStack(spacing: 6) {
            Text("等你确认")
                .font(ZTheme.mono(9, .semibold))
                .foregroundStyle(Color(hex: 0x8B521F))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(hex: 0xC97B3F, opacity: 0.16))
                )
            Text("· \(pending.title)")
                .font(ZTheme.sans(11, .medium))
                .foregroundStyle(Color(hex: 0x8B521F))
                .lineLimit(1)
            if pending.count > 1 {
                Text("还有 \(pending.count - 1) 件")
                    .font(ZTheme.sans(10))
                    .foregroundStyle(ZTheme.amber)
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Button(action: onReviewPending) {
                Text("去看")
                    .font(ZTheme.sans(10.5, .semibold))
                    .underline()
                    .foregroundStyle(ZTheme.amber)
            }
            .buttonStyle(.plain)
            .help("在 M 面板看这张卡")
            .accessibilityLabel("去看待确认的卡")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(hex: 0xC97B3F, opacity: 0.10))
        )
        .padding(.top, model.lastReply == nil ? 7 : 0)
        .padding(.bottom, 8)
    }

    private var inputRow: some View {
        HStack(spacing: 6) {
            TextField(
                "",
                text: $draft,
                prompt: Text("跟她说一句…").foregroundColor(ZTheme.placeholder)
            )
            .textFieldStyle(.plain)
            .font(ZTheme.sans(12))
            .foregroundStyle(ZTheme.ink)
            .focused($inputFocused)
            .disabled(model.isWriting)
            .onSubmit(submit)
            .padding(.vertical, 4)
            .accessibilityLabel("跟她说一句")

            Button(action: submit) {
                Text("↑")
                    .font(ZTheme.mono(12, .semibold))
                    .foregroundStyle(ZTheme.onGreen)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(sendHovered ? ZTheme.greenDeep : ZTheme.green)
                    )
            }
            .buttonStyle(.plain)
            .onHover { sendHovered = $0 }
            .accessibilityLabel("发送")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(ZTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(inputFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
        )
        .padding(.top, model.lastReply == nil && model.pendingSummary == nil ? 9 : 0)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            // P1 不做静音（P4 唤醒才接）：保留设计里的位置，不假装能点
            Text("静音 2 小时")
                .font(ZTheme.sans(10.5, .medium))
                .foregroundStyle(ZTheme.muted)
                .help("P4 接入")
            Spacer()
            Button(action: onExpandM) {
                Text("展开 M →")
                    .font(ZTheme.sans(10.5, .semibold))
                    .foregroundStyle(ZTheme.green)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开 M")
        }
        .padding(.top, 10)
    }

    private func submit() {
        guard canSubmit else { return }
        let text = draft
        Task {
            let ok = await model.send(text, channel: "s")
            if ok { draft = "" }
        }
    }
}
