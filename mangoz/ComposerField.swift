import SwiftUI
import AppKit
import MangoZCore

/// SwiftUI ↔ NSTextView 的桥：拿到当前选区，用 `SpeechRules.TextInsertion`（UTF-16）插入 / 替换。
final class ComposerBridge {
    weak var textView: NSTextView?
    var textBinding: Binding<String>?
    /// 视图尚未挂上 / 窗口还是 nil 时先记下聚焦请求，等挂上后再落第一响应者
    /// （开面板后马上打字时，第一下按键不会因为还没设 firstResponder 被吞）。
    private var wantsFocus = false
    /// 已排了一次下一 runloop 的聚焦尝试，合并重复请求，避免一次聚焦注册多次 makeFirstResponder。
    private var applyScheduled = false

    /// 插入文本到光标 / 替换选区；没有挂上输入框时返回 false（调用方退化为追加草稿）。
    func insert(_ text: String) -> Bool {
        guard let textView else { return false }
        let selection = textView.selectedRange()
        let result = SpeechRules.TextInsertion.insert(
            text, into: textView.string, at: selection.location, length: selection.length
        )
        textView.string = result.text
        textView.setSelectedRange(NSRange(location: result.cursor, length: 0))
        textBinding?.wrappedValue = result.text
        wantsFocus = false
        textView.window?.makeFirstResponder(textView)
        return true
    }

    func focus() {
        wantsFocus = true
        scheduleApply()
    }

    /// makeNSView / updateNSView 挂上 textView 后调用。
    func attach(_ textView: NSTextView) {
        self.textView = textView
        // 之前在视图还没挂上时排过聚焦请求：挂上后补排一次（仍然推到下一 runloop，不在 SwiftUI 更新里同步改第一响应者）
        if wantsFocus { scheduleApply() }
    }

    /// 合并到下一 runloop 再落第一响应者。
    /// 绝不回到 SwiftUI 更新周期里同步调 `makeFirstResponder`（onChange / updateNSView 期间改 AppKit 焦点会让
    /// 同窗口布局 / 状态重入，M 对话区会跟着抖）；下一 runloop 仍在下一按键之前，所以不吞首键。
    private func scheduleApply() {
        guard !applyScheduled else { return }
        applyScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.applyScheduled = false
            self.applyFocusIfPossible()
        }
    }

    /// 有挂起的聚焦请求且 textView 已进窗口 → 立刻设第一响应者并清掉请求。
    func applyFocusIfPossible() {
        guard wantsFocus, let textView, let window = textView.window else { return }
        // 面板是 `.nonactivatingPanel`：App 不在前台时也能接键盘，但插入点只在 App 激活时才闪。
        // 聚焦的同时把 App 拉回前台，避免「能打字但看不到光标」。
        if !NSApp.isActive { NSApp.activate() }
        if window.firstResponder !== textView {
            window.makeFirstResponder(textView)
        }
        if window.firstResponder === textView { wantsFocus = false }
    }

    /// 叙事层盖住输入区时主动让出焦点（对话流常驻，不再靠视图销毁来 resign）。
    func blur() {
        wantsFocus = false
        DispatchQueue.main.async { [weak self] in
            guard let self, let textView = self.textView, let window = textView.window else { return }
            if window.firstResponder === textView {
                window.makeFirstResponder(nil)
            }
        }
    }
}

/// 输入框 NSTextView：⌘V 先问图片粘贴（P2a §7 双路由：paste(_:) + 快捷键），无图放行文本粘贴；
/// Enter 交回 `onSubmit`（发送），Shift / Option + Enter 插入换行（2026-12-30 多行输入）。
final class ComposerTextView: NSTextView {
    var onPasteImage: (() -> Bool)?

    /// 非激活面板上点输入框：先激活 App，否则插入点不闪（能打字但看不到竖线）。
    override func mouseDown(with event: NSEvent) {
        if !NSApp.isActive { NSApp.activate() }
        super.mouseDown(with: event)
    }

