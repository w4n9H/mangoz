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

/// 视觉 tokens 对齐 docs/raw/mangoz-ui-prototype-v0.2.html `:root`；
/// 2026-12-21 暖色调取中：原型太冷白、一次加暖过头，纸底 / 表面落在两者之间。
enum ZTheme {
    /// 微暖纸底：介于原型 `#FFFDF9`（实机嫌冷）与过度加暖 `#FAF3E4`（嫌黄）之间。
    static let paper = Color(hex: 0xFCF7EE)
    /// 卡片 / 气泡 / 输入框：近白微暖（保留与原图一样清晰的「白卡浮在暖纸上」层次）。
    static let surface = Color(hex: 0xFFFEFB)
    static let ink = Color(hex: 0x14171E)
    static let ink2 = Color(hex: 0x3A4256)
    static let muted = Color(hex: 0x7D786F)
    static let line = Color(hex: 0xE9E1D1)
    static let lineSoft = Color(hex: 0xF2EDE0)
    static let green = Color(hex: 0x2F6F5E)
    static let greenDeep = Color(hex: 0x245748)
    static let greenSoft = Color(hex: 0x2F6F5E, opacity: 0.09)
    static let amber = Color(hex: 0xC97B3F)
    static let rose = Color(hex: 0xB06367)
    static let userBubble = Color(hex: 0x2F6F5E, opacity: 0.13)
    static let userText = Color(hex: 0x173A30)
    static let placeholder = Color(hex: 0xA8A294)
    static let onGreen = Color(hex: 0xF8FCFA)
    static let dot = Color(hex: 0x7FD0AD)
    /// 暖调投影色（替代冷黑 `#14171E`，阴影不再发灰发冷）。
    static let shadow = Color(hex: 0x241C13)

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
