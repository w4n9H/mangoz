import SwiftUI
import AppKit
import QuartzCore
import UniformTypeIdentifiers
import MangoZCore

/// M 贴边面板（宽 380 pt，对齐 `docs/raw/mangoz-ui-prototype-v0.2.html` `.m-panel`）。
/// 头部（头像 / MangoZ / 状态 / 工具）· 消息流（按日分隔 / 用户右绿泡 / AI 左白泡）· 输入条 · 底栏。
/// P1 无审批卡 / 主动提醒 / 来源按钮（P2+ 接）；麦克风 / 图片按钮 P2a 加。
struct MView: View {
    @EnvironmentObject private var model: AppModel
    let onCollapse: () -> Void
    let onPinToggle: () -> Void
    /// P3.8：点工作行 → 打开独立「工作账单」弹窗（传回合 id）
    let onOpenWorkBill: (String) -> Void

    @State private var draft = ""
    /// 输入框高度（随正文行数增长 28 → 112pt；2026-12-30 多行输入）
    @State private var composerHeight: CGFloat = ComposerField.minHeight
    @State private var sendHovered = false
    @State private var inputFocused = false
    @StateObject private var speech = SpeechInput()
    @State private var pendingImage: PendingImage?
    @State private var intakeMessage: String?
    @State private var dropTargeted = false
    @State private var draftFromVoice = false
    /// P3.7：点过「放着不管」本地折叠的卡（不改账本，卡仍未决）
    @State private var collapsedCards: Set<String> = []
    /// 审批卡预览过长时点过「展开看全文」的卡（只影响卡面展示，不改账本）
    @State private var expandedCards: Set<String> = []
    /// P3.7：点问询卡「自己写…」后，下一条发的消息带这张卡的 `ask_id`
    @State private var answeringAskID: String?
    /// 自动跟底的合并器：审批卡 / 回合结束会连着改多处状态，合并成一次「不带动画」的滚底
    @State private var bottomScroll = BottomScrollCoalescer()
    /// P8.3：workBar 悬停加深
    @State private var workBarHovered = false
    /// 订阅额度刷新小圆圈悬停
    @State private var quotaHovered = false
    /// 长回复折叠（2026-12-29）：展开态按 message.seq 记本地视图状态（不改账本，重开面板回到折叠态）
    @State private var expandedBubbles: Set<Int64> = []
    /// 老图展开（2026-12-30）：超过 1 小时的消息里的图片默认收起成一行，点开后按 message.seq 记本地展开态
    @State private var revealedImages: Set<Int64> = []
    /// AI 气泡正文自然高度（折叠判断用，由 BubbleHeightPreferenceKey 回填）
    @State private var bubbleNaturalHeights: [Int64: CGFloat] = [:]

    private static let maxBubbleWidth: CGFloat = ZLayout.mBubbleMaxWidth
    /// 长回复折叠阈值：AI 气泡正文自然高超过 300pt 就折成折叠态（截到 240pt + 尾行「展开全文 · N 字」）；
    /// 展开态封顶 300pt 在气泡内滚（不是把气泡拉到全文高度）。
    private static let bubbleFoldThreshold: CGFloat = 300
    private static let bubbleCollapsedHeight: CGFloat = 240
    private static let bubbleExpandedMaxHeight: CGFloat = 300
    /// 首次量高回填前的保护：字数明显超一屏的（≈15 行 × 24 字）先按折叠态画，避免首帧闪一下全高。
    private static let bubbleFoldPresumedChars = 360
    /// 用户输入气泡单独一套更短的阈值（2026-12-30）：人打的字默认只露约 6 行（120pt），超过 160pt 就折；
    /// 展开封顶 240pt 框内滚（比 AI 的 300pt 矮）；不等于 AI 气泡的 300 / 240 / 300。
    private static let userBubbleFoldThreshold: CGFloat = 160
    private static let userBubbleCollapsedHeight: CGFloat = 120
    private static let userBubbleExpandedMaxHeight: CGFloat = 240
    /// 首次量高回填前：>150 字（≈6 行 × 24 字）先按折叠态画。
    private static let userBubbleFoldPresumedChars = 150
    /// 老图默认收起（2026-12-30）：消息超过 1 小时，图片不直接展开，只占一行「图片 · N 小时前 · 展开」，点开再显示。
    private static let imageCollapseAge: TimeInterval = 3_600

    private var speechBusy: Bool {
        switch speech.state {
        case .recording, .transcribing: return true
        case .idle, .failed: return false
        }
    }

