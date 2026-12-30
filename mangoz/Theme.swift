import SwiftUI
import AppKit

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

/// 窗口几何（原型 420 pt 宽 / 近满高；P1.6 曾收到 360 pt；2026-12-21 先放宽到 400 / 740 实机嫌大，
/// 落到 380 pt 宽 × 高 520–700 pt（约 66% 可视高）：比 P1 略大、不贴满屏）。
enum ZLayout {
    static let mPanelWidth: CGFloat = 380
    static let mPanelMaxHeight: CGFloat = 700
    static let mPanelMinHeight: CGFloat = 520
    static let mPanelShadowLeft: CGFloat = 44
    static let mPanelShadowVertical: CGFloat = 14
    /// 消息气泡最大宽 = 流内容宽（面板宽 - 左右 16）的 93%（原型 `.msg` 86%；2026-12-28 按要求右侧空白减半：86% → 93%）。
    static let mBubbleMaxWidth: CGFloat = (mPanelWidth - 32) * 0.93
}

/// 视觉 tokens **严格取原型色值** docs/raw/mangoz-ui-prototype-v0.2.html `:root`（2026-12-21 试过加暖，
/// 实机偏黄、用户要求按原图色值；纸底 / 线 / 字 / 阴影全部回到原型值，不再自行调暖）。
enum ZTheme {
    /// 纸底（原型 `--paper:#fffdf9`）。
    static let paper = Color(hex: 0xFFFDF9)
    /// 卡片 / 气泡 / 输入框（原型 `#fff`；保留 token 方便统一引用）。
    static let surface = Color(hex: 0xFFFFFF)
    static let ink = Color(hex: 0x14171E)
    static let ink2 = Color(hex: 0x3A4256)
    static let muted = Color(hex: 0x7C7A72)
    static let line = Color(hex: 0xE7E0D2)
    static let lineSoft = Color(hex: 0xF1EDE3)
    static let green = Color(hex: 0x2F6F5E)
    static let greenDeep = Color(hex: 0x245748)
    static let greenSoft = Color(hex: 0x2F6F5E, opacity: 0.09)
    static let amber = Color(hex: 0xC97B3F)
    static let rose = Color(hex: 0xB06367)
    static let userBubble = Color(hex: 0x2F6F5E, opacity: 0.13)
    static let userText = Color(hex: 0x173A30)
    static let placeholder = Color(hex: 0xA9A498)
    static let onGreen = Color(hex: 0xF8FCFA)
    static let dot = Color(hex: 0x7FD0AD)
    /// 投影色 = 原型 `--ink` `#14171E`（原型阴影就是 rgba(20,23,30,…)）。
    static let shadow = Color(hex: 0x14171E)

    /// 她自己画的形象（`Resources/Avatar.png`，2026-12-30 换头像）；缺图回退绿圆「Z」。
    static let avatarImage: NSImage? = {
        guard let url = Bundle.main.url(forResource: "Avatar", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    static func serif(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        .custom("Songti SC", size: size).weight(weight)
    }

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

/// 圆形头像：她自己画的形象（`Resources/Avatar.png`），缺图回退绿圆「Z」。
/// 状态点 / 角标由调用方叠在外部。
struct ZAvatar: View {
    var size: CGFloat

    var body: some View {
        Group {
            if let avatar = ZTheme.avatarImage {
                Image(nsImage: avatar)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(ZTheme.line, lineWidth: 0.5))
            } else {
                ZStack {
                    Circle().fill(ZTheme.green).frame(width: size, height: size)
                    Text("Z")
                        .font(ZTheme.serif(size * 0.47, .bold))
                        .foregroundStyle(Color(hex: 0xF7FBF9))
                        .frame(width: size, height: size)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// 只圆左上 / 左下（右侧贴屏幕边）。
struct LeftRoundedRectangle: Shape {
    var radius: CGFloat
    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(
            cornerRadii: .init(
                topLeading: radius, bottomLeading: radius,
                bottomTrailing: 0, topTrailing: 0
            ),
            style: .continuous
        ).path(in: rect)
    }
}

/// 面板内确认框数据（P6.6 手测修正：M 面板是 `.nonactivatingPanel` 浮窗，SwiftUI `.alert`
/// 在这种窗口里可能弹不出来 / 点了系统按钮没反应；统一改用面板内 `ZConfirmOverlay`）。
struct ZConfirmDialog: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    var destructive: Bool = true
    let action: () -> Void
}

/// 面板内确认层：半透明遮罩 + 居中卡片，铺满父视图；点遮罩 = 取消，点确认执行 `dialog.action`。
struct ZConfirmOverlay: View {
    let dialog: ZConfirmDialog
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            ZTheme.shadow.opacity(0.16)
                .contentShape(Rectangle())
                .onTapGesture { onCancel() }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(dialog.title)
                    .font(ZTheme.serif(13.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(dialog.message)
                    .font(ZTheme.sans(11))
                    .foregroundStyle(ZTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button(action: onCancel) {
                        Text("取消")
                            .font(ZTheme.sans(10.5, .medium))
                            .foregroundStyle(ZTheme.muted)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(ZTheme.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(ZTheme.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    Button(action: dialog.action) {
                        Text(dialog.confirmTitle)
                            .font(ZTheme.sans(10.5, .semibold))
                            .foregroundStyle(ZTheme.onGreen)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(dialog.destructive ? ZTheme.rose : ZTheme.green)
                            )
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 2)
            }
            .padding(14)
            .frame(maxWidth: 280, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 1)
            )
            .shadow(color: ZTheme.shadow.opacity(0.20), radius: 18, x: 0, y: 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityAddTraits(.isModal)
    }
}
