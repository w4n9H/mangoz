import SwiftUI
import AppKit
import UniformTypeIdentifiers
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
    @State private var inputFocused = false
    @StateObject private var speech = SpeechInput()
    @State private var composerBridge = ComposerBridge()
    @State private var pendingImage: PendingImage?
    @State private var intakeMessage: String?
    @State private var dropTargeted = false
    @State private var draftFromVoice = false

    private static let maxBubbleWidth: CGFloat = ZLayout.mBubbleMaxWidth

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
                onInsert: { inserted in
                    if !composerBridge.insert(inserted) {
                        draft += inserted
                    }
                    draftFromVoice = true
                }
            )
        }
        .onChange(of: model.focusTick) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                composerBridge.focus()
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
                VStack(alignment: .leading, spacing: 5) {
                    if let blob = message.blob {
                        MessageBlobView(ref: blob, root: model.dataRoot, reloadToken: model.messages.count)
                    }
                    if message.text.isEmpty, message.blob != nil {
                        imageOnlyStamp(message)
                    } else {
                        bubbleText(message, baseColor: ZTheme.userText)
                    }
                }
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

    private func imageOnlyStamp(_ message: ProjectedMessage) -> some View {
        let time = TimeText.hhmm(fromISO: message.ts)
        let stampText = time.isEmpty ? "§\(message.seq)" : "\(time) · §\(message.seq)"
        return Text(stampText)
            .font(ZTheme.mono(9))
            .foregroundStyle(ZTheme.muted)
            .help("账本第 \(message.seq) 行")
    }

    // MARK: - 输入条（P1 仅 input + 发送；麦克风 / 图片 P2a）

    private var composer: some View {
        VStack(spacing: 0) {
            noticeBar
            pendingChipRow
            speechBar
            HStack(spacing: 4) {
                imageButton
                micButton

                ZStack(alignment: .leading) {
                    if draft.isEmpty {
                        Text("跟她说点什么…")
                            .font(ZTheme.sans(13))
                            .foregroundStyle(ZTheme.placeholder)
                            .allowsHitTesting(false)
                            .padding(.leading, 1)
                    }
                    ComposerField(
                        text: $draft,
                        isFocused: $inputFocused,
                        isDisabled: model.isWriting,
                        focusTick: model.focusTick,
                        bridge: composerBridge,
                        onSubmit: submit,
                        onPasteImage: { handlePasteImage() },
                        onUserEdit: {
                            draftFromVoice = false
                            if intakeMessage != nil { intakeMessage = nil }
                        }
                    )
                }
                .frame(height: 28)
                .padding(.horizontal, 2)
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
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help("贴一张图（也可以直接粘贴或拖进来）")
        .accessibilityLabel("贴一张图")
    }

    private func chooseImage() {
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

    private func submit() {
        guard canSubmit else { return }
        let text = draft
        let channel = draftFromVoice ? "voice" : "m"
        let image = pendingImage
        Task {
            let ok = await model.send(text, channel: channel, image: image)
            if ok {
                draft = ""
                pendingImage = nil
                intakeMessage = nil
                draftFromVoice = false
            }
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

private struct MessageBlobView: View {
    let ref: BlobRef
    let root: URL
    let reloadToken: Int
    @State private var image: NSImage?
    @State private var loaded = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200, maxHeight: 200, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(ZTheme.line, lineWidth: 0.5)
                    )
            } else if loaded {
                VStack(spacing: 3) {
                    Text("缺 blob")
                        .font(ZTheme.sans(10.5, .medium))
                        .foregroundStyle(ZTheme.muted)
                    Text(String(ref.sha256.prefix(8)))
                        .font(ZTheme.mono(9))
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
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: "\(ref.sha256)-\(reloadToken)") {
            let url = BlobStore(root: root).url(for: ref)
            if let data = try? Data(contentsOf: url), let loadedImage = NSImage(data: data) {
                image = loadedImage
            } else {
                image = nil
            }
            loaded = true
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
