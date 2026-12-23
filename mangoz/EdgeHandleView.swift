import SwiftUI
import Foundation

/// 右缘窄标签（展开 M 的第二个入口，对齐原型 `.edge-handle`）：42 pt 宽，垂直居中贴屏幕右缘。
/// P1 无「等你确认」角标（恒空）；悬停 450 ms 滑出放 P7。
struct EdgeHandleView: View {
    @EnvironmentObject private var model: AppModel
    let onOpen: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onOpen) {
            VStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    Circle()
                        .fill(ZTheme.green)
                        .frame(width: 28, height: 28)
                    Text("Z")
                        .font(ZTheme.serif(13, .bold))
                        .foregroundStyle(Color(hex: 0xF7FBF9))
                        .frame(width: 28, height: 28)
                    Circle()
                        .fill(ZTheme.dot)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(ZTheme.paper, lineWidth: 2))
                        .offset(x: 1.5, y: 1.5)
                }
                VStack(spacing: 1.6) {
                    ForEach([model.selfProfile.pronoun, "在", "这"], id: \.self) { character in
                        Text(character)
                            .font(ZTheme.sans(10))
                            .foregroundStyle(ZTheme.muted)
                    }
                }
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate
                    Text("‹")
                        .font(ZTheme.mono(11, .medium))
                        .foregroundStyle(ZTheme.green)
                        .offset(x: -1.5 * (1 - cos(2 * .pi * phase / 2.2)))
                }
            }
            .frame(width: 42)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(
                // 阴影只挂背景形状，避免把手内容被内投影压暗（同 MView）
                LeftRoundedRectangle(radius: 16)
                    .fill(hovered ? ZTheme.surface : ZTheme.paper)
                    .shadow(color: ZTheme.shadow.opacity(0.16), radius: 12, x: -6, y: 2)
            )
            .overlay(
                LeftRoundedRectangle(radius: 16)
                    .stroke(ZTheme.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("展开 MangoZ")
        .accessibilityLabel("展开 MangoZ")

    }
}
