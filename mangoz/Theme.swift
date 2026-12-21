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

/// 窗口几何（原型 420 pt 宽 / 近满高；P1.6 曾收到 360 pt；2026-12-21 对照原型偏小，放宽到 400 pt 宽、
/// 高 560–740 pt（约 72% 可视高）；仍留边不占满屏）。
enum ZLayout {
    static let mPanelWidth: CGFloat = 400
    static let mPanelMaxHeight: CGFloat = 740
    static let mPanelMinHeight: CGFloat = 560
    static let mPanelShadowLeft: CGFloat = 44
    static let mPanelShadowVertical: CGFloat = 14
    /// 消息气泡最大宽 = 流内容宽（面板宽 - 左右 16）的 86%（原型 `.msg`）。
    static let mBubbleMaxWidth: CGFloat = (mPanelWidth - 32) * 0.86
}

/// 视觉 tokens 对齐 docs/raw/mangoz-ui-prototype-v0.2.html `:root`；
/// 2026-12-21 按实机「不够暖」把纸底 / 线 / 卡片白整体加暖（纯白卡片在暖纸上发冷）。
enum ZTheme {
    /// 暖纸底（原型 `#FFFDF9` 太接近白，实机加暖到 `#FAF3E4`）。
    static let paper = Color(hex: 0xFAF3E4)
    /// 卡片 / 气泡 / 输入框的暖白（替代纯白 `#FFF`）。
    static let surface = Color(hex: 0xFFFCF6)
    static let ink = Color(hex: 0x14171E)
    static let ink2 = Color(hex: 0x3A4256)
    static let muted = Color(hex: 0x7B7468)
    static let line = Color(hex: 0xE6DBC6)
    static let lineSoft = Color(hex: 0xF0E7D5)
    static let green = Color(hex: 0x2F6F5E)
    static let greenDeep = Color(hex: 0x245748)
    static let greenSoft = Color(hex: 0x2F6F5E, opacity: 0.09)
    static let amber = Color(hex: 0xC97B3F)
    static let rose = Color(hex: 0xB06367)
    static let userBubble = Color(hex: 0x2F6F5E, opacity: 0.13)
    static let userText = Color(hex: 0x173A30)
    static let placeholder = Color(hex: 0xA79E8C)
    static let onGreen = Color(hex: 0xF8FCFA)
    static let dot = Color(hex: 0x7FD0AD)
    /// 暖调投影色（替代冷黑 `#14171E`，阴影不再发灰发冷）。
    static let shadow = Color(hex: 0x2A2013)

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
