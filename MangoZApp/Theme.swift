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

/// 视觉 tokens 对齐 docs/raw/mangoz-ui-prototype-v0.2.html `:root`。
enum ZTheme {
    static let paper = Color(hex: 0xFFFDF9)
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
