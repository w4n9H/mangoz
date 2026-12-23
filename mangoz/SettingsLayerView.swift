import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MangoZCore

/// P7.1 设置层（M 第二层，与叙事层同级互斥；不再有独立设置窗）：
/// 头部「‹ 返回 + 设置 / Settings · 第二层」+ 共用 `LayerTabBar` 分类 tag
/// （模型 / 工作区 / 叙事 / 成长；连接器 / 评估 P7.7 追加）+ 单分类纵向滚动、380 pt 流式宽。
/// 内容由原 `SettingsView` 7 个 block 逐项平移（P1 §9 + P2b §7 + P3.7 §10 + P5.7 + P6.6）：
/// MiniMax API key（Keychain）→ DeepSeek API key（可选，联网搜索 / 读网页）→ 模型与思考 →
/// 生图档位 → 工作区根列表 → 叙事层 → 成长与人格。改动即写 `system(config)` 事件并折库
/// （DeepSeek key 只进钥匙串，不写账本）。
struct SettingsLayerView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @State private var saveHovered = false
    @State private var saveError: String?
    @State private var routeErrors: [ModelRoutes.Scene: String] = [:]
    @State private var deepSeekDraft = ""
    @State private var deepSeekSaveHovered = false
    @State private var deepSeekError: String?
    @State private var imageError: String?
    @State private var powerError: String?
    @State private var workspaceError: String?
    @State private var selfProfileError: String?
    @State private var traitDraft = ""
    @State private var exportIncludeBlobs = false
    @State private var exportStatus: String?
    @State private var confirmDialog: ZConfirmDialog?
    @FocusState private var fieldFocused: Bool
    @FocusState private var deepSeekFocused: Bool

    private var trimmed: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var deepSeekTrimmed: String {
        deepSeekDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var stateColor: Color {
        switch model.apiKeyState {
        case .configured: return ZTheme.green
        case .missing: return ZTheme.muted
        case .rejected: return ZTheme.amber
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            content
            footer
        }
        .background(ZTheme.paper)
        .overlay {
            if let dialog = confirmDialog {
                ZConfirmOverlay(dialog: dialog, onCancel: { confirmDialog = nil })
            }
        }
        .onAppear {
            model.refreshKeyPresence()
            focusKeyIfModel()
        }
        .onChange(of: model.settingsTick) { _, _ in
            focusKeyIfModel()
        }
        .onChange(of: model.settingsTab) { _, tab in
            // 只在「模型」分类聚焦 MiniMax key 输入框；其余分类不抢焦点
            if tab == .model { focusKeyIfModel() }
        }
        .onChange(of: draft) { _, _ in
            if saveError != nil { saveError = nil }
        }
        .onChange(of: deepSeekDraft) { _, _ in
            if deepSeekError != nil { deepSeekError = nil }
        }
    }

    // MARK: - 第二层头部（字号 / 间距 / 纸底同叙事层头部）

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                model.closeSecondLayer()
            } label: {
                ZIcon(kind: .chevronLeft, size: 14)
                    .foregroundStyle(ZTheme.ink2)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("返回对话层")
            .accessibilityLabel("返回对话层")

            VStack(alignment: .leading, spacing: 1) {
                Text("设置")
                    .font(ZTheme.serif(15, .semibold))
                    .foregroundStyle(ZTheme.ink)
                Text("Settings · 第二层")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    // MARK: - 分类 tag（P7.1：共用 LayerTabBar）

    private var tabBar: some View {
        LayerTabBar(
            tabs: SettingsTab.activeTabs,
            title: { $0.title },
            selected: model.settingsTab,
            coordinateSpaceName: "layer-tabs-settings",
            onSelect: { tab in
                confirmDialog = nil
                model.settingsTab = tab
                if tab == .model { model.requestSettingsFocus() }
            }
        )
    }

    // MARK: - 单分类纵向滚动内容（380 pt 流式宽；切分类内容顶部复位）

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("settings-top")
                    switch model.settingsTab {
                    case .model:
                        keyBlock
                        sectionDivider
                        deepSeekBlock
                        sectionDivider
                        modelsBlock
                        sectionDivider
                        imageBlock
                        sectionDivider
                        powerBlock
                    case .workspace:
                        workspaceBlock
                    case .narrative:
                        narrativeBlock
                    case .growth:
                        growthBlock
                    case .connectors:
                        ConnectorSettingsView(dialog: $confirmDialog)
                    case .eval:
                        EvalSettingsView(dialog: $confirmDialog)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .onChange(of: model.settingsTab) { _, _ in
                proxy.scrollTo("settings-top", anchor: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        Text("ESC 回对话 · 改动即写账本")
            .font(ZTheme.mono(9))
            .foregroundStyle(ZTheme.muted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(ZTheme.paper.opacity(0.94))
            .overlay(alignment: .top) {
                Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
            }
    }

    /// 只在「模型」分类聚焦 MiniMax key 输入框（进入 / 切入该分类）。
    private func focusKeyIfModel() {
        guard model.settingsTab == .model else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [model] in
            guard model.settingsTab == .model else { return }
            fieldFocused = true
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(ZTheme.lineSoft)
            .frame(height: 1)
            .padding(.top, 14)
            .padding(.bottom, 14)
    }

    private func errorLine(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(9.5))
            .foregroundStyle(ZTheme.rose)
            .lineLimit(1)
            .padding(.top, 6)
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
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface))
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

    // MARK: - 区块 2 · DeepSeek API key（可选 · 联网搜索 / 读网页）

    private var deepSeekBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("DeepSeek API key（可选 · 联网搜索 / 读网页）")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("只用于联网搜索和读网页；对话 / 生图 / 语音仍走 MiniMax；只存本机钥匙串，不进账本。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)

            SecureField(
                "",
                text: $deepSeekDraft,
                prompt: Text("粘贴 DeepSeek API key").foregroundColor(ZTheme.placeholder)
            )
            .textFieldStyle(.plain)
            .font(ZTheme.mono(11.5))
            .foregroundStyle(ZTheme.ink)
            .focused($deepSeekFocused)
            .onSubmit(saveDeepSeek)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        deepSeekFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1
                    )
            )
            .padding(.top, 10)
            .accessibilityLabel("DeepSeek API key")

            HStack(spacing: 6) {
                Circle()
                    .fill(model.deepSeekKeyConfigured ? ZTheme.green : ZTheme.muted)
                    .frame(width: 6, height: 6)
                Text(
                    model.deepSeekKeyConfigured
                        ? "已配 · 联网工具可用"
                        : "未配 · 不会把 web.search / web.fetch 给\(model.selfProfile.pronoun)"
                )
                .font(ZTheme.mono(9.5, .medium))
                .foregroundStyle(model.deepSeekKeyConfigured ? ZTheme.green : ZTheme.muted)
                .lineLimit(1)
                if let deepSeekError {
                    Text(deepSeekError)
                        .font(ZTheme.mono(9.5))
                        .foregroundStyle(ZTheme.rose)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if model.deepSeekKeyConfigured {
                    Button(action: clearDeepSeek) {
                        Text("清除")
                            .font(ZTheme.sans(11.5, .medium))
                            .foregroundStyle(ZTheme.muted)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(ZTheme.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("删掉钥匙串里的 DeepSeek key；下一回合不再给联网工具")
                    .accessibilityLabel("清除 DeepSeek key")
                }
                Button(action: saveDeepSeek) {
                    Text("保存")
                        .font(ZTheme.sans(11.5, .semibold))
                        .foregroundStyle(ZTheme.onGreen)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(deepSeekSaveHovered ? ZTheme.greenDeep : ZTheme.green)
                        )
                        .offset(y: deepSeekSaveHovered ? -1 : 0)
                        .opacity(deepSeekTrimmed.isEmpty ? 0.45 : 1)
                }
                .buttonStyle(.plain)
                .onHover { deepSeekSaveHovered = $0 && !deepSeekTrimmed.isEmpty }
                .help("保存到钥匙串（不校验）")
                .accessibilityLabel("保存 DeepSeek key")
            }
            .padding(.top, 10)
        }
    }

    // MARK: - 区块 3 · 模型与思考（即时保存）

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

            Text("思考强度影响延迟和用量；对话更换模型不影响\(model.selfProfile.pronoun)记得的东西。")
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
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface))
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

    // MARK: - 区块 4 · 生图

    private var imageBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("生图")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            HStack(spacing: 8) {
                Text("档位")
                    .font(ZTheme.sans(11.5))
                    .foregroundStyle(ZTheme.ink)
                    .frame(width: 58, alignment: .leading)
                dropdown(
                    title: model.imageQuality.pickerTitle,
                    width: 250,
                    options: ImageQuality.allCases.map { ($0.rawValue, $0.pickerTitle) },
                    selected: model.imageQuality.rawValue
                ) { raw in
                    guard let quality = ImageQuality(rawValue: raw) else { return }
                    writeImageQuality(quality)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 9)
            if let imageError {
                errorLine(imageError)
            }
            Text("生图按张计费，每次都会先问你。")
                .font(ZTheme.sans(10))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 8)
        }
    }

    // MARK: - 区块 4b · 运行（允许锁屏运行）

    private var powerBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("运行")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("选择锁屏后的运行方式，保障后台心跳与夜间整理持续执行。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 3)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("允许锁屏运行")
                        .font(ZTheme.sans(11.5, .medium))
                        .foregroundStyle(ZTheme.ink)
                    Text(model.lockScreenRunMode.detail)
                        .font(ZTheme.sans(10))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                dropdown(
                    title: model.lockScreenRunMode.title,
                    width: 158,
                    options: LockScreenRunMode.allCases.map { ($0.rawValue, $0.title) },
                    selected: model.lockScreenRunMode.rawValue
                ) { raw in
                    guard let mode = LockScreenRunMode(rawValue: raw) else { return }
                    writeLockScreenRunMode(mode)
                }
            }
            .padding(10)
            .padding(.top, 2)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .padding(.top, 10)

            if let powerError { errorLine(powerError) }
            Text("「熄屏后保持唤醒 / 保持屏幕常亮」会阻止 Mac 空闲休眠（合盖仍会休眠）；完全退出 MangoZ 后不会后台运行，下次打开会自动补夜间整理。")
                .font(ZTheme.sans(10))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }

    // MARK: - 区块 5 · 工作区

    private var workspaceBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("工作区")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("\(model.selfProfile.pronoun)只能读这些目录；写这些目录要出区确认、删总要先问。留 0 个 = 读全拒、写全问。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 5) {
                if model.workspaceRoots.isEmpty {
                    Text("还没有目录（读全拒、写全问）")
                        .font(ZTheme.mono(10))
                        .foregroundStyle(ZTheme.muted)
                } else {
                    ForEach(model.workspaceRoots, id: \.path) { root in
                        workspaceRow(root)
                    }
                }
            }
            .padding(.top, 9)

            HStack(spacing: 8) {
                Button(action: addWorkspaceRoot) {
                    Text("＋ 加入目录…")
                        .font(ZTheme.sans(11, .semibold))
                        .foregroundStyle(ZTheme.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(ZTheme.green.opacity(0.10))
                        )
                }
                .buttonStyle(.plain)
                .help("选一个目录加入工作区")
                .accessibilityLabel("加入目录")
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            if let workspaceError {
                errorLine(workspaceError)
            }
        }
    }

    private func workspaceRow(_ root: URL) -> some View {
        HStack(spacing: 6) {
            Text(abbreviatedPath(root.path))
                .font(ZTheme.mono(10.5))
                .foregroundStyle(ZTheme.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(root.path)
            Spacer(minLength: 6)
            Button {
                removeWorkspaceRoot(root)
            } label: {
                Text("×")
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.muted)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color(hex: 0x14171E, opacity: 0.05)))
            }
            .buttonStyle(.plain)
            .help("移出工作区")
            .accessibilityLabel("移出 \(root.path)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - 区块 6 · 叙事层（P5.7）

    private var narrativeBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("叙事层")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("\(model.selfProfile.pronoun)记得的你：周记、承诺、人际关系（亲朋好友、宠物）和状态页；原文永远都在账本。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(
                    get: { model.lookbackConfig.weekly },
                    set: { model.setWeeklyEnabled($0) }
                )) {
                    Text("周记（周一早一条）")
                        .font(ZTheme.sans(11.5))
                        .foregroundStyle(ZTheme.ink)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("周记开关")

                Toggle(isOn: Binding(
                    get: { !model.lookbackConfig.peopleHidden },
                    set: { model.setPeopleDrawerVisible($0) }
                )) {
                    Text("人际关系")
                        .font(ZTheme.sans(11.5))
                        .foregroundStyle(ZTheme.ink)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("人际关系开关")
            }
            .padding(.top, 10)

            if !model.lookbackConfig.hiddenPeople.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("已隐藏的人 / 宠物")
                        .font(ZTheme.sans(11))
                        .foregroundStyle(ZTheme.ink2)
                        .padding(.top, 4)
                    ForEach(model.lookbackConfig.hiddenPeople, id: \.self) { id in
                        hiddenPersonRow(id)
                    }
                }
                .padding(.top, 8)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(action: exportArchive) {
                        Text("导出包…")
                            .font(ZTheme.sans(11, .semibold))
                            .foregroundStyle(ZTheme.green)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(ZTheme.green.opacity(0.10))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.exportingArchive)
                    .help("把账本（按隐私选项）导出成一个 .mangozpack 文件")
                    .accessibilityLabel("导出包")
                    Toggle(isOn: $exportIncludeBlobs) {
                        Text("带图片 blobs")
                            .font(ZTheme.sans(10.5))
                            .foregroundStyle(ZTheme.muted)
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .accessibilityLabel("带图片 blobs")
                    if model.exportingArchive {
                        Text("导出中…")
                            .font(ZTheme.mono(9.5))
                            .foregroundStyle(ZTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                if let exportStatus {
                    Text(exportStatus)
                        .font(ZTheme.mono(9.5))
                        .foregroundStyle(exportStatus.hasPrefix("已导出") ? ZTheme.green : ZTheme.rose)
                        .lineLimit(2)
                }
                if let narrativeNotice = model.narrativeNotice {
                    Text(narrativeNotice)
                        .font(ZTheme.mono(9.5))
                        .foregroundStyle(ZTheme.rose)
                        .lineLimit(1)
                }
            }
            .padding(.top, 12)

            Text("导入：mangozctl import --in <包>")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 10)
            Text("硬删：mangozctl scrub <seq>…")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 3)
        }
    }

    // MARK: - 区块 7 · 成长与人格（P6.6 §9.5）

    private var growthBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("成长与人格")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("关系初始、自我设定、成长层修订与冻结；所有改动都落在账本里。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(relationshipSummaryLine)
                    .font(ZTheme.mono(10))
                    .foregroundStyle(ZTheme.ink2)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button {
                    // P7.1：成长页签「改关系初始…」→ 关第二层进 P6 编辑态（M 不收起）
                    model.closeSecondLayer()
                    model.beginOnboardingEditing(openPanel: true)
                } label: {
                    Text("改关系初始…")
                        .font(ZTheme.sans(11, .semibold))
                        .foregroundStyle(ZTheme.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(ZTheme.green.opacity(0.10))
                        )
                }
                .buttonStyle(.plain)
                .help("打开主面板的七题编辑（预填当前答案，保存写一条新的 onboarding）")
                .accessibilityLabel("改关系初始")
            }
            .padding(.top, 10)

            selfProfileBlock

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(
                    get: { model.revisionBoard.isFrozen },
                    set: { model.setGrowthFrozen($0) }
                )) {
                    Text("冻结成长")
                        .font(ZTheme.sans(11.5))
                        .foregroundStyle(ZTheme.ink)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("冻结成长开关")
                Text("冻结后自动修订与夜间提案全停，旧记录照常装配。")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 10)

            if model.revisionBoard.pendingCount > 0 {
                Text("待审修订 \(model.revisionBoard.pendingCount) 条 · 在叙事层「用户模型」里看")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.amber)
                    .padding(.top, 8)
            }

            Text("对账：账本里查 growth(op=propose|apply|reject|freeze|unfreeze)")
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
                .padding(.top, 10)
        }
    }

    // MARK: - 成长与人格 · 自我设定（性别代词 / 性格标签）

    private var selfProfileBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("MangoZ 的样子")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("代词随性别在「她 / 他」之间切换；性格标签写进缓变层，只影响以后相处。")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text("性别")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink2)
                dropdown(
                    title: "\(model.selfProfile.gender.title) · \(model.selfProfile.pronoun)",
                    width: 96,
                    options: SelfGender.allCases.map { (id: $0.rawValue, label: "\($0.title) · \($0.pronoun)") },
                    selected: model.selfProfile.gender.rawValue,
                    onPick: { raw in
                        guard let gender = SelfGender(rawValue: raw) else { return }
                        saveSelfProfile(SelfProfileConfig(
                            gender: gender, traits: model.selfProfile.traits,
                            customTraits: model.selfProfile.customTraits
                        ))
                    }
                )
            }

            Text("主要性格（点选，可多选）")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink2)
                .padding(.top, 2)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 52), spacing: 6, alignment: .leading)],
                alignment: .leading,
                spacing: 6
            ) {
                ForEach(SelfProfileConfig.presetTraits, id: \.self) { trait in
                    let selected = model.selfProfile.traits.contains(trait)
                    Button {
                        var traits = model.selfProfile.traits
                        if selected {
                            traits.removeAll { $0 == trait }
                        } else {
                            traits.append(trait)
                        }
                        saveSelfProfile(SelfProfileConfig(
                            gender: model.selfProfile.gender, traits: traits,
                            customTraits: model.selfProfile.customTraits
                        ))
                    } label: {
                        Text(trait)
                            .font(ZTheme.sans(10, selected ? .semibold : .regular))
                            .foregroundStyle(selected ? ZTheme.onGreen : ZTheme.ink2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? ZTheme.green : ZTheme.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(selected ? ZTheme.green : ZTheme.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("性格标签 \(trait)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            Text("补充性格（自定义，最多 \(SelfProfileConfig.maxCustomTraits) 个、每个 ≤ \(SelfProfileConfig.maxCustomTraitLength) 字）")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink2)
                .padding(.top, 2)
            if !model.selfProfile.customTraits.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 64), spacing: 6, alignment: .leading)],
                    alignment: .leading,
                    spacing: 6
                ) {
                    ForEach(model.selfProfile.customTraits, id: \.self) { trait in
                        HStack(spacing: 4) {
                            Text(trait)
                                .font(ZTheme.sans(10))
                                .foregroundStyle(ZTheme.ink2)
                                .lineLimit(1)
                            Button {
                                saveSelfProfile(SelfProfileConfig(
                                    gender: model.selfProfile.gender, traits: model.selfProfile.traits,
                                    customTraits: model.selfProfile.customTraits.filter { $0 != trait }
                                ))
                            } label: {
                                Text("×")
                                    .font(ZTheme.sans(10.5, .semibold))
                                    .foregroundStyle(ZTheme.muted)
                                    .frame(width: 14, height: 14)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除补充性格 \(trait)")
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 4)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(ZTheme.line, lineWidth: 1)
                        )
                    }
                }
            }
            HStack(spacing: 6) {
                TextField(
                    "",
                    text: $traitDraft,
                    prompt: Text("加一个标签…").foregroundColor(ZTheme.placeholder)
                )
                .textFieldStyle(.plain)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink)
                .onSubmit(addCustomTrait)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .accessibilityLabel("补充性格标签")

                Button(action: addCustomTrait) {
                    Text("添加")
                        .font(ZTheme.sans(10.5, .semibold))
                        .foregroundStyle(
                            traitDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? ZTheme.muted : ZTheme.green
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(ZTheme.green.opacity(0.10))
                        )
                }
                .buttonStyle(.plain)
                .disabled(traitDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("添加补充性格标签")
            }
            if let selfProfileError { errorLine(selfProfileError) }
            Text("只改缓变层「关于我自己」，不改宪法与出厂人格；代词也会同步到叙事标题和界面称呼。")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
        .padding(.top, 12)
    }

    private var relationshipSummaryLine: String {
        let answers = model.onboardingAnswers
        let name = answers?.name ?? "未填"
        let proactive = (answers?.proactive ?? .balanced).label
        return "关系初始：\(name) · 主动：\(proactive)"
    }

    private func hiddenPersonRow(_ id: String) -> some View {
        let name = model.peopleBoard.hiddenPeople.first { $0.id == id }?.name
            ?? model.peopleBoard.people.first { $0.id == id }?.name
            ?? id
        return HStack(spacing: 6) {
            Text(name)
                .font(ZTheme.mono(10.5))
                .foregroundStyle(ZTheme.ink2)
                .lineLimit(1)
            Spacer(minLength: 6)
            Button {
                model.unhidePerson(id)
            } label: {
                Text("×")
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.muted)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color(hex: 0x14171E, opacity: 0.05)))
            }
            .buttonStyle(.plain)
            .help("重新显示 TA")
            .accessibilityLabel("重新显示 \(name)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    // MARK: - 动作

    private func exportArchive() {
        ExportPanel.chooseDestination(model: model) { url in
            let includeBlobs = exportIncludeBlobs
            exportStatus = nil
            Task { @MainActor in
                let error = await model.exportArchive(to: url, includeBlobs: includeBlobs)
                if let error {
                    exportStatus = error
                } else {
                    exportStatus = "已导出：\(url.path)"
                }
            }
        }
    }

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

    private func saveDeepSeek() {
        guard !deepSeekTrimmed.isEmpty else { return }
        if model.saveDeepSeekKey(deepSeekTrimmed) {
            deepSeekDraft = ""
            deepSeekError = nil
            deepSeekFocused = true
        } else {
            deepSeekError = "保存失败：钥匙串没写进去"
        }
    }

    private func clearDeepSeek() {
        model.clearDeepSeekKey()
        deepSeekDraft = ""
        deepSeekError = nil
        deepSeekFocused = true
    }

    private func writeImageQuality(_ quality: ImageQuality) {
        Task { @MainActor in
            imageError = await model.setImageQuality(quality)
        }
    }

    private func saveSelfProfile(_ profile: SelfProfileConfig) {
        selfProfileError = nil
        Task { @MainActor in
            if let error = await model.setSelfProfile(profile) {
                selfProfileError = error
            }
        }
    }

    private func addCustomTrait() {
        let trimmed = traitDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if SelfProfileConfig.presetTraits.contains(trimmed) {
            selfProfileError = "「\(trimmed)」已经是预设标签，点选它就行"
            return
        }
        if model.selfProfile.customTraits.contains(trimmed) {
            selfProfileError = "这个标签已经加过了"
            return
        }
        if model.selfProfile.customTraits.count >= SelfProfileConfig.maxCustomTraits {
            selfProfileError = "最多加 \(SelfProfileConfig.maxCustomTraits) 个补充标签"
            return
        }
        saveSelfProfile(SelfProfileConfig(
            gender: model.selfProfile.gender, traits: model.selfProfile.traits,
            customTraits: model.selfProfile.customTraits + [trimmed]
        ))
        traitDraft = ""
    }

    private func writeLockScreenRunMode(_ mode: LockScreenRunMode) {
        Task { @MainActor in
            powerError = await model.setLockScreenRunMode(mode)
        }
    }

    private func addWorkspaceRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = "加入工作区"
        panel.message = "选一个目录（\(model.selfProfile.pronoun)可以读这里；写这里也要先问你）"
        model.beginModalHold()
        defer { model.endModalHold() }
        guard panel.runModal() == .OK else { return }
        let picked = panel.urls
        guard !picked.isEmpty else { return }
        writeWorkspace(model.workspaceRoots + picked)
    }

    private func removeWorkspaceRoot(_ root: URL) {
        let target = root.standardizedFileURL.path
        writeWorkspace(
            model.workspaceRoots.filter { $0.standardizedFileURL.path != target }
        )
    }

    private func writeWorkspace(_ roots: [URL]) {
        Task { @MainActor in
            workspaceError = await model.setWorkspaceRoots(roots)
        }
    }
}

/// P5.8：设置窗「叙事层」段与叙事层头部共用的导出包保存面板。
@MainActor
enum ExportPanel {
    /// 弹保存面板；用户确认后回调目标 URL（取消不回调）。
    static func chooseDestination(model: AppModel, onPicked: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        panel.title = "导出包"
        panel.prompt = "导出"
        panel.nameFieldStringValue = model.suggestedExportFilename()
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: "mangozpack") {
            panel.allowedContentTypes = [type]
        }
        // 保存面板也是 App 模态框：开着时 M 失焦不缩回
        model.beginModalHold()
        defer { model.endModalHold() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        onPicked(url)
    }
}
