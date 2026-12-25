import SwiftUI

/// 原型里的线性图标（24×24 viewBox，stroke 1.8 圆头圆角，对齐 `.icon`）。
struct ZIcon: View {
    enum Kind {
        case layers
        case pin
        case chevronRight
        case chevronLeft
        case arrowUp
        case mic
        case stop
        case waveform
        case image
        case export
        /// P7.1：设置（三条滑杆；与叙事层 `layers` 并排）
        case sliders
        /// P8.3：工作台（分栏看板）
        case workbench
    }

    let kind: Kind
    var size: CGFloat = 16

    var body: some View {
        IconShape(kind: kind)
            .stroke(style: StrokeStyle(lineWidth: size / 24 * 1.8, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
    }
}

private struct IconShape: Shape {
    let kind: ZIcon.Kind

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale)
        }
        var path = Path()
        switch kind {
        case .layers:
            path.move(to: p(12, 3))
            path.addLine(to: p(3, 8))
            path.addLine(to: p(12, 13))
            path.addLine(to: p(21, 8))
            path.closeSubpath()
            path.move(to: p(3, 13))
            path.addLine(to: p(12, 18))
            path.addLine(to: p(21, 13))
        case .pin:
            path.move(to: p(12, 17))
            path.addLine(to: p(12, 22))
            path.move(to: p(9, 10.8))
            path.addLine(to: p(9, 4))
            path.addLine(to: p(15, 4))
            path.addLine(to: p(15, 10.8))
            path.addLine(to: p(17, 14))
            path.addLine(to: p(7, 14))
            path.closeSubpath()
        case .chevronRight:
            path.move(to: p(9, 6))
            path.addLine(to: p(15, 12))
            path.addLine(to: p(9, 18))
        case .chevronLeft:
            path.move(to: p(15, 6))
            path.addLine(to: p(9, 12))
            path.addLine(to: p(15, 18))
        case .arrowUp:
            path.move(to: p(12, 19))
            path.addLine(to: p(12, 5))
            path.move(to: p(5, 12))
            path.addLine(to: p(12, 5))
            path.addLine(to: p(19, 12))
        case .mic:
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 9 * scale, y: rect.minY + 3 * scale,
                           width: 6 * scale, height: 10 * scale),
                cornerSize: CGSize(width: 3 * scale, height: 3 * scale)
            )
            path.move(to: p(5, 11))
            path.addCurve(to: p(19, 11), control1: p(5, 20.3), control2: p(19, 20.3))
            path.move(to: p(12, 18))
            path.addLine(to: p(12, 21))
            path.move(to: p(8, 21))
            path.addLine(to: p(16, 21))
        case .stop:
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 6 * scale, y: rect.minY + 6 * scale,
                           width: 12 * scale, height: 12 * scale),
                cornerSize: CGSize(width: 2 * scale, height: 2 * scale)
            )
        case .waveform:
            let bars: [(CGFloat, CGFloat, CGFloat)] = [
                (4, 10, 14), (8, 6, 18), (12, 3, 21), (16, 7, 17), (20, 10, 14),
            ]
            for (x, y1, y2) in bars {
                path.move(to: p(x, y1))
                path.addLine(to: p(x, y2))
            }
        case .image:
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 3 * scale, y: rect.minY + 4 * scale,
                           width: 18 * scale, height: 16 * scale),
                cornerSize: CGSize(width: 3 * scale, height: 3 * scale)
            )
            path.addEllipse(in: CGRect(x: rect.minX + 7 * scale, y: rect.minY + 7.5 * scale,
                                       width: 3 * scale, height: 3 * scale))
            path.move(to: p(4, 17))
            path.addLine(to: p(9, 12.5))
            path.addLine(to: p(13, 16))
            path.addLine(to: p(16, 13.5))
            path.addLine(to: p(20, 17))
        case .export:
            // 导出：托盘 + 向上箭头
            path.move(to: p(4, 14.5))
            path.addLine(to: p(4, 20))
            path.addLine(to: p(20, 20))
            path.addLine(to: p(20, 14.5))
            path.move(to: p(12, 15))
            path.addLine(to: p(12, 3.5))
            path.move(to: p(7, 8.5))
            path.addLine(to: p(12, 3.5))
            path.addLine(to: p(17, 8.5))
        case .sliders:
            // 设置：三条滑杆 + 旋钮
            let lines: [(CGFloat, CGFloat)] = [(4, 7), (4, 12), (4, 17)]
            for (x, y) in lines {
                path.move(to: p(x, y))
                path.addLine(to: p(20, y))
            }
            let knobs: [(CGFloat, CGFloat)] = [(9, 7), (15, 12), (11, 17)]
            for (x, y) in knobs {
                path.addEllipse(in: CGRect(
                    x: rect.minX + (x - 2) * scale,
                    y: rect.minY + (y - 2) * scale,
                    width: 4 * scale,
                    height: 4 * scale
                ))
            }
        case .workbench:
            // 工作台：分栏看板（外框 + 左栏竖线 + 右栏两条任务线）
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 3 * scale, y: rect.minY + 4 * scale,
                           width: 18 * scale, height: 16 * scale),
                cornerSize: CGSize(width: 3 * scale, height: 3 * scale)
            )
            path.move(to: p(9, 4))
            path.addLine(to: p(9, 20))
            path.move(to: p(12, 8.8))
            path.addLine(to: p(18, 8.8))
            path.move(to: p(12, 12.4))
            path.addLine(to: p(18, 12.4))
            path.move(to: p(12, 16))
            path.addLine(to: p(15.5, 16))
        }
        return path
    }
}
