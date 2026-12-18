import SwiftUI

/// S 菜单栏小窗（322 pt，对齐 `docs/raw/mangoz-ui-prototype-v0.2.html` `.s-pop`）。
/// 顶部状态行 · 她最近一句 · 输入行 · 底部（静音占位 / 展开 M →）。P1 无「等你确认」条目。
struct SView: View {
    @EnvironmentObject private var model: AppModel
    let onExpandM: () -> Void
    let onOpenSettings: () -> Void
    @State private var draft = ""
    @State private var sendHovered = false
    @FocusState private var inputFocused: Bool

    private var canSubmit: Bool {
        !model.isWriting && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let reply = model.lastReply {
                replyLine(reply)
            }
            inputRow
            footer
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(width: 322, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(ZTheme.paper))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
        .shadow(color: Color(hex: 0x14171E, opacity: 0.26), radius: 26, x: 0, y: 13)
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
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(inputFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
        )
        .padding(.top, model.lastReply == nil ? 9 : 0)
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
