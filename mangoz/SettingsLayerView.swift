import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MangoZCore

/// P7.1 设置层（M 第二层，与叙事层同级互斥；不再有独立设置窗）：
/// 头部「‹ 返回 + 设置 / Settings · 第二层」+ 共用 `LayerTabBar` 分类 tag
/// （通用 / 模型 / 记忆；连接器 / 评估 P7.7 追加）+ 单分类纵向滚动、380 pt 流式宽。
/// 内容由原 `SettingsView` 7 个 block 逐项平移（P1 §9 + P2b §7 + P3.7 §10 + P5.7 + P6.6）：
/// 运行 / 工作区 → 通用；MiniMax API key → DeepSeek API key → 模型与思考 → 生图 → 模型；
/// 回顾（周记 / 人际关系 / 导出）+ 成长（关系初始 / 性别 / 性格 / 冻结）→ 记忆。改动即写 `system(config)` 事件并折库
/// （DeepSeek key 只进钥匙串，不写账本）。全部分类与连接器页共用一套紧凑视觉。
struct SettingsLayerView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @State private var saveError: String?
    @State private var routeErrors: [ModelRoutes.Scene: String] = [:]
    @State private var deepSeekDraft = ""
    @State private var deepSeekError: String?
    @State private var imageError: String?
    @State private var usageBudgetDraft = ""
    @State private var usageError: String?
    @State private var traitsExpanded = false
    @State private var quotaPlanError: String?
    @State private var powerError: String?
    @State private var workspaceError: String?
    @State private var selfProfileError: String?
    @State private var traitDraft = ""
    @State private var exportIncludeBlobs = false
    @State private var exportStatus: String?
    @State private var confirmDialog: ZConfirmDialog?
    @FocusState private var fieldFocused: Bool
    @FocusState private var deepSeekFocused: Bool
    @FocusState private var usageBudgetFocused: Bool

    private var trimmed: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var deepSeekTrimmed: String {
        deepSeekDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var traitTrimmed: String {
        traitDraft.trimmingCharacters(in: .whitespacesAndNewlines)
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
            syncUsageBudgetDraft(model.usageConfig)
            Task { await model.refreshQuotaIfStale() }
        }
        .onChange(of: model.settingsTick) { _, _ in
            focusKeyIfModel()
        }
        .onChange(of: model.settingsTab) { _, tab in
            // 只在「模型」分类聚焦 MiniMax key 输入框；其余分类不抢焦点
            if tab == .model {
                focusKeyIfModel()
                syncUsageBudgetDraft(model.usageConfig)
                Task { await model.refreshQuotaIfStale() }
            }
        }
        .onChange(of: model.usageConfig) { _, config in
            syncUsageBudgetDraft(config)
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

            Text("设置")
                .font(ZTheme.serif(15, .semibold))
                .foregroundStyle(ZTheme.ink)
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
                    case .general:
                        powerBlock
                        sectionDivider
                        workspaceBlock
                    case .model:
                        subscriptionBlock
                        sectionDivider
                        apiKeyBlock
                        sectionDivider
                        modelThinkingBlock
                        sectionDivider
                        usageBlock
                        if !model.activeEvalPolicy.isEmpty {
                            redlineConditionCard
                                .padding(.top, 12)
                        }
                    case .narrative:
                        selfSettingBlock
                        sectionDivider
                        selfWakeBlock
                        sectionDivider
                        reviewDataBlock
                    case .connectors:
                        ConnectorSettingsView(dialog: $confirmDialog)
                    case .eval:
                        EvalSettingsView(dialog: $confirmDialog)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .onChange(of: model.settingsTab) { _, _ in
                proxy.scrollTo("settings-top", anchor: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        Text("ESC 回对话")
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
            .padding(.top, 10)
            .padding(.bottom, 10)
    }

    // MARK: - 紧凑样式（与连接器页同一套：9pt 圆角、9/7 内边距、8 号标签、9.5 号按钮）

    private func blockTitle(_ title: String) -> some View {
        Text(title)
            .font(ZTheme.sans(11.5, .semibold))
            .foregroundStyle(ZTheme.ink)
    }

    private func blockHeader(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text(subtitle)
                .font(ZTheme.sans(9.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func noteText(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(8.5))
            .foregroundStyle(ZTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func compactCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func groupedCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func hairline() -> some View {
        Rectangle()
            .fill(ZTheme.lineSoft)
            .frame(height: 1)
            .padding(.horizontal, 9)
    }

    private func compactButton(
        _ title: String, color: Color, filled: Bool = false, disabled: Bool = false,
        help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(ZTheme.sans(9.5, .semibold))
                .foregroundStyle(filled ? ZTheme.onGreen : color)
                .lineLimit(1)
                .padding(.horizontal, filled ? 8 : 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            filled
                                ? (disabled ? ZTheme.green.opacity(0.45) : color)
                                : color.opacity(disabled ? 0.05 : 0.10)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            filled ? Color.clear : color.opacity(disabled ? 0.08 : 0.25),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(title)
        .fixedSize()
    }

    private func compactToggleRow(
        _ title: String, help: String, accessibility: String,
        get: @escaping () -> Bool, set: @escaping (Bool) -> Void
    ) -> some View {
        let isOn = get()
        return HStack(spacing: 6) {
            Text(title)
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink)
            Spacer(minLength: 6)
            Button {
                set(!isOn)
            } label: {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(isOn ? ZTheme.green : ZTheme.line)
                        .frame(width: 30, height: 17)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 13, height: 13)
                        .shadow(color: Color.black.opacity(0.14), radius: 1, x: 0, y: 0.5)
                        .padding(2)
                }
                .frame(width: 30, height: 17)
                .animation(.easeOut(duration: 0.14), value: isOn)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibility)
            .accessibilityValue(isOn ? "开" : "关")
            .accessibilityAddTraits(isOn ? .isSelected : [])
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { set(!isOn) }
        .help(help)
    }

    private func errorLine(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(8.5))
            .foregroundStyle(ZTheme.rose)
            .lineLimit(1)
            .padding(.top, 5)
    }

    // MARK: - 通用 · 运行（允许锁屏运行）

    private var powerBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockHeader("运行", "选择锁屏后的运行方式，保障后台心跳与夜间整理持续执行。")

            compactCard {
                HStack(alignment: .center, spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("允许锁屏运行")
                            .font(ZTheme.sans(10.5, .medium))
                            .foregroundStyle(ZTheme.ink)
                        Text(model.lockScreenRunMode.detail)
                            .font(ZTheme.sans(9))
                            .foregroundStyle(ZTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                    dropdown(
                        title: model.lockScreenRunMode.title,
                        width: 132,
                        options: LockScreenRunMode.allCases.map { ($0.rawValue, $0.title) },
                        selected: model.lockScreenRunMode.rawValue
                    ) { raw in
                        guard let mode = LockScreenRunMode(rawValue: raw) else { return }
                        writeLockScreenRunMode(mode)
                    }
                }
            }
            .padding(.top, 6)

            if let powerError { errorLine(powerError) }
            noteText("「熄屏后保持唤醒 / 保持屏幕常亮」会阻止 Mac 空闲休眠（合盖仍会休眠）；完全退出 MangoZ 后不会后台运行，下次打开会自动补夜间整理。")
                .padding(.top, 5)
        }
    }

    // MARK: - 通用 · 工作区

    private var workspaceBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockHeader("工作区", "\(model.selfProfile.pronoun)只能读这些目录；写这些目录要出区确认、删总要先问。留 0 个 = 读全拒、写全问。")

            VStack(alignment: .leading, spacing: 4) {
                if model.workspaceRoots.isEmpty {
                    compactCard {
                        Text("还没有目录（读全拒、写全问）")
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                    }
                } else {
                    ForEach(model.workspaceRoots, id: \.path) { root in
                        workspaceRow(root)
                    }
                }
            }
            .padding(.top, 6)

            HStack(spacing: 6) {
                compactButton(
                    "＋ 加入目录…", color: ZTheme.green,
                    help: "选一个目录加入工作区", action: addWorkspaceRoot
                )
                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            if let workspaceError {
                errorLine(workspaceError)
            }
        }
    }

    private func workspaceRow(_ root: URL) -> some View {
        HStack(spacing: 6) {
            Text(abbreviatedPath(root.path))
                .font(ZTheme.mono(10))
                .foregroundStyle(ZTheme.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(root.path)
            Spacer(minLength: 6)
            Button {
                removeWorkspaceRoot(root)
            } label: {
                Text("×")
                    .font(ZTheme.sans(10.5, .semibold))
                    .foregroundStyle(ZTheme.muted)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color(hex: 0x14171E, opacity: 0.05)))
            }
            .buttonStyle(.plain)
            .help("移出工作区")
            .accessibilityLabel("移出 \(root.path)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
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

    // MARK: - 模型 · 订阅额度（Token Plan / M Plan，只读查询）

    private var subscriptionBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockHeader("订阅额度", "读取 MiniMax 控制台同口径的 5 小时 / 周窗口用量；只查余额，不写账本。")

            compactCard {
                HStack(spacing: 6) {
                    Text("套餐")
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.ink)
                    dropdown(
                        title: model.quotaPlan.title,
                        width: 112,
                        options: QuotaPlan.allCases.map { ($0.rawValue, $0.title) },
                        selected: model.quotaPlan.rawValue
                    ) { raw in
                        guard let plan = QuotaPlan(rawValue: raw) else { return }
                        quotaPlanError = nil
                        Task { @MainActor in
                            quotaPlanError = await model.setQuotaPlan(plan)
                        }
                    }
                    .help("按当前订阅类型选 Token Plan 或 M Plan（只影响额度查询，不改对话用的 Key）")
                    Spacer(minLength: 0)
                    if let updated = model.quotaUpdatedAt {
                        Text(quotaUpdatedText(updated))
                            .font(ZTheme.mono(8))
                            .foregroundStyle(ZTheme.muted)
                            .lineLimit(1)
                    }
                    compactButton(
                        model.quotaLoading ? "刷新中" : "刷新额度",
                        color: ZTheme.green,
                        disabled: model.quotaLoading || !model.hasStoredKey,
                        help: "重新查询订阅额度（只读，不写账本）",
                        action: {
                            Task { @MainActor in await model.refreshQuota(force: true) }
                        }
                    )
                }
                .padding(.top, 6)

                if let snapshot = model.quotaSnapshot {
                    hairline().padding(.top, 6)
                    VStack(alignment: .leading, spacing: 7) {
                        quotaRow("5 小时窗口", snapshot.fiveHour)
                        quotaRow("周窗口", snapshot.weekly)
                    }
                    .padding(.top, 7)
                } else if model.quotaLoading {
                    hairline().padding(.top, 6)
                    Text("正在查询订阅额度…")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                        .padding(.top, 6)
                } else if !model.hasStoredKey {
                    hairline().padding(.top, 6)
                    Text("还没配 MiniMax API key（把订阅 Key 填到下方 MiniMax API key）。")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }

                if let error = model.quotaError {
                    if model.quotaSnapshot != nil {
                        errorLine("上次刷新失败：\(error)（显示的是上次结果）")
                    } else {
                        errorLine(error)
                    }
                }
                if let error = quotaPlanError {
                    errorLine(error)
                }

                Text("订阅 Key 与普通按量 API Key 不通用；额度在多个工具间共享，5 小时 / 周窗口独立重置、不结转。换套餐（如 Token Plan → M Plan）时在上方「套餐」切换查询接口。")
                    .font(ZTheme.mono(8))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            .padding(.top, 6)
        }
    }

    private func quotaRow(_ title: String, _ window: QuotaWindow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(ZTheme.sans(10.5, .medium))
                    .foregroundStyle(ZTheme.ink)
                Spacer(minLength: 6)
                switch window.state {
                case .unlimited:
                    Text("无此窗口限制")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                case .unknown:
                    Text("未返回")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                case .exhausted:
                    Text("已用尽 · 剩 0%")
                        .font(ZTheme.mono(8.5, .semibold))
                        .foregroundStyle(ZTheme.rose)
                case .normal:
                    if let used = window.usedPercent, let remaining = window.remainingPercent {
                        Text("已用 \(Int(used.rounded()))% · 剩 \(Int(remaining.rounded()))%")
                            .font(ZTheme.mono(8.5, .medium))
                            .foregroundStyle(quotaTone(window))
                    } else {
                        Text("未返回")
                            .font(ZTheme.mono(8.5))
                            .foregroundStyle(ZTheme.muted)
                    }
                }
            }
            if window.state != .unlimited && window.state != .unknown {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(ZTheme.lineSoft)
                        Capsule()
                            .fill(quotaTone(window))
                            .frame(
                                width: max(2, geo.size.width * CGFloat((window.usedPercent ?? 0) / 100))
                            )
                    }
                }
                .frame(height: 5)
            }
            if let reset = window.resetsAt, window.state != .unlimited {
                Text("重置：\(quotaResetText(reset))")
                    .font(ZTheme.mono(8))
                    .foregroundStyle(ZTheme.muted)
            }
        }
    }

    private func quotaTone(_ window: QuotaWindow) -> Color {
        if window.state == .unlimited { return ZTheme.muted }
        if window.state == .exhausted { return ZTheme.rose }
        guard let remaining = window.remainingPercent else { return ZTheme.muted }
        if remaining <= 10 { return ZTheme.rose }
        if remaining <= 25 { return ZTheme.amber }
        return ZTheme.green
    }

    private func quotaUpdatedText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm 更新" : "M月d日 HH:mm 更新"
        return formatter.string(from: date)
    }

    private func quotaResetText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M月d日 HH:mm"
        let clock = formatter.string(from: date)
        let remain = date.timeIntervalSinceNow
        if remain <= 0 { return "快到了 · \(clock)" }
        let totalMinutes = Int(remain / 60)
        let days = totalMinutes / 1440
        let hours = (totalMinutes % 1440) / 60
        let minutes = totalMinutes % 60
        let left: String
        if days > 0 {
            left = "\(days) 天 \(hours) 小时"
        } else if hours > 0 {
            left = "\(hours) 小时 \(minutes) 分"
        } else {
            left = "\(max(1, minutes)) 分钟"
        }
        return "\(left)后 · \(clock)"
    }

    // MARK: - 模型 · API key（MiniMax 主 + DeepSeek 可选；同一张卡直接展开）

    private var apiKeyBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockHeader("API key", "只存在本机钥匙串，不写入账本、日志和快照。")

            compactCard {
                VStack(alignment: .leading, spacing: 0) {
                    Text("MiniMax · 对话 / 生图 / 语音")
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.muted)
                    SecureField(
                        "",
                        text: $draft,
                        prompt: Text("粘贴 API key").foregroundColor(ZTheme.placeholder)
                    )
                    .textFieldStyle(.plain)
                    .font(ZTheme.mono(10.5))
                    .foregroundStyle(ZTheme.ink)
                    .focused($fieldFocused)
                    .onSubmit(save)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.paper))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                fieldFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1
                            )
                    )
                    .padding(.top, 4)
                    .accessibilityLabel("MiniMax API key")

                    HStack(spacing: 5) {
                        Circle().fill(stateColor).frame(width: 6, height: 6)
                        Text(model.apiKeyState.text)
                            .font(ZTheme.mono(8.5, .medium))
                            .foregroundStyle(stateColor)
                        if let saveError {
                            Text(saveError)
                                .font(ZTheme.mono(8.5))
                                .foregroundStyle(ZTheme.rose)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        compactButton(
                            "保存 MiniMax key", color: ZTheme.green, filled: true, disabled: trimmed.isEmpty,
                            help: "保存到钥匙串", action: save
                        )
                    }
                    .padding(.top, 6)
                }

                hairline().padding(.top, 8)

                deepSeekKeySection
                    .padding(.top, 7)
            }
            .padding(.top, 6)
        }
    }

    /// DeepSeek 可选 key（联网搜索 / 读网页）：直接展开在同一张卡里，不再折叠。
    private var deepSeekKeySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text("DeepSeek · 联网搜索 / 读网页（可选）")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Circle()
                    .fill(model.deepSeekKeyConfigured ? ZTheme.green : ZTheme.muted)
                    .frame(width: 5, height: 5)
                Text(model.deepSeekKeyConfigured ? "已配" : "未配")
                    .font(ZTheme.mono(8.5, .medium))
                    .foregroundStyle(model.deepSeekKeyConfigured ? ZTheme.green : ZTheme.muted)
            }
            SecureField(
                "",
                text: $deepSeekDraft,
                prompt: Text("粘贴 DeepSeek API key").foregroundColor(ZTheme.placeholder)
            )
            .textFieldStyle(.plain)
            .font(ZTheme.mono(10.5))
            .foregroundStyle(ZTheme.ink)
            .focused($deepSeekFocused)
            .onSubmit(saveDeepSeek)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.paper))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        deepSeekFocused ? ZTheme.green.opacity(0.5) : ZTheme.line, lineWidth: 1
                    )
            )
            .padding(.top, 4)
            .accessibilityLabel("DeepSeek API key")

            HStack(spacing: 5) {
                Text(
                    model.deepSeekKeyConfigured
                        ? "已配 · 联网工具可用"
                        : "未配 · 不给\(model.selfProfile.pronoun) web_search / web_fetch"
                )
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .lineLimit(1)
                if let deepSeekError {
                    Text(deepSeekError)
                        .font(ZTheme.mono(8.5))
                        .foregroundStyle(ZTheme.rose)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if model.deepSeekKeyConfigured {
                    compactButton(
                        "清除 DeepSeek key", color: ZTheme.muted,
                        help: "删掉钥匙串里的 DeepSeek key；下一回合不再给联网工具",
                        action: clearDeepSeek
                    )
                }
                compactButton(
                    "保存 DeepSeek key", color: ZTheme.green, filled: true, disabled: deepSeekTrimmed.isEmpty,
                    help: "保存到钥匙串（不校验）", action: saveDeepSeek
                )
            }
            .padding(.top, 6)
            noteText("只用于联网搜索和读网页；对话 / 生图 / 语音仍走 MiniMax；只存本机钥匙串，不进账本。")
                .padding(.top, 5)
        }
    }

    // MARK: - 模型 · 模型与思考（即时保存；全部直接展开）

    private var modelThinkingBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockHeader("模型与思考", "每个场景各选一只模型和思考强度；生图按张计费，每次先问你。改动立即生效。")

            compactCard {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(ModelRoutes.Scene.allCases.enumerated()), id: \.offset) { index, scene in
                        if index > 0 { hairline() }
                        sceneRow(scene)
                    }
                    hairline()
                    HStack(spacing: 6) {
                        Text("生图")
                            .font(ZTheme.sans(10.5))
                            .foregroundStyle(ZTheme.ink)
                            .frame(width: 46, alignment: .leading)
                        dropdown(
                            title: model.imageQuality.pickerTitle,
                            width: 236,
                            options: ImageQuality.allCases.map { ($0.rawValue, $0.pickerTitle) },
                            selected: model.imageQuality.rawValue
                        ) { raw in
                            guard let quality = ImageQuality(rawValue: raw) else { return }
                            writeImageQuality(quality)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                }
            }
            .padding(.top, 6)

            if model.apiKeyState == .missing {
                noteText("还没配 key，先在上面填 MiniMax key")
                    .padding(.top, 6)
            }
            if let imageError {
                errorLine(imageError)
            }
            noteText("思考强度影响延迟和用量；对话更换模型不影响\(model.selfProfile.pronoun)记得的东西。")
                .padding(.top, 6)
        }
    }

    /// 场景行：无独立卡片（同一张卡内用细线分隔），避免卡片套卡片。
    private func sceneRow(_ scene: ModelRoutes.Scene) -> some View {
        let route = model.routes[scene]
        let spec = ModelCatalog.spec(requestID: route.model) ?? ModelCatalog.m4
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(scene.displayName)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink)
                    .frame(width: 46, alignment: .leading)
                dropdown(
                    title: spec.displayName,
                    width: 164,
                    options: ModelCatalog.all.map { ($0.requestID, $0.displayName) },
                    selected: route.model
                ) { requestID in
                    chooseModel(scene, requestID: requestID)
                }
                dropdown(
                    title: route.thinking.displayName,
                    width: 78,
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
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.rose)
                    .lineLimit(1)
                    .padding(.leading, 51)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dropdown(
        title: String,
        width: CGFloat,
        options: [(id: String, label: String)],
        selected: String,
        onPick: @escaping (String) -> Void
    ) -> some View {
        CompactMenu(
            title: title,
            width: width,
            options: options,
            selected: selected,
            onPick: onPick
        )
    }

    // MARK: - 模型 · 用量（P10.1 用量统计 + 每日预算）

    private var usageBlock: some View {
        let week = model.usageReport.week
        return VStack(alignment: .leading, spacing: 0) {
            blockHeader("用量", "本周 token 与估算花费；每日预算到了会按规则降级后台和主动，不会拦你发来的对话。")

            compactCard {
                if week.isEmpty {
                    Text("还没有用量记录")
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.muted)
                } else {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本周 token")
                                .font(ZTheme.mono(8))
                                .foregroundStyle(ZTheme.muted)
                            Text(tokenText(week.totalTokens))
                                .font(ZTheme.serif(15, .semibold))
                                .foregroundStyle(ZTheme.ink)
                            Text("入 \(tokenText(week.promptTokens)) · 出 \(tokenText(week.completionTokens))")
                                .font(ZTheme.mono(8))
                                .foregroundStyle(ZTheme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("估算花费")
                                .font(ZTheme.mono(8))
                                .foregroundStyle(ZTheme.muted)
                            Text(usageCNYText(week.totalCNY))
                                .font(ZTheme.serif(15, .semibold))
                                .foregroundStyle(ZTheme.ink)
                            Text(ModelPricing.estimateNote)
                                .font(ZTheme.mono(8))
                                .foregroundStyle(ZTheme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    usageBreakdown(week)
                        .padding(.top, 6)
                    Text("只算已入账的用量（对话 / 主动 / 夜间 / 生图）；心跳判定与工作台 worker 的 token 暂未入账。")
                        .font(ZTheme.mono(8))
                        .foregroundStyle(ZTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
            .padding(.top, 6)

            compactCard {
                HStack(spacing: 6) {
                    Text("每日 token 预算")
                        .font(ZTheme.sans(10.5))
                        .foregroundStyle(ZTheme.ink)
                    Spacer(minLength: 6)
                    TextField(
                        "",
                        text: $usageBudgetDraft,
                        prompt: Text("留空 = 不设限").foregroundColor(ZTheme.placeholder)
                    )
                    .textFieldStyle(.plain)
                    .font(ZTheme.mono(10.5))
                    .foregroundStyle(ZTheme.ink)
                    .focused($usageBudgetFocused)
                    .onSubmit(saveUsageBudget)
                    .frame(width: 104)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.paper)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                usageBudgetFocused ? ZTheme.green.opacity(0.5) : ZTheme.line,
                                lineWidth: 1
                            )
                    )
                    .accessibilityLabel("每日 token 预算")
                    compactButton(
                        "保存预算", color: ZTheme.green, filled: true,
                        help: "保存每日 token 预算；留空保存 = 不设限"
                    ) {
                        saveUsageBudget()
                    }
                }
                HStack(spacing: 4) {
                    if let budget = model.usageConfig.effectiveBudget {
                        let used = model.usageReport.today.totalTokens
                        Text("今天已用 \(tokenText(used)) / \(tokenText(budget))")
                            .font(ZTheme.mono(8.5, .medium))
                            .foregroundStyle(used >= budget ? ZTheme.amber : ZTheme.muted)
                        if model.usageDegradedToday {
                            Text("· 已按预算降级")
                                .font(ZTheme.mono(8.5, .medium))
                                .foregroundStyle(ZTheme.amber)
                        }
                    } else {
                        Text("不设限：只用不拦")
                            .font(ZTheme.mono(8.5, .medium))
                            .foregroundStyle(ZTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 5)
                Text("默认 100 万 token / 天。降到预算后：后台（夜间整理 / 心跳判定 / 工作台 worker）先降 Flash 档，仍超就今天跳过；主动（心跳 / 定时 / 事件 / 清晨简报 / 周记）全停；你发来的对话照常回、不拦不降档；安全与红线类不降级。次日零点自动恢复。")
                    .font(ZTheme.mono(8))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
                    .help("预算只按今天已入账的 token（对话 / 主动 / 夜间）判定；心跳判定与工作台 worker 的 token 暂未入账。")
            }
            .padding(.top, 6)
            if let usageError {
                errorLine(usageError)
            }
        }
    }

    @ViewBuilder
    private func usageBreakdown(_ bucket: UsageBucket) -> some View {
        let conversation = max(0, bucket.conversationTokens)
        let proactive = max(0, bucket.proactiveTokens)
        let nightly = max(0, bucket.nightlyTokens)
        let total = conversation + proactive + nightly
        if total > 0 {
            VStack(alignment: .leading, spacing: 3) {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        if conversation > 0 {
                            Rectangle().fill(ZTheme.green)
                                .frame(width: geo.size.width * CGFloat(conversation) / CGFloat(total))
                        }
                        if proactive > 0 {
                            Rectangle().fill(ZTheme.amber)
                                .frame(width: geo.size.width * CGFloat(proactive) / CGFloat(total))
                        }
                        if nightly > 0 {
                            Rectangle().fill(ZTheme.ink2.opacity(0.45))
                                .frame(width: geo.size.width * CGFloat(nightly) / CGFloat(total))
                        }
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 5)
                Text(usageBreakdownText(bucket))
                    .font(ZTheme.mono(8))
                    .foregroundStyle(ZTheme.muted)
            }
        }
    }

    private func usageBreakdownText(_ bucket: UsageBucket) -> String {
        var parts: [String] = []
        let total = bucket.conversationTokens + bucket.proactiveTokens + bucket.nightlyTokens
        if total > 0 {
            let conv = Int((Double(bucket.conversationTokens) / Double(total) * 100).rounded())
            let pro = Int((Double(bucket.proactiveTokens) / Double(total) * 100).rounded())
            let night = max(0, 100 - conv - pro)
            parts.append("对话 \(conv)%")
            if bucket.proactiveTokens > 0 { parts.append("主动 \(pro)%") }
            if bucket.nightlyTokens > 0 { parts.append("夜间 \(night)%") }
        }
        if bucket.imageCount > 0 {
            parts.append("生图 \(bucket.imageCount) 张 ¥\(String(format: "%.2f", bucket.imageCNY))")
        }
        if bucket.otherCNY > 0 {
            parts.append("其它 ¥\(String(format: "%.2f", bucket.otherCNY))")
        }
        return parts.isEmpty ? "暂无构成" : parts.joined(separator: " · ")
    }

    private func tokenText(_ count: Int) -> String {
        guard count > 0 else { return "0" }
        if count >= 10_000 {
            let wan = Double(count) / 10_000
            return wan >= 100 ? String(format: "%.0f 万", wan) : String(format: "%.1f 万", wan)
        }
        return "\(count)"
    }

    private func usageCNYText(_ value: Double) -> String {
        if value <= 0 { return "¥0.00" }
        if value < 0.01 { return "不到 ¥0.01" }
        return String(format: "¥%.2f", value)
    }

    private func syncUsageBudgetDraft(_ config: UsageConfig) {
        guard !usageBudgetFocused else { return }
        let text = config.dailyTokenBudget.map(String.init) ?? ""
        if usageBudgetDraft != text { usageBudgetDraft = text }
    }

    private func saveUsageBudget() {
        let raw = usageBudgetDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens: Int?
        if raw.isEmpty {
            tokens = nil
        } else if let value = Int(raw), value > 0 {
            tokens = value
        } else {
            usageError = "填正整数（token / 天），或留空 = 不设限"
            return
        }
        usageError = nil
        Task { @MainActor in
            if let error = await model.setUsageBudget(tokens) {
                usageError = error
            } else {
                usageBudgetDraft = model.usageConfig.dailyTokenBudget.map(String.init) ?? ""
            }
        }
    }

    // MARK: - 记忆页（关系初始与自我设定 + 自唤醒 + 回顾与数据）

    // MARK: 自唤醒（P11.4 §7.1）

    private var selfWakeBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                blockTitle("自唤醒")
                Spacer(minLength: 6)
                Text("今日已受理 \(model.selfWakeUsedToday) / \(WakeLimits.selfWakeDailyLimit)")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .help("今日约下的自唤醒次数（含已触发 / 已取消），每天最多 \(WakeLimits.selfWakeDailyLimit) 次")
                    .accessibilityLabel("今日已受理 \(model.selfWakeUsedToday) / \(WakeLimits.selfWakeDailyLimit) 次自唤醒")
            }

            if model.armedWakes.isEmpty {
                compactCard {
                    Text("还没有约下的自唤醒")
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.muted)
                }
                .padding(.top, 5)
            } else {
                groupedCard {
                    ForEach(Array(model.armedWakes.enumerated()), id: \.element.id) { index, wake in
                        if index > 0 { hairline() }
                        selfWakeRow(wake)
                    }
                }
                .padding(.top, 5)
            }

            noteText("这是\(model.selfProfile.pronoun)自己定的醒来时间；取消不影响\(model.selfProfile.pronoun)别的自记。")
                .padding(.top, 5)
        }
    }

    private func selfWakeRow(_ wake: ProjectedWake) -> some View {
        let isSelfNote = wake.ownerKind == WakeOwnerKind.selfNote.rawValue
        let because = wake.because.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = because.count > 18 ? String(because.prefix(18)) + "…" : because
        var helpParts = [because.isEmpty ? "没写理由" : because]
        let check = wake.check.trimmingCharacters(in: .whitespacesAndNewlines)
        if !check.isEmpty { helpParts.append("检查：\(check)") }
        if let text = model.selfNoteText(id: wake.selfNoteID), !text.isEmpty {
            helpParts.append("自记：\(text)")
        }
        return HStack(spacing: 6) {
            Text(Self.selfWakeTimeLabel(wake.dueAt))
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.ink)
                .fixedSize()
            Text(isSelfNote ? "自记 ·" : "承诺 ·")
                .font(ZTheme.sans(9))
                .foregroundStyle(ZTheme.muted)
                .fixedSize()
            Text(short.isEmpty ? "—" : short)
                .font(ZTheme.sans(9.5))
                .foregroundStyle(ZTheme.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            compactButton(
                "取消", color: ZTheme.ink2,
                help: isSelfNote ? "取消这条自唤醒（不影响自记）" : "取消这条自唤醒"
            ) {
                model.cancelArmedWake(id: wake.id)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(helpParts.joined(separator: "\n"))
    }

    /// 自唤醒时间（今日 `HH:mm`；明日 `明天 HH:mm`；更远 `MM-dd HH:mm`）。
    private static func selfWakeTimeLabel(_ iso: String, now: Date = Date()) -> String {
        guard let date = Timestamp.parse(iso) else { return iso }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        let clock = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return clock }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return "明天 \(clock)"
        }
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private var reviewDataBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockTitle("回顾与数据")

            groupedCard {
                compactToggleRow(
                    "周记",
                    help: "每周一清晨发一条周记",
                    accessibility: "周记开关",
                    get: { model.lookbackConfig.weekly },
                    set: { model.setWeeklyEnabled($0) }
                )
                hairline()
                compactToggleRow(
                    "人际关系",
                    help: "在叙事层显示亲朋好友、宠物",
                    accessibility: "人际关系开关",
                    get: { !model.lookbackConfig.peopleHidden },
                    set: { model.setPeopleDrawerVisible($0) }
                )
                if !model.lookbackConfig.hiddenPeople.isEmpty {
                    hairline()
                    hiddenPeopleRow
                }
                hairline()
                exportRow
            }
            .padding(.top, 5)

            if let exportStatus {
                Text(exportStatus)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(exportStatus.hasPrefix("已导出") ? ZTheme.green : ZTheme.rose)
                    .lineLimit(2)
                    .padding(.top, 4)
            }
            if let narrativeNotice = model.narrativeNotice {
                Text(narrativeNotice)
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.rose)
                    .lineLimit(1)
                    .padding(.top, 4)
            }
        }
    }

    private var hiddenPeopleRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("已隐藏")
                .font(ZTheme.sans(9))
                .foregroundStyle(ZTheme.muted)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 60), spacing: 4, alignment: .leading)],
                alignment: .leading,
                spacing: 4
            ) {
                ForEach(model.lookbackConfig.hiddenPeople, id: \.self) { id in
                    let name = hiddenPersonName(id)
                    HStack(spacing: 3) {
                        Text(name)
                            .font(ZTheme.sans(9))
                            .foregroundStyle(ZTheme.ink2)
                            .lineLimit(1)
                        Button {
                            model.unhidePerson(id)
                        } label: {
                            Text("×")
                                .font(ZTheme.sans(9.5, .semibold))
                                .foregroundStyle(ZTheme.muted)
                                .frame(width: 12, height: 12)
                        }
                        .buttonStyle(.plain)
                        .help("重新显示 \(name)")
                        .accessibilityLabel("重新显示 \(name)")
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 3)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ZTheme.paper)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(ZTheme.line, lineWidth: 1)
                    )
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
    }

    private func hiddenPersonName(_ id: String) -> String {
        model.peopleBoard.hiddenPeople.first { $0.id == id }?.name
            ?? model.peopleBoard.people.first { $0.id == id }?.name
            ?? id
    }

    private var exportRow: some View {
        HStack(spacing: 6) {
            Text("导出包")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink)
            Spacer(minLength: 6)
            Toggle(isOn: $exportIncludeBlobs) {
                Text("带图片")
                    .font(ZTheme.sans(9.5))
                    .foregroundStyle(ZTheme.muted)
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .accessibilityLabel("导出包带图片 blobs")
            compactButton(
                model.exportingArchive ? "导出中…" : "导出包…",
                color: ZTheme.green,
                disabled: model.exportingArchive,
                help: "把账本（按隐私选项）导出成 .mangozpack；导入 / 硬删用 mangozctl import / scrub（见 README）",
                action: exportArchive
            )
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
    }

    // MARK: - 成长（P6.6 §9.5）

    private var selfSettingBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            blockTitle("关系初始与自我设定")

            groupedCard {
                relationRow
                hairline()
                genderRow
                hairline()
                traitsFoldRow
                if traitsExpanded {
                    hairline()
                    traitsRow
                    customTraitRow
                }
                hairline()
                compactToggleRow(
                    "冻结成长",
                    help: "冻结后自动修订与夜间提案全停，旧记录照常装配",
                    accessibility: "冻结成长开关",
                    get: { model.revisionBoard.isFrozen },
                    set: { model.setGrowthFrozen($0) }
                )
            }
            .padding(.top, 5)

            if model.revisionBoard.pendingCount > 0 {
                Text("待审修订 \(model.revisionBoard.pendingCount) 条 · 在叙事层「用户模型」里看")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.amber)
                    .padding(.top, 5)
            }
        }
    }

    private var traitsFoldRow: some View {
        let traits = model.selfProfile.traits + model.selfProfile.customTraits
        let summary = traits.isEmpty
            ? "还没选"
            : traits.joined(separator: " · ") + "（\(traits.count) 项）"
        return Button {
            traitsExpanded.toggle()
        } label: {
            HStack(spacing: 6) {
                Text("性格")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink)
                Text(summary)
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(traitsExpanded ? "▴" : "▸")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("展开 / 收起性格标签（点选，可多选）")
        .accessibilityLabel(traitsExpanded ? "收起性格" : "展开性格")
    }

    private var relationRow: some View {
        Button {
            // P7.1：关第二层进 P6 编辑态（M 不收起）
            model.closeSecondLayer()
            model.beginOnboardingEditing(openPanel: true)
        } label: {
            HStack(spacing: 6) {
                Text("关系初始")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink)
                Text(relationshipSummaryLine)
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("完善 ›")
                    .font(ZTheme.sans(9.5, .semibold))
                    .foregroundStyle(ZTheme.green)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开完善关系初始（3 个必答 + 4 个可补；预填当前答案，保存写一条新的 onboarding）")
        .accessibilityLabel("完善关系初始")
    }

    private var genderRow: some View {
        HStack(spacing: 6) {
            Text("性别")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.ink)
            Text("决定\(model.selfProfile.pronoun)的代词")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .lineLimit(1)
            Spacer(minLength: 6)
            dropdown(
                title: "\(model.selfProfile.gender.title) · \(model.selfProfile.pronoun)",
                width: 88,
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
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
    }

    private var traitsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("点选，可多选")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 48), spacing: 4, alignment: .leading)],
                alignment: .leading,
                spacing: 4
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
                            .font(ZTheme.sans(9, selected ? .semibold : .regular))
                            .foregroundStyle(selected ? ZTheme.green : ZTheme.ink2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? ZTheme.green.opacity(0.12) : ZTheme.paper)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(selected ? ZTheme.green.opacity(0.45) : ZTheme.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("性格标签 \(trait)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
    }

    private var customTraitRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.selfProfile.customTraits.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 56), spacing: 4, alignment: .leading)],
                    alignment: .leading,
                    spacing: 4
                ) {
                    ForEach(model.selfProfile.customTraits, id: \.self) { trait in
                        HStack(spacing: 3) {
                            Text(trait)
                                .font(ZTheme.sans(9))
                                .foregroundStyle(ZTheme.ink2)
                                .lineLimit(1)
                            Button {
                                saveSelfProfile(SelfProfileConfig(
                                    gender: model.selfProfile.gender, traits: model.selfProfile.traits,
                                    customTraits: model.selfProfile.customTraits.filter { $0 != trait }
                                ))
                            } label: {
                                Text("×")
                                    .font(ZTheme.sans(9.5, .semibold))
                                    .foregroundStyle(ZTheme.muted)
                                    .frame(width: 12, height: 12)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除补充性格 \(trait)")
                        }
                        .padding(.leading, 6)
                        .padding(.trailing, 3)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ZTheme.paper)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(ZTheme.line, lineWidth: 1)
                        )
                    }
                }
            }
            HStack(spacing: 5) {
                TextField(
                    "",
                    text: $traitDraft,
                    prompt: Text("补充性格标签…").foregroundColor(ZTheme.placeholder)
                )
                .textFieldStyle(.plain)
                .font(ZTheme.sans(10))
                .foregroundStyle(ZTheme.ink)
                .onSubmit(addCustomTrait)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.paper)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .accessibilityLabel("补充性格标签")

                compactButton(
                    "添加", color: ZTheme.green, disabled: traitTrimmed.isEmpty,
                    help: "最多 \(SelfProfileConfig.maxCustomTraits) 个，每个 ≤ \(SelfProfileConfig.maxCustomTraitLength) 字",
                    action: addCustomTrait
                )
            }
            if let selfProfileError { errorLine(selfProfileError) }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
    }


    private var relationshipSummaryLine: String {
        let answers = model.onboardingAnswers
        let name = answers?.name ?? "未填"
        let proactive = (answers?.proactive ?? .balanced).label
        return "\(name) · 主动：\(proactive)"
    }

    // MARK: - 红线条件卡（仅 activeEvalPolicy 非空时出现在模型与费用页底部）

    private var redlineConditionCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("红线降级进行中")
                .font(ZTheme.sans(10.5, .semibold))
                .foregroundStyle(ZTheme.rose)
            Text(redlinePolicySummary(model.activeEvalPolicy))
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
                confirmDialog = ZConfirmDialog(
                    title: "恢复默认？",
                    message: "会清空红线降级（暂停主动开口 / 静默覆盖 / 日上限减半），回到关系初始里的偏好；红线记录保留在账本。",
                    confirmTitle: "恢复默认",
                    destructive: true,
                    action: {
                        confirmDialog = nil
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

    private func redlinePolicySummary(_ policy: EvalPolicy) -> String {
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
        let trimmed = traitTrimmed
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

/// 设置层统一下拉框：扁平触发（文字 + 右侧小箭头，悬停浅底，无白框），
/// 点开用 popover 列选项（选中项绿字 + 对勾），避免系统 Menu 的蓝框 / 左箭头破坏纸感。
private struct CompactMenu: View {
    let title: String
    let width: CGFloat
    let options: [(id: String, label: String)]
    let selected: String
    let onPick: (String) -> Void

    @State private var open = false
    @State private var hovered = false

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(ZTheme.sans(10.5, .medium))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 6.5, weight: .semibold))
                    .foregroundStyle(ZTheme.muted)
            }
            .padding(.horizontal, 5)
            .frame(width: width, height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovered || open ? ZTheme.lineSoft : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(title)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(options, id: \.id) { option in
                    Button {
                        open = false
                        onPick(option.id)
                    } label: {
                        HStack(spacing: 6) {
                            Text(option.label)
                                .font(ZTheme.sans(10.5, option.id == selected ? .semibold : .regular))
                                .foregroundStyle(option.id == selected ? ZTheme.green : ZTheme.ink)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if option.id == selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(ZTheme.green)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .frame(minWidth: max(width, 96), alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(option.id == selected ? ZTheme.green.opacity(0.10) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.label)
                    .accessibilityAddTraits(option.id == selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(ZTheme.paper)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
