import SwiftUI
import MangoZCore

/// 设置窗（P1 §9 + P2b §7）：MiniMax API key（Keychain）+ 三场景「模型与思考」下拉。
/// 模型改动即时保存（追加账本 system(config) 事件并折库）；key 沿用「填 + 保存」。
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @State private var saveHovered = false
    @State private var saveError: String?
    @State private var routeErrors: [ModelRoutes.Scene: String] = [:]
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
            keyBlock
            Rectangle()
                .fill(ZTheme.lineSoft)
                .frame(height: 1)
                .padding(.top, 16)
                .padding(.bottom, 16)
            modelsBlock
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(width: 460, height: 364, alignment: .topLeading)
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

    // MARK: - 区块 1 · MiniMax API key（P1.7 沿用）

    private var keyBlock: some View {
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
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        fieldFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ZTheme.green.opacity(fieldFocused ? 0.08 : 0), lineWidth: 3)
                    .padding(-3)
            )
            .padding(.top, 10)
            .accessibilityLabel("MiniMax API key")

            HStack(spacing: 6) {
                Circle().fill(stateColor).frame(width: 6, height: 6)
                Text(model.apiKeyState.text)
                    .font(ZTheme.mono(9.5, .medium))
                    .foregroundStyle(stateColor)
                if let saveError {
                    Text(saveError)
                        .font(ZTheme.mono(9.5))
                        .foregroundStyle(ZTheme.rose)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button(action: save) {
                    Text("保存")
                        .font(ZTheme.sans(11.5, .semibold))
                        .foregroundStyle(ZTheme.onGreen)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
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
            .padding(.top, 10)
        }
    }

    // MARK: - 区块 2 · 模型与思考（即时保存）

    private var modelsBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("模型与思考")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("每个场景各选一只模型和思考强度，改动立即生效。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(ModelRoutes.Scene.allCases, id: \.self) { scene in
                    sceneRow(scene)
                }
            }
            .padding(.top, 12)

            if model.apiKeyState == .missing {
                Text("还没配 key，先在上面填 MiniMax key")
                    .font(ZTheme.sans(10))
                    .foregroundStyle(ZTheme.muted)
                    .padding(.top, 10)
            }

            Text("思考强度影响延迟和用量；对话更换模型不影响她记得的东西。")
                .font(ZTheme.sans(10))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 10)
        }
    }

    @ViewBuilder
    private func sceneRow(_ scene: ModelRoutes.Scene) -> some View {
        let route = model.routes[scene]
        let spec = ModelCatalog.spec(requestID: route.model) ?? ModelCatalog.m4
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(scene.displayName)
                    .font(ZTheme.sans(11.5))
                    .foregroundStyle(ZTheme.ink)
                    .frame(width: 58, alignment: .leading)
                dropdown(
                    title: spec.displayName,
                    width: 178,
                    options: ModelCatalog.all.map { ($0.requestID, $0.displayName) },
                    selected: route.model
                ) { requestID in
                    chooseModel(scene, requestID: requestID)
                }
                dropdown(
                    title: route.thinking.displayName,
                    width: 86,
                    options: spec.supportedThinking.map { ($0.rawValue, $0.displayName) },
                    selected: route.thinking.rawValue
                ) { raw in
                    if let level = ThinkingLevel(rawValue: raw) {
                        writeRoute(scene, model: route.model, thinking: level)
                    }
                }
                Spacer(minLength: 0)
            }
            if let error = routeErrors[scene] {
                Text(error)
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.rose)
                    .lineLimit(1)
                    .padding(.leading, 66)
            }
        }
    }

    private func dropdown(
        title: String,
        width: CGFloat,
        options: [(id: String, label: String)],
        selected: String,
        onPick: @escaping (String) -> Void
    ) -> some View {
        Menu {
            ForEach(options, id: \.id) { option in
                Button {
                    onPick(option.id)
                } label: {
                    if option.id == selected {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(ZTheme.sans(11.5, .medium))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.horizontal, 8)
            .frame(width: width, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: width, height: 26)
        .accessibilityLabel(title)
    }

    // MARK: - 动作

    /// 换模型：当前思考档不在新模型支持档里 → 回落该模型默认档，并随同一次配置事件写下去。
    private func chooseModel(_ scene: ModelRoutes.Scene, requestID: String) {
        guard let spec = ModelCatalog.spec(requestID: requestID) else { return }
        let thinking = ModelCatalog.clamp(model.routes[scene].thinking, for: spec)
        writeRoute(scene, model: requestID, thinking: thinking)
    }

    private func writeRoute(_ scene: ModelRoutes.Scene, model modelID: String, thinking: ThinkingLevel) {
        Task { @MainActor in
            let error = await model.setRoute(scene, model: modelID, thinking: thinking)
            routeErrors[scene] = error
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