    override func paste(_ sender: Any?) {
        if onPasteImage?() == true { return }
        super.paste(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "v",
           onPasteImage?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 主输入框（P2a §8）：外观照旧，但暴露选区 / 光标，供语音结果插入与图片粘贴拦截。
/// 2026-12-30：随内容自动增高（28pt 单行 → 至多 112pt，再高框内滚）；Shift / Option + Enter 换行。
struct ComposerField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    /// 输入框高度由正文行数算出来回写给 MView（`minHeight`–`maxHeight`）
    @Binding var contentHeight: CGFloat
    let isDisabled: Bool
    let focusTick: Int
    let bridge: ComposerBridge
    let onSubmit: () -> Void
    var onPasteImage: (() -> Bool)? = nil
    var onUserEdit: (() -> Void)? = nil

    /// 单行高度（13pt 字体行高约 16 + 上下 inset 6×2 = 28）
    static let minHeight: CGFloat = 28
    /// 封顶约 6 行；超过不再增高，框内滚动
    static let maxHeight: CGFloat = 112

    static func desiredHeight(for textView: NSTextView) -> CGFloat {
        guard let layoutManager = textView.layoutManager,
              let container = textView.textContainer else { return minHeight }
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container).height
        let raw = ceil(used + textView.textContainerInset.height * 2)
        return min(max(raw, minHeight), maxHeight)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let textView = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textColor = NSColor(ZTheme.ink)
        textView.insertionPointColor = NSColor(ZTheme.green)
        textView.textContainerInset = NSSize(width: 0, height: 6)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(width: 120, height: CGFloat.greatestFiniteMagnitude)
        textView.isEditable = !isDisabled
        textView.isSelectable = true
        textView.string = text
        textView.onPasteImage = onPasteImage
        scroll.documentView = textView

        bridge.attach(textView)
        bridge.textBinding = $text
        context.coordinator.textView = textView
        context.coordinator.parent = self
        context.coordinator.lastFocusTick = focusTick
        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            window.makeFirstResponder(textView)
            bridge.applyFocusIfPossible()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? ComposerTextView else { return }
        context.coordinator.parent = self
        bridge.attach(textView)
        bridge.textBinding = $text
        textView.onPasteImage = onPasteImage
        // 输入法拼写中（marked text）不要用 SwiftUI 的旧文本覆盖：否则正在打的首字母 / 拼音会被清掉
        if !textView.hasMarkedText(), textView.string != text {
            let length = (text as NSString).length
            let location = min(textView.selectedRange().location, length)
            textView.string = text
            textView.setSelectedRange(NSRange(location: location, length: 0))
        }
        let editable = !isDisabled
        if textView.isEditable != editable { textView.isEditable = editable }
        if context.coordinator.lastFocusTick != focusTick {
            context.coordinator.lastFocusTick = focusTick
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                window.makeFirstResponder(textView)
            }
        }
        // 外部改字（提交后清空 / 语音插入 / 失败回填）也会走这里；下一 runloop 回写高度，避免在更新中改状态
        context.coordinator.publishHeight(textView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerField
        weak var textView: NSTextView?
        var lastFocusTick: Int = 0

        init(_ parent: ComposerField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.onUserEdit?()
            if parent.text != textView.string {
                parent.text = textView.string
            }
            publishHeight(textView)
        }

        func textDidBeginEditing(_ notification: Notification) {
            if !NSApp.isActive { NSApp.activate() }
            if !parent.isFocused { parent.isFocused = true }
        }

        func textDidEndEditing(_ notification: Notification) {
            if parent.isFocused { parent.isFocused = false }
        }

        /// 按当前正文排完版后把输入框目标高度回写；值没变不写，避免循环。
        func publishHeight(_ textView: NSTextView) {
            let target = ComposerField.desiredHeight(for: textView)
            let binding = parent.$contentHeight
            guard abs(binding.wrappedValue - target) > 0.5 else { return }
            DispatchQueue.main.async {
                if abs(binding.wrappedValue - target) > 0.5 { binding.wrappedValue = target }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // 输入法拼写中（有 marked text）的 Return 交给输入法确认候选，不在这里拦
            if textView.hasMarkedText() { return false }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertText("\n", replacementRange: textView.selectedRange())
                    return true
                }
                parent.onSubmit()
                return true
            }
            // Shift+Return（部分键盘布局 / AppKit 绑定落到这两个 selector）：同样插换行，不提交
            if commandSelector == #selector(NSResponder.insertLineBreak(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                textView.insertText("\n", replacementRange: textView.selectedRange())
                return true
            }
            return false
        }
    }
}
