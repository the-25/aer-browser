import SwiftUI

/// Aer controls share one small, rounded line vocabulary in a 24-point grid.
/// The surrounding view supplies the color and the icon's explicit size.
struct AerIcon: View {
    enum Symbol: CaseIterable {
        case search, back, forward, reload, close, tabs, plus, menu
        case pin, pinFilled, copy, check, chevronLeft, chevronRight, globe, page
        case history, keyboard, externalArrow, download, privateWindow
    }

    static var swallow: Path {
        var p = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        p.move(to: point(31, 34))
        p.addQuadCurve(to: point(169, 105), control: point(113, 37))
        p.addCurve(to: point(225, 101), control1: point(188, 94), control2: point(202, 94))
        p.addQuadCurve(to: point(187, 131), control: point(203, 103))
        p.addQuadCurve(to: point(204, 235), control: point(206, 167))
        p.addCurve(to: point(130, 155), control1: point(193, 183), control2: point(159, 139))
        p.addLine(to: point(52, 207))
        p.addLine(to: point(102, 151))
        p.addLine(to: point(35, 168))
        p.addCurve(to: point(120, 100), control1: point(106, 137), control2: point(138, 131))
        p.addQuadCurve(to: point(31, 34), control: point(96, 57))
        p.closeSubpath()
        return p
    }

    static func menuMark(in rect: CGRect) -> Path {
        // The wallpaper bird runs off the canvas. Close its neck with a
        // rounded sweep and enlarge the eye and dot for a 19-point glyph.
        var bird = Path()
        bird.move(to: CGPoint(x: 1.6, y: 15.6))
        bird.addCurve(to: CGPoint(x: 9.1, y: 4.7), control1: CGPoint(x: 2.5, y: 11),
                      control2: CGPoint(x: 4.4, y: 5.9))
        bird.addCurve(to: CGPoint(x: 18.1, y: 9), control1: CGPoint(x: 13.3, y: 3.6),
                      control2: CGPoint(x: 16.4, y: 5.9))
        bird.addLine(to: CGPoint(x: 22, y: 10.2))
        bird.addQuadCurve(to: CGPoint(x: 22, y: 11.3), control: CGPoint(x: 23.3, y: 10.8))
        bird.addLine(to: CGPoint(x: 17.1, y: 12.8))
        bird.addQuadCurve(to: CGPoint(x: 17, y: 13.7), control: CGPoint(x: 16.2, y: 13.1))
        bird.addLine(to: CGPoint(x: 17.7, y: 14.1))
        bird.addCurve(to: CGPoint(x: 10, y: 21.8), control1: CGPoint(x: 14.4, y: 16.4),
                      control2: CGPoint(x: 15, y: 21.8))
        bird.addCurve(to: CGPoint(x: 1.6, y: 15.6), control1: CGPoint(x: 6.3, y: 21.8),
                      control2: CGPoint(x: 0.7, y: 20.2))
        bird.closeSubpath()
        let eye = Path(roundedRect: CGRect(x: -1.25, y: -2.2, width: 2.5, height: 4.4), cornerRadius: 1.25)
        bird.addPath(eye, transform: CGAffineTransform(translationX: 13.4, y: 9.4).rotated(by: -21 * .pi / 180))
        bird.addEllipse(in: CGRect(x: 17.6, y: 1.8, width: 4, height: 4))
        let scale = min(rect.width, rect.height) / 24
        return bird.applying(CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: scale).translatedBy(x: -12, y: -12))
    }

    let symbol: Symbol

    init(_ symbol: Symbol) {
        self.symbol = symbol
    }

    var body: some View {
        AerIconShape(symbol: symbol)
            .fill(ForegroundStyle(), style: FillStyle(eoFill: symbol == .menu))
            .aspectRatio(1, contentMode: .fit)
            .accessibilityHidden(true)
    }
}

private struct AerIconShape: Shape {
    let symbol: AerIcon.Symbol