    private var canSubmit: Bool {
        !model.isWriting && !speechBusy
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingImage != nil)
    }

    private var hasDraftContent: Bool {
        !draft.isEmpty || pendingImage != nil
    }

    /// 访问档位选择（普通模式 / 时间盒 30 分钟 / 完全访问）：M 输入条底部下拉，写入 `meta.access` 持久化（后续会话沿用）。
    /// 时间盒显示倒计时（「还剩 18 分钟」），菜单里可「结束时间盒」立刻回普通。
    private var accessModePicker: some View {
        let elevated = model.accessMode != .normal
        let title: String = {
            if model.accessMode == .timeBoxed, let remaining = model.accessTimeBoxRemainingText {
                return "时间盒 · \(remaining)"
            }
            return model.accessMode.title
        }()
        return HStack(spacing: 6) {
            // 圆点放在 Menu 外：Menu 的 label 会统一套菜单前景色（形状 / SF Symbol 着色都会被吞），
            // 放在外面才能像头部「● 在的」一样按普通 / 时间盒 / 完全访问着色。
            PulseDot(color: elevated ? ZTheme.amber : ZTheme.green)
                .allowsHitTesting(false)
            Menu {
                ForEach(AccessMode.allCases, id: \.rawValue) { mode in
                    Button {
                        Task { await model.setAccessMode(mode) }
                    } label: {
                        if mode == model.accessMode {
                            Label(mode.menuTitle, systemImage: "checkmark")
                        } else {
                            Text(mode.menuTitle)
                        }
                    }
                }
                if model.accessMode == .timeBoxed {
                    Divider()
                    Button("结束时间盒") {
                        Task { await model.setAccessMode(.normal) }
                    }
                }
            } label: {
                Text(title)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .fixedSize()
        .help(model.accessMode.detail)
        .accessibilityLabel("访问模式：\(model.accessMode.title)")
    }

    /// 订阅额度（M 输入条底部、ESC 左侧）：剩余百分比「5h xx% / 1week xx%」+ 刷新小圆圈。
    /// 颜色按剩余量：正常绿 / ≤25% 琥珀 / ≤10% 或已用尽玫红；无 Key 不占位，失败显示「额度 —」并 hover 给原因。
    @ViewBuilder
    private var quotaInline: some View {
        if let snapshot = model.quotaSnapshot {
            HStack(spacing: 5) {
                quotaWindowLabel("5h", snapshot.fiveHour)
                Text("/")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(Color(hex: 0xACA79B))
                quotaWindowLabel("1week", snapshot.weekly)
                quotaRefreshButton
            }
            .fixedSize()
            .help(quotaHelpText(snapshot))
        } else if model.quotaLoading {
            HStack(spacing: 4) {
                Text("5h …")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                quotaRefreshButton
            }
            .fixedSize()
            .help("正在查询订阅额度…")
        } else if model.hasStoredKey, let error = model.quotaError {
            HStack(spacing: 4) {
                Text("额度 —")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                quotaRefreshButton
            }
            .fixedSize()
            .help("订阅额度查询失败：\(error)")
        }
    }

    private func quotaWindowLabel(_ label: String, _ window: QuotaWindow) -> some View {
        let value: String
        if let remaining = window.remainingPercent {
            value = "\(Int(remaining.rounded()))%"
        } else {
            value = "—"
        }
        return HStack(spacing: 3) {
            Text(label)
                .font(ZTheme.mono(9))
                .foregroundStyle(Color(hex: 0xACA79B))
            Text(value)
                .font(ZTheme.mono(9, .medium))
                .foregroundStyle(quotaTone(window))
        }
    }

    private var quotaRefreshButton: some View {
        Button {
            Task { await model.refreshQuota(force: true) }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(quotaHovered ? ZTheme.green : ZTheme.muted)
                .opacity(model.quotaLoading ? 0.35 : 1)
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.quotaLoading)
        .onHover { quotaHovered = $0 }
        .help("刷新订阅额度（只读，不写账本）")
        .accessibilityLabel("刷新订阅额度")
    }

    private func quotaTone(_ window: QuotaWindow) -> Color {
        if window.state == .unlimited { return ZTheme.muted }
        if window.state == .exhausted { return ZTheme.rose }
        guard let remaining = window.remainingPercent else { return ZTheme.muted }
        if remaining <= 10 { return ZTheme.rose }
        if remaining <= 25 { return ZTheme.amber }
        return ZTheme.green
    }

    private func quotaHelpText(_ snapshot: QuotaSnapshot) -> String {
        var lines: [String] = ["订阅额度 · \(model.quotaPlan.title)（显示剩余百分比）"]
        lines.append("5 小时窗口：\(quotaHelpWindow(snapshot.fiveHour))")
        lines.append("周窗口：\(quotaHelpWindow(snapshot.weekly))")
        if let reset = snapshot.fiveHour.resetsAt, snapshot.fiveHour.state != .unlimited {
            lines.append("5h 重置：\(quotaTimeText(reset))")
        }
        if let reset = snapshot.weekly.resetsAt, snapshot.weekly.state != .unlimited {
            lines.append("周重置：\(quotaTimeText(reset))")
        }
        if let updated = model.quotaUpdatedAt {
            lines.append("更新于 \(quotaClockText(updated))")
        }
        if let error = model.quotaError {
            lines.append("上次刷新失败：\(error)")
        }
        lines.append("点小圆圈刷新；设置 → 模型与思考 可切换 Token Plan / M Plan")
        return lines.joined(separator: "\n")
    }

    private func quotaHelpWindow(_ window: QuotaWindow) -> String {
        switch window.state {
        case .unlimited:
            return "无此窗口限制"
        case .exhausted:
            return "已用尽（剩 0%）"
        case .unknown:
            return "未返回"
        case .normal:
            guard let used = window.usedPercent, let remaining = window.remainingPercent else {
                return "未返回"
            }
            return "已用 \(Int(used.rounded()))% · 剩 \(Int(remaining.rounded()))%"
        }
    }

    private func quotaTimeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    private func quotaClockText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.showOnboarding {
                // P6.6：首启引导 / 关系初始编辑态替换对话区与输入条（顶栏由 OnboardingView 自带）
                OnboardingView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // P5.8：叙事层（第二层）对齐 raw 原型——不保留 M 自带顶栏（头像 / MangoZ / 在的 / 工具钮），
                // 由叙事层自己的头部（‹ 返回 + 「她记得的你」+ 导出）占满顶部。
                // P7.1：叙事层 / 设置层同为第二层（互斥），第二层打开时都不显示 M 自带顶栏。
                if model.secondLayer == nil {
                    header
                }
                // P5.7 性能：对话流常驻（第二层打开时只盖在上面 / 关透明、不接事件），
                // 切层不销毁重建长对话（保留滚动位置、已解码 Markdown 与图片），LazyVStack 本就只实例化可见行。
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        stream
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // P8.3：固定状态条在消息滚动区之外、输入框正上方（不随对话滚动、不重复出现）
                        workBar
                        composer
                    }
                    .opacity(model.secondLayer == nil ? 1 : 0)
                    .allowsHitTesting(model.secondLayer == nil)
                    .accessibilityHidden(model.secondLayer != nil)

                    switch model.secondLayer {
                    case .narrative:
                        NarrativeLayerView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(ZTheme.paper)
                    case .settings:
                        SettingsLayerView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(ZTheme.paper)
                    case nil:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 内容按面板左圆角裁剪：composer 自己的方角纸底（0.94）不能溢出到左下圆角外
        .clipShape(LeftRoundedRectangle(radius: 18))
        .background(
            // 阴影只挂在背景形状上：若挂在整个 MView 根上，SwiftUI 会把子内容（气泡 / 输入条等）的阴影
            // 一并投到纸底上，面板内部出现一圈圈灰晕、压暗 #FFFDF9；挂背景形状上则只保留外投影。
            LeftRoundedRectangle(radius: 18)
                .fill(ZTheme.paper)
                .shadow(color: ZTheme.shadow.opacity(0.16), radius: 24, x: -12, y: 2)
        )
        .overlay(
            LeftRoundedRectangle(radius: 18)
                .stroke(ZTheme.line, lineWidth: 1)
        )
        .overlay(
            LeftRoundedRectangle(radius: 18)
                .stroke(ZTheme.green.opacity(dropTargeted ? 0.55 : 0), lineWidth: 2)
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: $dropTargeted) { providers in
            ImageIntake.loadDropped(providers: providers) { outcome in
                handleIntakeOutcome(outcome)
            }
            return true
        }
        .onAppear {
            speech.configure(
                root: model.dataRoot,
                apiKeyProvider: { AppModel.speechAPIKey() },
                onModalHold: { active in
                    if active { model.beginModalHold() } else { model.endModalHold() }
                },
                onInsert: { inserted in
                    if !model.composerBridge.insert(inserted) {
                        draft += inserted
                    }
                    draftFromVoice = true
                }
            )
        }
        .onChange(of: model.focusTick) { _, _ in
            // 只记下聚焦请求，由 bridge 在下一 runloop / 视图挂上后落第一响应者（不在 SwiftUI 更新里同步改焦点）
            model.composerBridge.focus()
        }
        .onChange(of: model.secondLayer) { _, layer in
            // 对话流常驻后，切进第二层（叙事 / 设置）要让隐藏的输入框放弃第一响应者（否则键盘仍打进草稿）
            if layer != nil { model.composerBridge.blur() }
        }
        .onChange(of: model.showOnboarding) { _, show in
            // P6.6：进入引导 / 编辑态同样让隐藏输入框失焦
            if show { model.composerBridge.blur() }
        }
        .onChange(of: model.approvals) { _, _ in
            // 已决的卡不再挂在「回答这张卡」状态上
            if let askID = answeringAskID,
               !model.approvals.contains(where: { $0.id == askID && $0.status == ApprovalStatus.requested.rawValue }) {
                answeringAskID = nil
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 9) {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    ZAvatar(size: 34)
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
                    active: model.narrativeOpen,
                    enabled: true,
                    help: "\(model.selfProfile.pronoun)记得的你（叙事层）",
                    action: {
                        let wasOpen = model.narrativeOpen
                        model.toggleNarrative()
                        if wasOpen { model.requestInputFocus() }
                    }
                )
                ToolButton(
                    icon: .sliders,
                    active: model.settingsOpen,
                    enabled: true,
                    help: "设置",
                    action: {
                        model.toggleSettings()
                    }
                )
                ToolButton(
                    icon: .workbench,
                    active: false,
                    enabled: true,
                    help: "工作台（后台任务队列）",
                    action: {
                        model.openWorkbench()
                    }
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
                    let rows = feedEntries()
                    if model.hasEarlierMessages {
                        Button {
                            // 先记住当前最上面那条，前插更早消息后把视图钉回它（不跳走）
                            let anchor = model.messages.first?.seq
                            model.loadEarlierMessages()
                            if let anchor {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    proxy.scrollTo("msg-\(anchor)", anchor: .top)
                                }
                            }
                        } label: {
                            Text("加载更早的消息")
                                .font(ZTheme.mono(9.5, .medium))
                                .foregroundStyle(ZTheme.muted)
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("往上翻更早的对话（每次 100 条，从本地投影读）")
                    }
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
                            case .bill(let bill):
                                billRow(bill)
                            case .card(let card):
                                cardRow(card)
                                    .id("card-\(card.id)")
                            }
                        }
                    }
                    if model.isWriting {
                        workingRow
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
            // 底色强制纸色：macOS 的 ScrollView 会自带中性白底，不压住会把暖纸底盖成冷白
            .scrollContentBackground(.hidden)
            .background(ZTheme.paper)
            .onPreferenceChange(BubbleHeightPreferenceKey.self) { measured in
                guard !measured.isEmpty else { return }
                var next = bubbleNaturalHeights
                for (seq, height) in measured { next[seq] = height }
                if next != bubbleNaturalHeights { bubbleNaturalHeights = next }
            }
            .modifier(InitialBottomAnchor())
            .onAppear {
                if let id = model.focusCardID {
                    scrollToCard(proxy, id: id, animated: false)
                } else {
                    scrollToBottom(proxy, animated: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        scrollToBottom(proxy, animated: false)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                        scrollToBottom(proxy, animated: false)
                    }
                }
            }
            .onChange(of: model.streamRevision) { _, _ in scheduleBottomScroll(proxy) }
            .onChange(of: model.approvals) { _, _ in scheduleBottomScroll(proxy) }
            .onChange(of: model.isWriting) { _, _ in scheduleBottomScroll(proxy) }
            .onChange(of: model.liveActivity) { _, _ in scheduleBottomScroll(proxy) }
            .onChange(of: model.focusTick) { _, _ in scheduleBottomScroll(proxy) }
            .onChange(of: model.focusCardTick) { _, _ in
                if let id = model.focusCardID {
                    scrollToCard(proxy, id: id, animated: true)
                }
            }
        }
    }

    /// 合并自动滚底：等布局量完新卡高度再滚一次，不带动画。
    /// 原来每个 onChange 各起一次 `withAnimation(scrollTo)`：审批卡插入时 approvals / feedEvents /
    /// isWriting / liveActivity 连着变，几次动画互相抢目标、卡高还没量完就贴底 → 对话区持续抖动，
    /// 只有手动滚一下滚轮（打断 AppKit 滚动动画）才停。
    private func scheduleBottomScroll(_ proxy: ScrollViewProxy) {
        bottomScroll.schedule {
            proxy.scrollTo("m-stream-bottom", anchor: .bottom)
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

    /// S「去看」→ 滚到最早到期的卡（等布局完成后）。
    private func scrollToCard(_ proxy: ScrollViewProxy, id: String, animated: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            if animated {
                withAnimation(.easeOut(duration: 0.24)) {
                    proxy.scrollTo("card-\(id)", anchor: .center)
                }
            } else {
                proxy.scrollTo("card-\(id)", anchor: .center)
            }
        }
    }

    /// 时间流：消息 + 每回合一行工作行（账单）+ 卡（P3.8 `ToolFeed.items` 合并；不内联逐条工具行）。
    /// 合并结果由 `AppModel.feedItems` 在投影刷新时缓存，这里只做按日分组（O(n) 轻量）。
    private func feedEntries() -> [FeedEntry] {
        let items = model.feedItems
        let liveTurn = model.isWriting ? model.liveTurnID : nil
        var entries: [FeedEntry] = []
        var lastDay: String?
        for item in items {
            switch item {
            case .message(let message):
                let day = TimeText.dayLine(fromISO: message.ts)
                if day != lastDay {
                    entries.append(FeedEntry(id: "day-\(day)", kind: .day(day)))
                    lastDay = day
                }
                entries.append(FeedEntry(id: "msg-\(message.seq)", kind: .message(message)))
            case .bill(let bill):
                if bill.turn == liveTurn { continue }
                entries.append(FeedEntry(id: "bill-\(bill.turn)", kind: .bill(bill)))
            case .card(let card):
                entries.append(FeedEntry(id: "card-\(card.id)", kind: .card(card)))
            }
        }
        return entries
    }

    @ViewBuilder
    private func messageRow(_ message: ProjectedMessage) -> some View {
        // 气泡宽度按原型 `.msg{max-width:86%}` 放宽到 93%（2026-12-28 右侧空白减半）：块级同宽、靠左对齐（用户 / AI 同左缘）。
        if message.role == "user" {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    if let blob = message.blob {
                        if isOldImageMessage(message) {
                            imageCollapseBar(message)
                            if revealedImages.contains(message.seq) {
                                MessageBlobView(ref: blob, root: model.dataRoot)
                            }
                        } else {
                            MessageBlobView(ref: blob, root: model.dataRoot)
                        }
                    }
                    if message.text.isEmpty, message.blob != nil {
                        imageOnlyStamp(message)
                    } else {
                        userBubble(message)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(width: Self.maxBubbleWidth, alignment: .leading)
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
                Spacer(minLength: 0)
            }
        } else {
            let images = message.turn.flatMap { model.turnImageBlobs[$0] } ?? []
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    aiName
                    if !images.isEmpty {
                        if isOldImageMessage(message) {
                            VStack(alignment: .leading, spacing: 6) {
                                imageCollapseBar(message)
                                if revealedImages.contains(message.seq) {
                                    ForEach(Array(images.enumerated()), id: \.offset) { _, blob in
                                        MessageBlobView(ref: blob, root: model.dataRoot)
                                    }
                                }
                            }
                            .padding(.top, 5)
                            .padding(.bottom, 6)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(images.enumerated()), id: \.offset) { _, blob in
                                    MessageBlobView(ref: blob, root: model.dataRoot)
                                }
                            }
                            .padding(.top, 5)
                            .padding(.bottom, 6)
                        }
                    }
                    aiBubble(message)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(width: Self.maxBubbleWidth, alignment: .leading)
                .background(Self.aiShape.fill(ZTheme.surface))
                .overlay(Self.aiShape.strokeBorder(ZTheme.line, lineWidth: 1))
                Spacer(minLength: 0)
            }
        }
    }

    /// 老图默认收起（2026-12-30）：消息时间超过 1 小时（`imageCollapseAge`）即判老图；近期图片照常直接显示。
    private func isOldImageMessage(_ message: ProjectedMessage) -> Bool {
        guard let ts = Timestamp.parse(message.ts) else { return false }
        return Date().timeIntervalSince(ts) >= Self.imageCollapseAge
    }

    /// 「26 分钟前 / 2 小时前 / 3 天前」。
    private func imageAgeText(_ message: ProjectedMessage) -> String {
        guard let ts = Timestamp.parse(message.ts) else { return "较早" }
        let seconds = max(0, Date().timeIntervalSince(ts))
        if seconds < 3_600 { return "\(max(1, Int(seconds / 60))) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3_600)) 小时前" }
        return "\(Int(seconds / 86_400)) 天前"
    }

    /// 老图折叠条：整行通栏（铺满气泡内容宽），收起态「图片 · N 小时前 · 展开」，展开态同一位置变「收起」。
    private func imageCollapseBar(_ message: ProjectedMessage) -> some View {
        let expanded = revealedImages.contains(message.seq)
        return Button {
            if expanded {
                revealedImages.remove(message.seq)
            } else {
                revealedImages.insert(message.seq)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "photo")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ZTheme.muted)
                Text("图片 · \(imageAgeText(message))")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.ink2)
                Spacer(minLength: 6)
                Text(expanded ? "收起" : "展开")
                    .font(ZTheme.sans(10, .semibold))
                    .foregroundStyle(ZTheme.green)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(ZTheme.lineSoft.opacity(0.35))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "收起图片" : "1 小时前的图片默认收起，点开展开")
        .accessibilityLabel(
            expanded
                ? "图片，\(imageAgeText(message))，点按收起"
                : "图片，\(imageAgeText(message))，点按展开"
        )
    }

    /// P3.8：回复中的工作行——单行 `工作中...[思考 N 次][工具调用 M 次]`，点击开独立「工作账单」弹窗。
    private var workingRow: some View {
        let thinking = model.liveActivity?.thinkingCount ?? 0
        let tools = model.liveActivity?.toolCount ?? 0
        let turn = model.liveTurnID ?? ""
        return Button {
            guard !turn.isEmpty else { return }
            onOpenWorkBill(turn)
        } label: {
            HStack(spacing: 6) {
                PulseDot(color: ZTheme.green)
                Text("工作中...")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.ink2)
                HStack(spacing: 0) {
                    statusChip("思考 \(thinking) 次", color: ZTheme.muted)
                    statusChip("工具调用 \(tools) 次", color: ZTheme.muted)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(turn.isEmpty)
        .help("点开看工作账单")
        .accessibilityLabel("工作中，思考 \(thinking) 次，工具调用 \(tools) 次")
        .padding(.horizontal, 2)
    }

    /// P3.8：已结束回合的工作行——`做完了 [思考 N 次][工具调用 M 次]`（有失败加琥珀 `[失败 K]`），点击开弹窗。
    private func billRow(_ bill: TurnBill) -> some View {
        let label = billLabel(bill)
        return Button {
            onOpenWorkBill(bill.turn)
        } label: {
            HStack(spacing: 6) {
                Text("做完了")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                HStack(spacing: 0) {
                    if let thinking = bill.thinkingCount {
                        statusChip("思考 \(thinking) 次", color: ZTheme.muted)
                    }
                    statusChip("工具调用 \(bill.toolCount) 次", color: ZTheme.muted)
                    if bill.failedCount > 0 {
                        statusChip("失败 \(bill.failedCount)", color: ZTheme.amber)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("点开看工作账单")
        .accessibilityLabel(label)
        .padding(.horizontal, 2)
    }

    private func billLabel(_ bill: TurnBill) -> String {
        var text = "做完了"
        if let thinking = bill.thinkingCount {
            text += "[思考 \(thinking) 次]"
        }
        text += "[工具调用 \(bill.toolCount) 次]"
        if bill.failedCount > 0 {
            text += "[失败 \(bill.failedCount)]"
        }
        return text
    }

    private func statusChip(_ text: String, color: Color) -> some View {
        Text("[\(text)]")
            .font(ZTheme.mono(9.5))
            .foregroundStyle(color)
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

    /// AI 气泡：块级 Markdown 渲染。末块是段落时走行内 + 同一行时间尾注（时间接在最后一行字后面，不单独占行）；
    /// 末块是列表 / 代码 / 表格等仍走块排版 + 尾部时间行。
    @ViewBuilder
    private func aiBubbleContent(_ message: ProjectedMessage) -> some View {
        let blocks = MDParser.parseCached(message.text)
        let time = TimeText.hhmm(fromISO: message.ts)
        if blocks.isEmpty {
            bubbleText(message, baseColor: ZTheme.ink)
        } else if case .paragraph(let last) = blocks[blocks.count - 1] {
            let prefix = Array(blocks.dropLast())
            if prefix.isEmpty {
                inlineBubble(message, text: last, time: time)
            } else {
                VStack(alignment: .leading, spacing: MDTune.blockSpacing) {
                    MarkdownBlocksView(blocks: prefix)
                    inlineBubble(message, text: last, time: time)
                }
                .help("账本第 \(message.seq) 行")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                MarkdownBlocksView(blocks: blocks)
                if !time.isEmpty {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Text(time)
                            .font(ZTheme.mono(9))
                            .foregroundStyle(ZTheme.muted)
                            .textSelection(.enabled)
                    }
                }
            }
            .help("账本第 \(message.seq) 行")
        }
    }

    /// 长回复气泡（2026-12-29）：自然高 ≤ 300pt 原样渲染；超过则折叠态截到 240pt + 尾行「展开全文 · N 字」，
    /// 点开后封顶 300pt 在气泡内滚（不是把气泡拉到全文高度；复用审批卡 / 代码块的折叠口径）。
    /// 展开态按 message.seq 记本地，不改账本；正文仍可选中复制。
    @ViewBuilder
    private func aiBubble(_ message: ProjectedMessage) -> some View {
        let natural = bubbleNaturalHeights[message.seq] ?? 0
        let folded = natural > Self.bubbleFoldThreshold
            || (natural == 0 && message.text.count > Self.bubbleFoldPresumedChars)
        let expanded = expandedBubbles.contains(message.seq)
        if folded && !expanded {
            measuredBubbleContent(message)
                .frame(height: Self.bubbleCollapsedHeight, alignment: .top)
                .clipped()
            bubbleFoldTail(message, expanded: false)
        } else if folded && expanded {
            ScrollView(.vertical) {
                measuredBubbleContent(message)
            }
            .frame(height: Self.bubbleExpandedMaxHeight)
            .scrollIndicators(.visible)
            bubbleFoldTail(message, expanded: true)
        } else {
            measuredBubbleContent(message)
        }
    }

    /// 正文 + 自然高度回填。`fixedSize(vertical:)` 让正文在 240pt 截断框里仍按完整高度布局（量到的是自然高而非截断高）。
    private func measuredBubbleContent(_ message: ProjectedMessage) -> some View {
        aiBubbleContent(message)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: BubbleHeightPreferenceKey.self,
                        value: [message.seq: proxy.size.height]
                    )
                }
            )
    }

    /// 长用户输入气泡（2026-12-30）：比 AI 气泡更短的独立阈值——自然高 ≤160pt 原样；超过折叠到 120pt + 尾行「展开全文 · N 字」，
    /// 点开封顶 240pt 框内滚 +「收起」。图片仍完整显示在折叠区上方，不裁。
    @ViewBuilder
    private func userBubble(_ message: ProjectedMessage) -> some View {
        let natural = bubbleNaturalHeights[message.seq] ?? 0
        let folded = natural > Self.userBubbleFoldThreshold
            || (natural == 0 && message.text.count > Self.userBubbleFoldPresumedChars)
        let expanded = expandedBubbles.contains(message.seq)
        if folded && !expanded {
            measuredUserText(message)
                .frame(height: Self.userBubbleCollapsedHeight, alignment: .top)
                .clipped()
            bubbleFoldTail(message, expanded: false)
        } else if folded && expanded {
            ScrollView(.vertical) {
                measuredUserText(message)
            }
            .frame(height: Self.userBubbleExpandedMaxHeight)
            .scrollIndicators(.visible)
            bubbleFoldTail(message, expanded: true)
        } else {
            measuredUserText(message)
        }
    }

    private func measuredUserText(_ message: ProjectedMessage) -> some View {
        bubbleText(message, baseColor: ZTheme.userText)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: BubbleHeightPreferenceKey.self,
                        value: [message.seq: proxy.size.height]
                    )
                }
            )
    }

    private func bubbleFoldTail(_ message: ProjectedMessage, expanded: Bool) -> some View {
        Button {
            if expanded {
                expandedBubbles.remove(message.seq)
            } else {
                expandedBubbles.insert(message.seq)
            }
        } label: {
            Text(expanded ? "收起" : "展开全文 · \(message.text.count) 字")
                .font(ZTheme.sans(10, .semibold))
                .foregroundStyle(ZTheme.green)
                .padding(.top, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "收起" : "在气泡里看全文（框内可滚，可选中复制）")
        .accessibilityLabel(expanded ? "收起" : "展开全文")
    }

    private func inlineBubble(
        _ message: ProjectedMessage, text: String, time: String
    ) -> some View {
        var attr = MDInline.attributed(text)
        if !time.isEmpty {
            var stamp = AttributedString("  \(time)")
            stamp.font = ZTheme.mono(9)
            stamp.foregroundColor = ZTheme.muted
            attr.append(stamp)
        }
        return Text(attr)
            .font(ZTheme.sans(12))
            .foregroundStyle(ZTheme.ink)
            .lineSpacing(MDTune.lineSpacing)
            .multilineTextAlignment(.leading)
            .textSelection(.enabled)
            .help("账本第 \(message.seq) 行")
    }

    private func bubbleText(_ message: ProjectedMessage, baseColor: Color) -> some View {
        var attr = AttributedString(message.text)
        attr.font = ZTheme.sans(12)
        attr.foregroundColor = baseColor
        let time = TimeText.hhmm(fromISO: message.ts)
        if !time.isEmpty {
            var stamp = AttributedString("  \(time)")
            stamp.font = ZTheme.mono(9)
            stamp.foregroundColor = ZTheme.muted
            attr.append(stamp)
        }
        return Text(attr)
            .lineSpacing(MDTune.lineSpacing)
            .multilineTextAlignment(.leading)
            .textSelection(.enabled)
            .help("账本第 \(message.seq) 行")
    }

    private func imageOnlyStamp(_ message: ProjectedMessage) -> some View {
        let time = TimeText.hhmm(fromISO: message.ts)
        return Text(time)
            .font(ZTheme.mono(9))
            .foregroundStyle(ZTheme.muted)
            .textSelection(.enabled)
            .help("账本第 \(message.seq) 行")
    }

    // MARK: - 工作台固定状态条（P8.3）

    /// P8.3：M 面板输入框上方固定状态条（`docs/P8-functional-design.md` §9.2）。
    /// 只要存在非终态任务（running / queued / needs_review / paused / failed / interrupted）就常驻；
    /// 全部结束 / 归档后整条隐藏不占位。状态点取最高优先级：待确认（琥珀，不脉冲）> 在跑（绿，脉冲）
    /// > 失败（玫红）> 已暂停 / 已中断 / 排队（灰蓝）；文字随 tone 变色。整条可点 → 打开工作台。
    private var workBar: some View {
        let active = model.workTasks.filter { !$0.status.isTerminal }
        let review = active.filter { $0.status == .needsReview }.count
        let running = active.filter { $0.status == .running }.count
        let queued = active.filter { $0.status == .queued }.count
        let failed = active.filter { $0.status == .failed }.count
        let paused = active.filter { $0.status == .paused }.count
        let interrupted = active.filter { $0.status == .interrupted }.count
        let tone: Color
        let pulses: Bool
        if review > 0 {
            tone = ZTheme.amber
            pulses = false
        } else if running > 0 {
            tone = ZTheme.green
            pulses = true
        } else if failed > 0 {
            tone = ZTheme.rose
            pulses = false
        } else {
            tone = Color(hex: 0x4B5B6B)
            pulses = false
        }
        let segments: [(label: String, count: Int)] = [
            ("个待确认", review), ("个在跑", running), ("个排队", queued),
            ("个失败", failed), ("个已暂停", paused), ("个已中断", interrupted),
        ].filter { $0.count > 0 }
        let summary = segments.prefix(4)
            .map { "\($0.count) \($0.label)" }
            .joined(separator: " · ")
        return Group {
            if active.isEmpty {
                EmptyView()
            } else {
                Button {
                    model.openWorkbench()
                } label: {
                    HStack(spacing: 5) {
                        if pulses {
                            PulseDot(color: tone)
                        } else {
                            Circle()
                                .fill(tone)
                                .frame(width: 6, height: 6)
                        }
                        Text("工作台")
                            .font(ZTheme.sans(10.5, .semibold))
                            .foregroundStyle(tone)
                        ForEach(Array(segments.prefix(4).enumerated()), id: \.offset) { index, seg in
                            if index > 0 {
                                Text("·")
                                    .font(ZTheme.mono(9))
                                    .foregroundStyle(ZTheme.muted.opacity(0.7))
                            }
                            Text("\(seg.count) \(seg.label)")
                                .font(ZTheme.mono(9.5))
                                .foregroundStyle(tone.opacity(0.88))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text("打开工作台 →")
                            .font(ZTheme.sans(10, .semibold))
                            .foregroundStyle(ZTheme.green)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(workBarHovered ? Color(hex: 0xF4EFE3) : Color(hex: 0xFBF9F3))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { workBarHovered = $0 }
                .overlay(alignment: .top) {
                    Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
                }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
                }
                .help("打开工作台：\(summary)")
                .accessibilityLabel("工作台，\(summary)，打开工作台")
            }
        }
    }

    // MARK: - 审批与问询卡（P3.7）

    private static let cardTagColor = Color(hex: 0x8B521F)
    private static let cardAmberSoft = Color(hex: 0xC97B3F, opacity: 0.14)
    /// 审批预览折叠口径：M 卡内宽约 300 pt，等宽 10.5 一行约 46 个半角 / 23 个汉字；
    /// 超过就默认每条最多 2 行，点「展开看全文」在限高框内滚看原文（防止超长命令撑爆 360 pt 窄窗）。
    private static let previewFoldChars = 96
    private static let previewCollapsedLineLimit = 2
    private static let previewExpandedMaxHeight: CGFloat = 150

    @ViewBuilder
    private func cardRow(_ card: ToolFeedCard) -> some View {
        if card.isAsk {
            if card.isPending {
                pendingAskCard(card)
            } else {
                decidedAskCard(card)
            }
        } else {
            if card.isPending {
                pendingApprovalCard(card)
            } else {
                decidedApprovalCard(card)
            }
        }
    }

    private func cardShell<Content: View>(
        border: Color, fill: AnyShapeStyle, @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(fill))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(border, lineWidth: 1)
            )
    }

    private func cardTag(_ text: String) -> some View {
        Text(text)
            .font(ZTheme.mono(9, .semibold))
            .tracking(0.4)
            .foregroundStyle(Self.cardTagColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Self.cardAmberSoft)
            )
    }

    /// 审批卡脚注收成一行：`preview.note` 多数已带「30 分钟不点默认拒」，不再重复第二行
    /// （原型卡只有 tag / 标题 / 按钮；说明压成一行小字，卡高更接近原型）。
    private static func approvalNoteLine(_ preview: ApprovalPreview) -> String {
        let timeout = "30 分钟，过了默认拒"
        if preview.note.isEmpty { return timeout }
        if preview.note.contains("30 分钟") { return preview.note }
        return "\(preview.note) · \(timeout)"
    }

    /// 预览内容是否长到要折叠：超过 3 条 / 任一条含换行（多行命令）/ 总字数 > 96。
    private static func previewNeedsFold(_ lines: [String]) -> Bool {
        if lines.count > 3 { return true }
        if lines.contains(where: { $0.contains("\n") || $0.contains("\r") }) { return true }
        return lines.reduce(0) { $0 + $1.count } > previewFoldChars
    }

    /// 审批卡预览行：短内容原样铺开；长内容默认每条最多 2 行 + 「展开看全文」，
    /// 展开后在 150 pt 限高灰框里内滚看原文（可选中复制），卡面高度始终有上限。
    @ViewBuilder
    private func cardPreview(_ cardID: String, lines: [String]) -> some View {
        let folded = Self.previewNeedsFold(lines)
        let expanded = expandedCards.contains(cardID)
        VStack(alignment: .leading, spacing: 5) {
            if folded && expanded {
                ScrollView(.vertical) {
                    previewLineStack(lines, lineLimit: nil)
                }
                .frame(maxHeight: Self.previewExpandedMaxHeight)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(ZTheme.lineSoft.opacity(0.45))
                )
            } else {
                previewLineStack(lines, lineLimit: folded ? Self.previewCollapsedLineLimit : nil)
            }
            if folded {
                Button {
                    if expanded {
                        expandedCards.remove(cardID)
                    } else {
                        expandedCards.insert(cardID)
                    }
                } label: {
                    Text(expanded ? "收起" : "展开看全文 · \(lines.reduce(0) { $0 + $1.count }) 字")
                        .font(ZTheme.sans(10, .semibold))
                        .foregroundStyle(ZTheme.green)
                }
                .buttonStyle(.plain)
                .help(expanded ? "收起预览" : "看完整内容（框内可滚，可选中复制）")
                .accessibilityLabel(expanded ? "收起预览" : "展开看全文")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func previewLineStack(_ lines: [String], lineLimit: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(ZTheme.mono(10.5))
                    .foregroundStyle(ZTheme.ink2)
                    .lineLimit(lineLimit)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// P8.3：合并 / 丢弃审批卡对应的 `task_id`（卡标题里带 `wt_xxxx`）；其他审批卡返回 nil。
    private static func workApprovalTaskID(_ card: ToolFeedCard) -> String? {
        let tool = card.approval.tool
        guard tool == WorkTools.mergeName || tool == WorkTools.discardName else { return nil }
        let trimming = CharacterSet(charactersIn: "：:，,。.？?！!")
        for raw in card.approval.preview.title.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let token = String(raw).trimmingCharacters(in: trimming)
            if token.hasPrefix("wt_") { return token }
        }
        return nil
    }

    private func pendingApprovalCard(_ card: ToolFeedCard) -> some View {
        let preview = card.approval.preview
        let collapsed = collapsedCards.contains(card.id)
        return cardShell(border: ZTheme.amber.opacity(0.42), fill: AnyShapeStyle(ZTheme.surface)) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    cardTag(card.requestedAt.isEmpty ? "等你确认" : "等你确认 · \(card.requestedAt)")
                    Spacer(minLength: 0)
                    if !collapsed, let taskID = Self.workApprovalTaskID(card) {
                        Button {
                            model.openWorkbench(taskID: taskID, tab: "diff")
                        } label: {
                            Text("看 diff")
                                .font(ZTheme.sans(10, .semibold))
                                .foregroundStyle(ZTheme.green)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("到工作台看 \(taskID) 的改动")
                        .accessibilityLabel("看 diff：\(taskID)")
                    }
                }
                Text(preview.title)
                    .font(ZTheme.sans(12.8, .semibold))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(preview.title)
                    .padding(.top, 6)
                if preview.external {
                    // P9.2：来源含外部内容提示（只提示，不改 effect / 卡上动作）
                    Text("来源含外部内容（网页 / 邮件 / 连接器结果），请确认是否是你想要的")
                        .font(ZTheme.sans(10))
                        .foregroundStyle(ZTheme.amber)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                        .accessibilityLabel("来源含外部内容")
                }
                if collapsed {
                    HStack(spacing: 6) {
                        Text("放着没管 · 30 分钟，过了默认拒")
                            .font(ZTheme.mono(9.5))
                            .foregroundStyle(ZTheme.muted)
                        Spacer(minLength: 0)
                        Button {
                            collapsedCards.remove(card.id)
                        } label: {
                            Text("展开")
                                .font(ZTheme.sans(10, .semibold))
                                .foregroundStyle(ZTheme.green)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("展开卡片")
                    }
                    .padding(.top, 8)
                } else {
                    if !preview.lines.isEmpty {
                        cardPreview(card.id, lines: preview.lines)
                            .padding(.top, 7)
                    }
                    Text(Self.approvalNoteLine(preview))
                        .font(ZTheme.sans(10))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(Self.approvalNoteLine(preview))
                        .padding(.top, 8)
                    HStack(spacing: 6) {
                        cardButton("批准", style: .primary) {
                            model.approve(card.id)
                        }
                        .help("批准后\(model.selfProfile.pronoun)立刻去做，并回来告诉你")
                        cardButton("拒绝", style: .normal) {
                            model.reject(card.id)
                        }
                        .help("这张卡不执行")
                        cardButton("放着不管（不管就过期）", style: .ghost) {
                            collapsedCards.insert(card.id)
                        }
                        .help("不点它，30 分钟后自动过期（默认拒）")
                    }
                    .padding(.top, 9)
                }
            }
        }
    }

    private func decidedApprovalCard(_ card: ToolFeedCard) -> some View {
        let approved = card.approval.status == ApprovalStatus.approved.rawValue
        let stamp = (card.decidedAt ?? "").isEmpty ? "" : " \(card.decidedAt ?? "")"
        let conclusion: String
        switch card.approval.status {
        case ApprovalStatus.approved.rawValue: conclusion = "已批准\(stamp)"
        case ApprovalStatus.rejected.rawValue: conclusion = "已拒绝\(stamp)"
        case ApprovalStatus.expired.rawValue: conclusion = "过期未批\(stamp)"
        case ApprovalStatus.answered.rawValue: conclusion = "已回答\(stamp)"
        default: conclusion = "已处理\(stamp)"
        }
        return cardShell(
            border: approved ? ZTheme.green.opacity(0.42) : ZTheme.line,
            fill: AnyShapeStyle(
                approved ? Color(hex: 0x2F6F5E, opacity: 0.055) : ZTheme.surface.opacity(0.65)
            )
        ) {
            conclusionRow(
                mark: approved ? "✓" : "–",
                ok: approved,
                text: "\(conclusion) · \(card.approval.preview.title)",
                meta: card.requestedAt.isEmpty ? "" : "出卡 \(card.requestedAt)"
            )
        }
    }

    private func pendingAskCard(_ card: ToolFeedCard) -> some View {
        let preview = card.approval.preview
        return cardShell(border: ZTheme.amber.opacity(0.42), fill: AnyShapeStyle(ZTheme.surface)) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    cardTag(card.requestedAt.isEmpty ? "\(model.selfProfile.pronoun)想问你" : "\(model.selfProfile.pronoun)想问你 · \(card.requestedAt)")
                    Spacer(minLength: 0)
                }
                Text(preview.title)
                    .font(ZTheme.sans(12.8, .semibold))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(preview.title)
                    .padding(.top, 6)
                if !preview.lines.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                            cardButton(line, style: .normal, fullWidth: true) {
                                answerAsk(card.id, text: line)
                            }
                            .help(line)
                        }
                    }
                    .padding(.top, 8)
                }
                HStack(spacing: 6) {
                    cardButton(
                        answeringAskID == card.id ? "在下面写…（已切到输入框）" : "自己写…",
                        style: .ghost
                    ) {
                        answeringAskID = card.id
                        inputFocused = true
                        model.composerBridge.focus()
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 8)
                if !preview.note.isEmpty {
                    Text(preview.note)
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.muted)
                        .lineLimit(2)
                        .help(preview.note)
                        .padding(.top, 6)
                }
            }
        }
    }

    private func decidedAskCard(_ card: ToolFeedCard) -> some View {
        let answered = card.approval.status == ApprovalStatus.answered.rawValue
        let stamp = (card.decidedAt ?? "").isEmpty ? "" : " \(card.decidedAt ?? "")"
        let conclusion = answered ? "已回答\(stamp)" : "过期未答\(stamp)"
        return cardShell(
            border: answered ? ZTheme.green.opacity(0.42) : ZTheme.line,
            fill: AnyShapeStyle(
                answered ? Color(hex: 0x2F6F5E, opacity: 0.055) : ZTheme.surface.opacity(0.65)
            )
        ) {
            conclusionRow(
                mark: answered ? "✓" : "–",
                ok: answered,
                text: "\(conclusion) · \(card.approval.preview.title)",
                meta: card.requestedAt.isEmpty ? "" : "出卡 \(card.requestedAt)"
            )
        }
    }

    private func conclusionRow(mark: String, ok: Bool, text: String, meta: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(mark)
                .font(ZTheme.mono(11, .semibold))
                .foregroundStyle(ok ? ZTheme.green : ZTheme.muted)
                .frame(width: 20, height: 20)
                .background(
                    Circle().fill(ok ? ZTheme.greenSoft : Color(hex: 0x14171E, opacity: 0.06))
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(ZTheme.sans(12.3, .semibold))
                    .foregroundStyle(ok ? ZTheme.ink : ZTheme.ink2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(text)
                if !meta.isEmpty {
                    Text(meta)
                        .font(ZTheme.mono(9))
                        .foregroundStyle(ZTheme.muted)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private enum CardButtonKind {
        case primary, normal, ghost
    }

    private func cardButton(
        _ title: String, style: CardButtonKind, fullWidth: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(ZTheme.sans(11.5, .medium))
                .foregroundStyle(cardButtonForeground(style))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(
                    maxWidth: fullWidth ? .infinity : nil,
                    alignment: fullWidth ? .leading : .center
                )
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(cardButtonFill(style))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(cardButtonBorder(style), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func cardButtonForeground(_ kind: CardButtonKind) -> Color {
        switch kind {
        case .primary: return ZTheme.onGreen
        case .normal: return ZTheme.ink2
        case .ghost: return ZTheme.muted
        }
    }

    private func cardButtonFill(_ kind: CardButtonKind) -> Color {
        switch kind {
        case .primary: return ZTheme.green
        case .normal: return ZTheme.surface
        case .ghost: return .clear
        }
    }

    private func cardButtonBorder(_ kind: CardButtonKind) -> Color {
        switch kind {
        case .primary: return ZTheme.green
        case .normal: return ZTheme.line
        case .ghost: return .clear
        }
    }

    // MARK: - 输入条（P1 仅 input + 发送；麦克风 / 图片 P2a）

    private var composer: some View {
        VStack(spacing: 0) {
            noticeBar
            pendingChipRow
            answeringBar
            speechBar
            HStack(alignment: .bottom, spacing: 4) {
                imageButton
                micButton

                ZStack(alignment: .leading) {
                    // 占位提示在获得焦点时必须退场：它和系统插入点占同一像素，同一时刻只留一个
                    // （对齐 MangoX：按焦点裁决，不按「有没有字」；失焦时提示回来，此时本来也没有插入点）
                    if draft.isEmpty && !inputFocused {
                        Text("跟\(model.selfProfile.pronoun)说点什么…")
                            .font(ZTheme.sans(13))
                            .foregroundStyle(ZTheme.placeholder)
                            .allowsHitTesting(false)
                            .padding(.leading, 1)
                    }
                    ComposerField(
                        text: $draft,
                        isFocused: $inputFocused,
                        contentHeight: $composerHeight,
                        isDisabled: model.isWriting,
                        focusTick: model.focusTick,
                        bridge: model.composerBridge,
                        onSubmit: submit,
                        onPasteImage: { handlePasteImage() },
                        onUserEdit: {
                            draftFromVoice = false
                            if intakeMessage != nil { intakeMessage = nil }
                        }
                    )
                }
                .frame(height: composerHeight)
                .padding(.horizontal, 2)
                .accessibilityLabel("跟\(model.selfProfile.pronoun)说点什么")
                .help("Enter 发送 · Shift+Enter 换行")

                if model.isWriting {
                    stopButton
                }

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
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(ZTheme.surface))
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
                accessModePicker
                Spacer(minLength: 4)
                quotaInline
                    .padding(.trailing, 8)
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
        .background(ZTheme.paper.opacity(0.94))
        .overlay(alignment: .top) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    // MARK: - 语音输入 UI（P2a §6）

    @ViewBuilder
    private var speechBar: some View {
        switch speech.state {
        case .idle:
            EmptyView()
        case .recording:
            recordingBar
        case .transcribing:
            transcribingBar
        case .failed(let failure):
            failureBar(failure)
        }
    }

    private var recordingBar: some View {
        HStack(spacing: 7) {
            Circle().fill(Color(hex: 0xE04848)).frame(width: 7, height: 7)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(ZTheme.line)
                    Capsule()
                        .fill(ZTheme.green)
                        .frame(width: max(2, geo.size.width * CGFloat(speech.level)))
                }
            }
            .frame(width: 64, height: 4)
            Text("正在听… \(SpeechRules.clockText(speech.elapsed))")
                .font(ZTheme.mono(9.5))
                .foregroundStyle(ZTheme.muted)
            Spacer(minLength: 0)
        }
        .frame(height: 22)
        .padding(.bottom, 6)
    }

    private var transcribingBar: some View {
        HStack(spacing: 7) {
            ZIcon(kind: .waveform, size: 13).foregroundStyle(ZTheme.green)
            Text("正在识别…")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
            Spacer(minLength: 0)
        }
        .frame(height: 22)
        .padding(.bottom, 6)
    }

    private func failureBar(_ failure: SpeechFailure) -> some View {
        let face = failure.face
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(face.title)
                    .font(ZTheme.sans(10.5, .semibold))
                    .foregroundStyle(ZTheme.amber)
                Text(face.detail)
                    .font(ZTheme.sans(9.5))
                    .foregroundStyle(ZTheme.muted)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            if face.opensSettings {
                speechAction("打开设置") { speech.openMicrophoneSettings() }
            }
            if face.canRetry {
                speechAction("重试") { speech.retry() }
            }
            speechAction("放弃") { speech.discard() }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(hex: 0xC97B3F, opacity: 0.08))
        )
        .padding(.bottom, 6)
    }

    private func speechAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(ZTheme.sans(9.5, .semibold))
                .foregroundStyle(ZTheme.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(ZTheme.green.opacity(0.10))
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private var micHelp: String {
        switch speech.state {
        case .recording:
            return "点一下结束并识别"
        case .transcribing:
            return "正在识别…"
        case .failed(let failure):
            return failure.face.canRetry ? "点一下重试" : failure.face.title
        case .idle:
            return model.canUseSpeech ? "点一下开始" : "还没配 key，先配置"
        }
    }

    private var micButton: some View {
        let recording = speech.state == .recording
        let transcribing = speech.state == .transcribing
        let enabled = model.canUseSpeech && !model.isWriting && !transcribing
        return Button {
            if enabled { speech.tap() }
        } label: {
            ZStack {
                if recording {
                    Circle()
                        .fill(Color(hex: 0xE04848))
                        .frame(width: 22, height: 22)
                    ZIcon(kind: .stop, size: 10)
                        .foregroundStyle(Color.white)
                } else {
                    ZIcon(kind: transcribing ? .waveform : .mic, size: 15)
                        .foregroundStyle(enabled ? ZTheme.muted : ZTheme.muted.opacity(0.45))
                }
            }
            .frame(width: 24, height: 24)
            // 图标是纯描边、没底色：不加 contentShape 时命中区只有笔画本身（24×24 里大部分点不动，时好时坏）
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(micHelp)
        .accessibilityLabel(micHelp)
    }

    // MARK: - 图片输入 UI（P2a §7）

    @ViewBuilder
    private var noticeBar: some View {
        if let intakeMessage {
            HStack(spacing: 6) {
                Text(intakeMessage)
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.amber)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button {
                    self.intakeMessage = nil
                } label: {
                    Text("×")
                        .font(ZTheme.sans(12, .medium))
                        .foregroundStyle(ZTheme.muted)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关掉提示")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(hex: 0xC97B3F, opacity: 0.08))
            )
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private var pendingChipRow: some View {
        if let pending = pendingImage {
            HStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    if let nsImage = NSImage(data: pending.data) {
                        Image(nsImage: nsImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 44, height: 44)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(ZTheme.lineSoft)
                            .frame(width: 44, height: 44)
                    }
                    Button {
                        pendingImage = nil
                        intakeMessage = nil
                    } label: {
                        Text("×")
                            .font(ZTheme.sans(11, .bold))
                            .foregroundStyle(ZTheme.onGreen)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(ZTheme.ink.opacity(0.78)))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 5, y: -5)
                    .help("移除这张图")
                    .accessibilityLabel("移除图片")
                }
                Text(byteText(pending.data.count))
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
                Text("发送时一起发")
                    .font(ZTheme.sans(9.5))
                    .foregroundStyle(ZTheme.muted.opacity(0.85))
                Spacer(minLength: 0)
            }
            .padding(.bottom, 6)
            .padding(.leading, 4)
            .padding(.top, 2)
        }
    }

    private func byteText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private var imageButton: some View {
        let enabled = !model.isWriting && !speechBusy
        return Button {
            if enabled { chooseImage() }
        } label: {
            ZIcon(kind: .image, size: 15)
                .foregroundStyle(enabled ? ZTheme.muted : ZTheme.muted.opacity(0.45))
                .frame(width: 24, height: 24)
                // 同上：无底色图标按钮必须显式给 24×24 矩形命中区
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help("贴一张图（也可以直接粘贴或拖进来）")
        .accessibilityLabel("贴一张图")
    }

    private func chooseImage() {
        // 选图面板是 App 自己的模态框：开着时 M 失焦不缩回，选完图 / 取消后还在原地
        model.beginModalHold()
        defer { model.endModalHold() }
        switch ImageIntake.pickImage() {
        case .picked(let pending):
            setPendingImage(pending)
        case .cancelled:
            break
        case .rejected(let error):
            intakeMessage = error.description
        }
    }

    private func handlePasteImage() -> Bool {
        switch ImageIntake.pasteboardImage() {
        case .image(let pending):
            setPendingImage(pending)
            return true
        case .rejected(let error):
            intakeMessage = error.description
            return true
        case .none:
            return false
        }
    }

    private func handleIntakeOutcome(_ outcome: ImageIntake.PasteResult) {
        switch outcome {
        case .image(let pending):
            setPendingImage(pending)
        case .rejected(let error):
            intakeMessage = error.description
        case .none:
            break
        }
    }

    private func setPendingImage(_ pending: PendingImage) {
        intakeMessage = pendingImage != nil ? "已换成新图" : nil
        pendingImage = pending
    }

    /// P3.7 停止钮（`isWriting` 时在发送钮左侧「■」）：取消当前回合，状态回 idle。
    private var stopButton: some View {
        Button(action: { model.stop() }) {
            ZIcon(kind: .stop, size: 12)
                .foregroundStyle(ZTheme.amber)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(hex: 0xC97B3F, opacity: 0.14))
                )
        }
        .buttonStyle(.plain)
        .help("停止")
        .accessibilityLabel("停止")
    }

    /// P3.7：点问询卡「自己写…」后，输入条上方的回答提示条。
    @ViewBuilder
    private var answeringBar: some View {
        if let askID = answeringAskID,
           let card = model.approvals.first(where: {
               $0.id == askID && $0.status == ApprovalStatus.requested.rawValue
           }) {
            HStack(spacing: 6) {
                Text("回答\(model.selfProfile.pronoun)的问题 · \(card.preview.title)")
                    .font(ZTheme.sans(10.5))
                    .foregroundStyle(ZTheme.amber)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    answeringAskID = nil
                } label: {
                    Text("×")
                        .font(ZTheme.sans(12, .medium))
                        .foregroundStyle(ZTheme.muted)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消回答")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(hex: 0xC97B3F, opacity: 0.08))
            )
            .padding(.bottom, 6)
        }
    }

    private func submit() {
        guard canSubmit else { return }
        let text = draft
        let channel = draftFromVoice ? "voice" : "m"
        let image = pendingImage
        let askID = answeringAskID
        // 回车 / 点发送立即清空输入条，不等整轮跑完（否则流式期间旧内容一直留在框里）
        draft = ""
        pendingImage = nil
        intakeMessage = nil
        draftFromVoice = false
        if let askID, answeringAskID == askID { answeringAskID = nil }
        Task {
            let ok = await model.send(text, channel: channel, image: image, answeringAsk: askID)
            if !ok, draft.isEmpty {
                // 没发出去（还没配 key / 写 blob 失败 / 追加前被取消）：把内容还给输入条
                draft = text
                if pendingImage == nil { pendingImage = image }
                draftFromVoice = channel == "voice"
                if let askID, answeringAskID == nil { answeringAskID = askID }
            }
        }
    }

    /// 问询卡选项：发一条带 `ask_id` 的 `user_message`。
    private func answerAsk(_ askID: String, text: String) {
        Task {
            let ok = await model.answerAsk(askID, text: text)
            if ok, answeringAskID == askID { answeringAskID = nil }
        }
    }

    private struct FeedEntry: Identifiable {
        enum Kind {
            case day(String)
            case message(ProjectedMessage)
            case bill(TurnBill)
            case card(ToolFeedCard)
        }
        let id: String
        let kind: Kind
    }
}

/// 打开 M 时初始滚动位置在底部（`initialOffset` 不改变内容不足一屏时的顶部对齐；macOS 14 回退旧行为 + 延时滚底）。
/// 把短时间内的多次「滚到底」合并成最后一次：先取消排队里的旧任务，等一小会儿让新内容
/// （审批卡 / 消息 / 工作行切换）完成布局，再执行一次非动画 `scrollTo`。
private final class BottomScrollCoalescer {
    private var pending: DispatchWorkItem?

    func schedule(after delay: TimeInterval = 0.05, _ action: @escaping () -> Void) {
        pending?.cancel()
        let item = DispatchWorkItem(block: action)
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

/// AI 气泡正文自然高度回填（key = message.seq），折叠判断用。
private struct BubbleHeightPreferenceKey: PreferenceKey {
    static let defaultValue: [Int64: CGFloat] = [:]
    static func reduce(value: inout [Int64: CGFloat], nextValue: () -> [Int64: CGFloat]) {
        for (seq, height) in nextValue() { value[seq] = height }
    }
}

private struct InitialBottomAnchor: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            content.defaultScrollAnchor(nil)
        }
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

/// 解码后图片的内存缓存（按 blob sha256）：长对话上下滚动 / 视图重建时不重复读盘解码。
private final class MessageBlobCache {
    static let shared = MessageBlobCache()

    final class Entry {
        let image: NSImage
        let data: Data

        init(image: NSImage, data: Data) {
            self.image = image
            self.data = data
        }
    }

    private let cache = NSCache<NSString, Entry>()

    private init() {
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func entry(for sha: String) -> Entry? {
        cache.object(forKey: sha as NSString)
    }

    func store(_ sha: String, image: NSImage, data: Data) {
        cache.setObject(Entry(image: image, data: data), forKey: sha as NSString, cost: data.count)
    }
}

struct MessageBlobView: View {
    let ref: BlobRef
    let root: URL
    @EnvironmentObject private var model: AppModel
    @State private var image: NSImage?
    @State private var data: Data?
    @State private var loaded = false
    @State private var hovering = false
    @State private var note: String?

    var body: some View {
        Group {
            if let image, let data {
                thumbnail(image: image, data: data)
            } else if loaded {
                placeholder
            } else {
                loadingPlaceholder
            }
        }
        // 只按 blob 自身内容 id 触发（不用全局消息 / 事件计数当 token）：
        // 否则每来一条新消息 / 新事件，所有在屏图片都重读磁盘 + 重解码。
        .task(id: ref.sha256) {
            if let cached = MessageBlobCache.shared.entry(for: ref.sha256) {
                image = cached.image
                data = cached.data
                loaded = true
                return
            }
            // 刚生成的图可能事件先落账、文件后写完：短暂重试几次再判定「已不在了」
            for attempt in 0..<4 {
                if Task.isCancelled { return }
                if let url = ImagePreviewActions.locateImage(
                    ref: ref, root: root, workspaceRoots: model.workspaceRoots
                ), let loadedData = try? Data(contentsOf: url),
                   let loadedImage = NSImage(data: loadedData) {
                    MessageBlobCache.shared.store(ref.sha256, image: loadedImage, data: loadedData)
                    image = loadedImage
                    data = loadedData
                    loaded = true
                    return
                }
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }
            image = nil
            data = nil
            loaded = true
        }
    }

    /// 加载中占位：先占住和「已不在」同尺寸的框，图片到位前不让下面内容 / 按钮位移。
    private var loadingPlaceholder: some View {
        Text("图片加载中…")
            .font(ZTheme.sans(10))
            .foregroundStyle(ZTheme.muted)
            .frame(width: 132, height: 76)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(ZTheme.lineSoft.opacity(0.3))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .accessibilityLabel("图片加载中")
    }

    private var placeholder: some View {
        VStack(spacing: 3) {
            Text("图片已不在了")
                .font(ZTheme.sans(10.5, .medium))
                .foregroundStyle(ZTheme.muted)
            Text("可能被清理或删除了")
                .font(ZTheme.sans(9.5))
                .foregroundStyle(ZTheme.muted.opacity(0.8))
        }
        .frame(width: 132, height: 76)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(ZTheme.lineSoft.opacity(0.45))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    ZTheme.line,
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
        )
        .help("图片文件不在本机了（可能被清理或手动删除）；如果工作区 Images/ 下有同一张副本会自动恢复显示")
    }

    private func thumbnail(image: NSImage, data: Data) -> some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 200, maxHeight: 200, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 0.5)
                )
                .overlay(alignment: .bottomLeading) {
                    if let note {
                        Text(note)
                            .font(ZTheme.sans(9.5, .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.65)))
                            .padding(6)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { openPreview(image: image, data: data) }
            if hovering {
                HStack(spacing: 4) {
                    overlayButton("arrow.up.left.and.arrow.down.right", "点开放大") {
                        openPreview(image: image, data: data)
                    }
                    overlayButton("doc.on.doc", "复制图片") {
                        copy(image: image, data: data)
                    }
                }
                .padding(5)
                .transition(.opacity)
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("放大") { openPreview(image: image, data: data) }
            Button("复制图片") { copy(image: image, data: data) }
            Button("存储为…") { save(image: image, data: data) }
        }
        .help("点开放大 · 右键复制 / 存储")
    }

    @MainActor
    private func openPreview(image: NSImage, data: Data) {
        ImagePreviewWindowController.shared.show(
            ref: ref, data: data, image: image, model: model
        )
    }

    private func overlayButton(
        _ symbol: String, _ help: String, _ action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(ZTheme.ink2)
                .frame(width: 22, height: 22)
                .background(Circle().fill(ZTheme.surface.opacity(0.94)))
                .overlay(Circle().strokeBorder(ZTheme.line, lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    @MainActor
    private func copy(image: NSImage, data: Data) {
        let ok = ImagePreviewActions.copyToPasteboard(image: image, data: data)
        flash(ok ? "已复制图片" : "复制失败")
    }

    @MainActor
    private func save(image: NSImage, data: Data) {
        if let message = ImagePreviewActions.saveWithDialog(data: data, ref: ref, model: model) {
            flash(message)
        }
    }

    @MainActor
    private func flash(_ text: String) {
        note = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if note == text { note = nil }
        }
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

struct PulseDot: View {
    let color: Color

    var body: some View {
        PulseDotRepresentable(color: NSColor(color))
            .frame(width: PulseDotNSView.diameter, height: PulseDotNSView.diameter)
            .accessibilityHidden(true)
    }
}

private struct PulseDotRepresentable: NSViewRepresentable {
    let color: NSColor

    func makeNSView(context: Context) -> PulseDotNSView {
        PulseDotNSView(color: color)
    }

    func updateNSView(_ view: PulseDotNSView, context: Context) {
        view.setColor(color)
    }
}

/// 6 pt 圆点 + 1.9 s 扩散脉冲环，全部走 CALayer / CABasicAnimation。
/// 不用 SwiftUI `repeatForever` 动画：那个无限动画会让同窗口 M 对话流 ScrollView 的滚动条拇指
/// 每 1.9 s 漂移约 5 pt 再弹回（2026-12-22 实机排查：拇指位移周期与动画时长完全同步；
/// 叙事层「今天」没有这颗脉动点，同款滚动条不抖）。Core Animation 在渲染进程跑，不触发 SwiftUI 布局。
private final class PulseDotNSView: NSView {
    static let diameter: CGFloat = 6
    private static let pulseDuration: CFTimeInterval = 1.9
    private static let pulseScale: CGFloat = 2.2

    private let pulseLayer = CALayer()
    private let coreLayer = CALayer()
    private var color: NSColor

    init(color: NSColor) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        wantsLayer = true
        layer?.masksToBounds = false
        configureLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.diameter, height: Self.diameter)
    }

    /// 纯装饰点，不抢点击（「工作中」行整体是可点的 Button，点在点上也要能打开账单）。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startPulseIfNeeded() }
    }

    private func configureLayers() {
        let d = Self.diameter
        let center = CGPoint(x: d / 2, y: d / 2)
        let bounds = CGRect(x: 0, y: 0, width: d, height: d)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.bounds = bounds
        pulseLayer.position = center
        pulseLayer.cornerRadius = d / 2
        pulseLayer.masksToBounds = false
        pulseLayer.backgroundColor = color.withAlphaComponent(0.35).cgColor
        // 模型值放在动画终点：动画尚未挂上 / 被移除时不会闪出一个实心大圆
        pulseLayer.transform = CATransform3DMakeScale(Self.pulseScale, Self.pulseScale, 1)
        pulseLayer.opacity = 0
        coreLayer.bounds = bounds
        coreLayer.position = center
        coreLayer.cornerRadius = d / 2
        coreLayer.backgroundColor = color.cgColor
        layer?.addSublayer(pulseLayer)
        layer?.addSublayer(coreLayer)
        CATransaction.commit()
    }

    private func startPulseIfNeeded() {
        guard pulseLayer.animation(forKey: "pulse.scale") == nil else { return }
        let timing = CAMediaTimingFunction(name: .easeOut)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = Self.pulseScale
        scale.duration = Self.pulseDuration
        scale.timingFunction = timing
        scale.repeatCount = .infinity
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = Self.pulseDuration
        fade.timingFunction = timing
        fade.repeatCount = .infinity
        pulseLayer.add(scale, forKey: "pulse.scale")
        pulseLayer.add(fade, forKey: "pulse.fade")
    }

    func setColor(_ next: NSColor) {
        guard !next.isEqual(color) else { return }
        color = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.backgroundColor = color.withAlphaComponent(0.35).cgColor
        coreLayer.backgroundColor = color.cgColor
        CATransaction.commit()
    }
}
