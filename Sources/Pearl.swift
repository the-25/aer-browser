import CoreGraphics
import Foundation

/// Frosted blown glass, on the same 1920 × 1080 artboard as the other winter scenes.
func drawPearl(_ c: CGContext, aspect: CGFloat) {
    func color(_ v: Int, _ a: CGFloat = 1) -> CGColor {
        CGColor(red: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255,
                blue: CGFloat(v & 255) / 255, alpha: a)
    }
    func gradient(_ colors: [CGColor], _ start: CGPoint, _ end: CGPoint, radius: CGFloat = 0) {
        guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) else { return }
        if radius > 0 {
            c.drawRadialGradient(g, startCenter: start, startRadius: 0, endCenter: end,
                                 endRadius: radius, options: [.drawsAfterEndLocation])
        } else {
            c.drawLinearGradient(g, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }
    gradient([color(0xA5B8DC), color(0xE4E8FA), color(0xFFE9DA), color(0xFFBEAD)],
             CGPoint(x: 400, y: -100), CGPoint(x: 850, y: 1160))
    let gold = [0xA56442, 0xFFDAAA, 0xFFFAE0, 0xBC7444, 0x88442C, 0xFFD296].map { color($0) }
    func ornament(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ tint: Int) {
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: x, y: y)
        c.scaleBy(x: r / 200 * min(1, 16 / (9 * aspect)), y: r / 200 * min(1, 9 * aspect / 16))
        c.setStrokeColor(color(0xB57B50))
        c.setLineWidth(1.1)
        c.strokeLineSegments(between: [CGPoint(x: 0, y: -5000), CGPoint(x: 0, y: -246)])
        c.setLineWidth(3)
        c.strokeEllipse(in: CGRect(x: -13, y: -246, width: 26, height: 30))
        c.saveGState()
        c.addPath(CGPath(roundedRect: CGRect(x: -32, y: -221, width: 64, height: 32),
                         cornerWidth: 7, cornerHeight: 6, transform: nil))
        c.clip()
        gradient(gold, CGPoint(x: -32, y: 0), CGPoint(x: 32, y: 0))
        c.restoreGState()
        let bounds = CGRect(x: -200, y: -200, width: 400, height: 400)
        c.addEllipse(in: bounds)
        c.clip()
        gradient([color(0xFFFEFA), color(0xF8F2FA), color(tint), color(0xFDD9C6), color(0xFFFAE6)],
                 CGPoint(x: -82, y: -104), .zero, radius: 204)
        gradient([color(0xFFFFFF, 0), color(0xFFFFFF, 0), color(0xFFFFFF, 0.55), color(0xFFFFFF, 0)],
                 CGPoint(x: 65, y: 74), CGPoint(x: 22, y: 12), radius: 215)
        c.rotate(by: -0.39)
        for i in -10...10 {
            let a = CGFloat(i) * .pi / 22
            let width = 200 * cos(a)
            c.setStrokeColor(color(0xFFFFFF, 0.36))
            c.setLineWidth(1.3)
            c.strokeEllipse(in: CGRect(x: -width, y: -200, width: 2 * width, height: 400))
        }
        c.setStrokeColor(color(0xFFFFFF, 0.8))
        c.setLineWidth(3)
        c.strokeEllipse(in: bounds)
    }
    ornament(365, 336, 65, 0xEBA689)
    ornament(94, 650, 245, 0x97A8DB)
    ornament(1780, 400, 132, 0xB4B1D9)
    ornament(1520, 766, 180, 0xF1AA91)
    for i in 0...2 {
        c.saveGState()
        let y = CGFloat(750 + i * 125)
        c.move(to: CGPoint(x: 0, y: y))
        c.addCurve(to: CGPoint(x: 1920, y: y - 60), control1: CGPoint(x: 720, y: y + 315),
                   control2: CGPoint(x: 1370, y: y - 185))
        c.addLine(to: CGPoint(x: 1920, y: 1200))
        c.addLine(to: CGPoint(x: 0, y: 1200))
        c.clip()
        gradient([color(0xFFF8EE), color(0xE7E9FA), color(0xA2B3E0)],
                 CGPoint(x: 1000, y: y - 85), CGPoint(x: 1020, y: y + 185))
        c.restoreGState()
        c.translateBy(x: 1920, y: 0)
        c.scaleBy(x: -1, y: 1)
    }
}
