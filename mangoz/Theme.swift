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
    /// 消息气泡最大宽 = 流内容宽（面板宽 - 左右 16）的 86%（原型 `.msg`）。
    static let mBubbleMaxWidth: CGFloat = (mPanelWidth - 32) * 0.86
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
