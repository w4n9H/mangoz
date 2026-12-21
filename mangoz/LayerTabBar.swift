import SwiftUI

/// P7.1：M 第二层共用的页签条（叙事层 8 页签 / 设置层分类 tag）：
/// 横向滚动 + 右端溢出三角 + 选中态；对齐 P5.8 叙事层页签条行为。
struct LayerTabBar<Tab: Hashable>: View {
    let tabs: [Tab]
    let title: (Tab) -> String
    let selected: Tab
    let coordinateSpaceName: String
    let onSelect: (Tab) -> Void

    // 页签内容宽 / 视口宽 / 当前横向偏移（滚动坐标）
    @State private var contentWidth: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    private var isOverflow: Bool {
        contentWidth > viewportWidth + 1
    }

    private var atEnd: Bool {
        guard isOverflow else { return false }
        // 内容左右各留 10pt 内边距：scrollTo(.trailing) 把末尾贴到视口右边，
        // 不会滚完尾部那 10pt（+ 余量），所以判末尾要留 12pt 容差，否则滑到底箭头不回 ◂。
        let maxOffset = max(0, contentWidth - viewportWidth)
        return -offset >= maxOffset - 12
    }

    var body: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(tabs, id: \.self) { tab in
                            tabChip(tab)
                                .id(tab)
                        }
                    }
                    // 横向 ScrollView 会把内容压到视口宽，按子项理想宽撑开后才量得到真实内容宽
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .background(
                        GeometryReader { geo in
                            // 宽度 / 滚动偏移用 onChange 直接回写状态：macOS 14 上这套层级里
                            // PreferenceKey（background + preference + onPreferenceChange）
                            // 只收到默认值 0，溢出判定永远 false → 小三角不出现。
                            Color.clear
                                .onChange(of: geo.size.width, initial: true) { _, w in
                                    if abs(w - contentWidth) > 0.5 { contentWidth = w }
                                }
                                .onChange(of: geo.frame(in: .named(coordinateSpaceName)).minX, initial: true) { _, minX in
                                    if abs(minX - offset) > 0.5 { offset = minX }
                                }
                        }
                    )
                }
                .coordinateSpace(name: coordinateSpaceName)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onChange(of: geo.size.width, initial: true) { _, w in
                                if abs(w - viewportWidth) > 0.5 { viewportWidth = w }
                            }
                    }
                )

                if isOverflow {
                    Button {
                        scrollTabs(proxy, toEnd: !atEnd)
                    } label: {
                        ZIcon(kind: atEnd ? .chevronLeft : .chevronRight, size: 10)
                            .foregroundStyle(ZTheme.green)
                            .frame(width: 22, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(atEnd ? "回到前面的页签" : "露出后面的页签")
                    .accessibilityLabel(atEnd ? "回到前面的页签" : "露出后面的页签")
                }
            }
            .onChange(of: selected) { _, tab in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(tab, anchor: .center)
                }
            }
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZTheme.lineSoft).frame(height: 1)
        }
    }

    private func tabChip(_ tab: Tab) -> some View {
        let isSelected = selected == tab
        return Button {
            onSelect(tab)
        } label: {
            Text(title(tab))
                .font(ZTheme.sans(11.5, isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? ZTheme.green : ZTheme.muted)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? ZTheme.greenSoft : Color.clear)
                )
                .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title(tab))
    }

    private func scrollTabs(_ proxy: ScrollViewProxy, toEnd: Bool) {
        guard let first = tabs.first, let last = tabs.last else { return }
        withAnimation(.easeInOut(duration: 0.22)) {
            if toEnd {
                proxy.scrollTo(last, anchor: .trailing)
            } else {
                proxy.scrollTo(first, anchor: .leading)
            }
        }
    }
}