    func path(in rect: CGRect) -> Path {
        var line = Path()

        switch symbol {
        case .search:
            line.addEllipse(in: CGRect(x: 4.3, y: 4.3, width: 12.6, height: 12.6))
            line.move(to: CGPoint(x: 15.2, y: 15.2))
            line.addLine(to: CGPoint(x: 20.1, y: 20.1))

        case .back, .forward:
            let facingLeft = symbol == .back
            let tip: CGFloat = facingLeft ? 4.5 : 19.5
            let tail: CGFloat = facingLeft ? 19.5 : 4.5
            let shoulder: CGFloat = facingLeft ? 11 : 13
            line.move(to: CGPoint(x: tail, y: 12))
            line.addLine(to: CGPoint(x: tip, y: 12))
            line.move(to: CGPoint(x: shoulder, y: 5.5))
            line.addLine(to: CGPoint(x: tip, y: 12))
            line.addLine(to: CGPoint(x: shoulder, y: 18.5))

        case .reload:
            line.move(to: CGPoint(x: 19.2, y: 8.8))
            line.addCurve(to: CGPoint(x: 12, y: 4.3),
                          control1: CGPoint(x: 17.9, y: 6), control2: CGPoint(x: 15.2, y: 4.3))
            line.addCurve(to: CGPoint(x: 4.3, y: 12),
                          control1: CGPoint(x: 7.7, y: 4.3), control2: CGPoint(x: 4.3, y: 7.7))
            line.addCurve(to: CGPoint(x: 12, y: 19.7),
                          control1: CGPoint(x: 4.3, y: 16.3), control2: CGPoint(x: 7.7, y: 19.7))
            line.addCurve(to: CGPoint(x: 19.6, y: 12.7),
                          control1: CGPoint(x: 16, y: 19.7), control2: CGPoint(x: 19.3, y: 16.7))
            line.move(to: CGPoint(x: 19.2, y: 3.8))
            line.addLine(to: CGPoint(x: 19.2, y: 8.8))
            line.addLine(to: CGPoint(x: 14.2, y: 8.8))

        case .close:
            line.move(to: CGPoint(x: 6, y: 6))
            line.addLine(to: CGPoint(x: 18, y: 18))
            line.move(to: CGPoint(x: 6, y: 18))
            line.addLine(to: CGPoint(x: 18, y: 6))

        case .tabs:
            line.addRoundedRect(in: CGRect(x: 3.8, y: 7.6, width: 13.4, height: 13.4),
                                cornerSize: CGSize(width: 2.2, height: 2.2))
            line.move(to: CGPoint(x: 7.8, y: 3.4))
            line.addLine(to: CGPoint(x: 18, y: 3.4))
            line.addQuadCurve(to: CGPoint(x: 20.2, y: 5.6), control: CGPoint(x: 20.2, y: 3.4))
            line.addLine(to: CGPoint(x: 20.2, y: 15.8))

        case .plus:
            line.move(to: CGPoint(x: 5.5, y: 12))
            line.addLine(to: CGPoint(x: 18.5, y: 12))
            line.move(to: CGPoint(x: 12, y: 5.5))
            line.addLine(to: CGPoint(x: 12, y: 18.5))

        case .menu:
            return AerIcon.menuMark(in: rect)

        case .pin, .pinFilled:
            line.move(to: CGPoint(x: 7.5, y: 3.8))
            line.addLine(to: CGPoint(x: 16.5, y: 3.8))
            line.move(to: CGPoint(x: 9, y: 3.8))
            line.addLine(to: CGPoint(x: 9, y: 9.2))
            line.addLine(to: CGPoint(x: 6.8, y: 12.5))
            line.addLine(to: CGPoint(x: 6.8, y: 14.4))
            line.addLine(to: CGPoint(x: 17.2, y: 14.4))
            line.addLine(to: CGPoint(x: 17.2, y: 12.5))
            line.addLine(to: CGPoint(x: 15, y: 9.2))
            line.addLine(to: CGPoint(x: 15, y: 3.8))
            line.move(to: CGPoint(x: 12, y: 14.4))
            line.addLine(to: CGPoint(x: 12, y: 21))

        case .copy:
            line.addRoundedRect(in: CGRect(x: 8, y: 7.5, width: 11.5, height: 13.5),
                                cornerSize: CGSize(width: 2, height: 2))
            line.move(to: CGPoint(x: 15.4, y: 4))
            line.addLine(to: CGPoint(x: 6.6, y: 4))
            line.addQuadCurve(to: CGPoint(x: 4.5, y: 6.1), control: CGPoint(x: 4.5, y: 4))
            line.addLine(to: CGPoint(x: 4.5, y: 16.5))

        case .check:
            line.move(to: CGPoint(x: 4.7, y: 12.2))
            line.addLine(to: CGPoint(x: 9.7, y: 17.2))
            line.addLine(to: CGPoint(x: 19.3, y: 6.8))

        case .chevronLeft, .chevronRight:
            let outer: CGFloat = symbol == .chevronLeft ? 15.2 : 8.8
            let point: CGFloat = symbol == .chevronLeft ? 8.2 : 15.8
            line.move(to: CGPoint(x: outer, y: 5))
            line.addLine(to: CGPoint(x: point, y: 12))
            line.addLine(to: CGPoint(x: outer, y: 19))

        case .globe:
            line.addEllipse(in: CGRect(x: 4, y: 4, width: 16, height: 16))
            line.addEllipse(in: CGRect(x: 8.5, y: 4, width: 7, height: 16))
            line.move(to: CGPoint(x: 4, y: 12))
            line.addLine(to: CGPoint(x: 20, y: 12))

        case .page:
            line.move(to: CGPoint(x: 13.5, y: 3.5))
            line.addLine(to: CGPoint(x: 18.5, y: 8.5))
            line.addLine(to: CGPoint(x: 18.5, y: 18.8))
            line.addQuadCurve(to: CGPoint(x: 16.3, y: 21), control: CGPoint(x: 18.5, y: 21))
            line.addLine(to: CGPoint(x: 7.7, y: 21))
            line.addQuadCurve(to: CGPoint(x: 5.5, y: 18.8), control: CGPoint(x: 5.5, y: 21))
            line.addLine(to: CGPoint(x: 5.5, y: 5.7))
            line.addQuadCurve(to: CGPoint(x: 7.7, y: 3.5), control: CGPoint(x: 5.5, y: 3.5))
            line.closeSubpath()
            line.move(to: CGPoint(x: 13.5, y: 3.5))
            line.addLine(to: CGPoint(x: 13.5, y: 7.1))
            line.addQuadCurve(to: CGPoint(x: 14.9, y: 8.5), control: CGPoint(x: 13.5, y: 8.5))
            line.addLine(to: CGPoint(x: 18.5, y: 8.5))
            line.move(to: CGPoint(x: 9, y: 12.5))
            line.addLine(to: CGPoint(x: 15, y: 12.5))
            line.move(to: CGPoint(x: 9, y: 16.2))
            line.addLine(to: CGPoint(x: 13.5, y: 16.2))

        case .download:
            line.move(to: CGPoint(x: 12, y: 3.5))
            line.addLine(to: CGPoint(x: 12, y: 14.5))
            line.move(to: CGPoint(x: 7.5, y: 10))
            line.addLine(to: CGPoint(x: 12, y: 14.5))
            line.addLine(to: CGPoint(x: 16.5, y: 10))
            line.move(to: CGPoint(x: 4.5, y: 15.5))
            line.addLine(to: CGPoint(x: 4.5, y: 18.5))
            line.addQuadCurve(to: CGPoint(x: 6.5, y: 20.5), control: CGPoint(x: 4.5, y: 20.5))
            line.addLine(to: CGPoint(x: 17.5, y: 20.5))
            line.addQuadCurve(to: CGPoint(x: 19.5, y: 18.5), control: CGPoint(x: 19.5, y: 20.5))
            line.addLine(to: CGPoint(x: 19.5, y: 15.5))

        case .history:
            line.addEllipse(in: CGRect(x: 4.3, y: 4.3, width: 15.4, height: 15.4))
            line.move(to: CGPoint(x: 12, y: 7.4))
            line.addLine(to: CGPoint(x: 12, y: 12))
            line.addLine(to: CGPoint(x: 15.5, y: 14.2))

        case .privateWindow:
            line.move(to: CGPoint(x: 3.5, y: 8.5))
            line.addQuadCurve(to: CGPoint(x: 12, y: 7.2), control: CGPoint(x: 7.4, y: 7.2))
            line.addQuadCurve(to: CGPoint(x: 20.5, y: 8.5), control: CGPoint(x: 16.6, y: 7.2))
            line.addLine(to: CGPoint(x: 19.5, y: 13.8))
            line.addQuadCurve(to: CGPoint(x: 16.4, y: 16.5), control: CGPoint(x: 19, y: 16.5))
            line.addQuadCurve(to: CGPoint(x: 12, y: 13.9), control: CGPoint(x: 13.8, y: 16.5))
            line.addQuadCurve(to: CGPoint(x: 7.6, y: 16.5), control: CGPoint(x: 10.2, y: 16.5))
            line.addQuadCurve(to: CGPoint(x: 4.5, y: 13.8), control: CGPoint(x: 5, y: 16.5))
            line.closeSubpath()
            line.move(to: CGPoint(x: 6.7, y: 11.1))
            line.addQuadCurve(to: CGPoint(x: 9.7, y: 11.1), control: CGPoint(x: 8.2, y: 10.3))
            line.move(to: CGPoint(x: 14.3, y: 11.1))
            line.addQuadCurve(to: CGPoint(x: 17.3, y: 11.1), control: CGPoint(x: 15.8, y: 10.3))

        case .keyboard:
            line.addRoundedRect(in: CGRect(x: 3.2, y: 6.3, width: 17.6, height: 12.6),
                                cornerSize: CGSize(width: 2.3, height: 2.3))
            for y: CGFloat in [9.5, 12.5] {
                for x: CGFloat in [6.7, 10.2, 13.7, 17.2] {
                    line.move(to: CGPoint(x: x, y: y))
                    line.addLine(to: CGPoint(x: x + 0.2, y: y))
                }
            }
            line.move(to: CGPoint(x: 8.3, y: 15.5))
            line.addLine(to: CGPoint(x: 15.7, y: 15.5))

        case .externalArrow:
            line.move(to: CGPoint(x: 18.5, y: 18.5))
            line.addLine(to: CGPoint(x: 5.5, y: 5.5))
            line.move(to: CGPoint(x: 5.5, y: 13))
            line.addLine(to: CGPoint(x: 5.5, y: 5.5))
            line.addLine(to: CGPoint(x: 13, y: 5.5))
        }

        var drawing = line.strokedPath(StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
        if symbol == .pinFilled {
            drawing.addRoundedRect(in: CGRect(x: 10.2, y: 5.5, width: 3.6, height: 3),
                                   cornerSize: CGSize(width: 0.7, height: 0.7))
        }
        let scale = min(rect.width, rect.height) / 24
        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: rect.midX - 12 * scale,
                                            y: rect.midY - 12 * scale))
        return drawing.applying(transform)
    }
}
