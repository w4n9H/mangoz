import SwiftUI
import MangoZCore

/// 最小设置窗（P1 §9）：只做一件事——MiniMax API key 录入（Keychain）+ 一行状态「已配 / 未配 / 校验失败」。
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @State private var saveHovered = false
    @State private var saveError: String?
    @FocusState private var fieldFocused: Bool

    private var trimmed: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var stateColor: Color {
        switch model.apiKeyState {
        case .configured: return ZTheme.green
        case .missing: return ZTheme.muted
        case .rejected: return ZTheme.amber
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("MiniMax API key")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("只存在本机钥匙串，不写入账本、日志和快照。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 4)

            SecureField(
                "",
                text: $draft,
                prompt: Text("粘贴 API key").foregroundColor(ZTheme.placeholder)
            )
            .textFieldStyle(.plain)
            .font(ZTheme.mono(11.5))
            .foregroundStyle(ZTheme.ink)
            .focused($fieldFocused)
            .onSubmit(save)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(fieldFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ZTheme.green.opacity(fieldFocused ? 0.08 : 0), lineWidth: 3)
                    .padding(-3)
            )
            .padding(.top, 12)
            .accessibilityLabel("MiniMax API key")

            HStack(spacing: 6) {
                Circle().fill(stateColor).frame(width: 6, height: 6)
                Text(model.apiKeyState.text)
                    .font(ZTheme.mono(9.5, .medium))
                    .foregroundStyle(stateColor)
                Spacer(minLength: 8)
                Button(action: save) {
                    Text("保存")
                        .font(ZTheme.sans(11.5, .semibold))
                        .foregroundStyle(ZTheme.onGreen)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(saveHovered ? ZTheme.greenDeep : ZTheme.green)
                        )
                        .offset(y: saveHovered ? -1 : 0)
                        .opacity(trimmed.isEmpty ? 0.45 : 1)
                }
                .buttonStyle(.plain)
                .onHover { saveHovered = $0 && !trimmed.isEmpty }
                .help("保存到钥匙串")
                .accessibilityLabel("保存")
            }
            .padding(.top, 12)

            Text(saveError ?? "")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.rose)
                .lineLimit(1)
                .padding(.top, 6)
        }
        .padding(.horizontal, 22)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .frame(width: 380, height: 176, alignment: .topLeading)
        .background(ZTheme.paper)
        .onAppear {
            model.refreshKeyPresence()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                fieldFocused = true
            }
        }
        .onChange(of: model.settingsTick) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                fieldFocused = true
            }
        }
        .onChange(of: draft) { _, _ in
            if saveError != nil { saveError = nil }
        }
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        if model.saveAPIKey(trimmed) {
            draft = ""
            saveError = nil
            fieldFocused = true
        } else {
            saveError = "保存失败：钥匙串没写进去"
        }
    }
}
