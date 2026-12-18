import SwiftUI

/// 原型里的线性图标（24×24 viewBox，stroke 1.8 圆头圆角，对齐 `.icon`）。
struct ZIcon: View {
    enum Kind {
        case layers
        case pin
        case chevronRight
        case chevronLeft
        case arrowUp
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
        }
        return path
    }
}
