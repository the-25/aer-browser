import CoreGraphics
import Foundation

/// Top-down coordinates on a 1920 × 1080 artboard.
func drawPolarNight(_ c: CGContext) {
    func ink(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }
    func fade(_ colors: [CGColor], _ top: CGFloat, _ bottom: CGFloat) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors as CFArray, locations: nil) else { return }
        c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func glow(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: Int, _ alpha: CGFloat) {
        let colors = [ink(color, alpha), ink(color, 0)]
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors as CFArray, locations: nil) else { return }
        let center = CGPoint(x: x, y: y)
        c.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                             endRadius: radius, options: [])
    }
    func shape(_ points: [CGFloat], _ color: Int) {
        c.beginPath()
        c.move(to: CGPoint(x: points[0], y: points[1]))
        for i in stride(from: 2, to: points.count, by: 2) {
            c.addLine(to: CGPoint(x: points[i], y: points[i + 1]))
        }
        c.setFillColor(ink(color))
        c.fillPath()
    }
    func sweep(_ start: CGFloat, _ a: CGPoint, _ b: CGPoint, _ end: CGFloat) {
        c.move(to: CGPoint(x: 0, y: start))
        c.addCurve(to: CGPoint(x: 1920, y: end), control1: a, control2: b)
    }
    func drift(_ start: CGFloat, _ a: CGPoint, _ b: CGPoint, _ end: CGFloat,
               _ light: Int, _ shade: Int) {
        c.saveGState()
        sweep(start, a, b, end)
        c.addLine(to: CGPoint(x: 1920, y: 1080))
        c.addLine(to: CGPoint(x: 0, y: 1080))
        c.clip()
        fade([ink(light), ink(shade)], min(start, end), 1080)
        c.restoreGState()
    }
    c.saveGState()
    defer { c.restoreGState() }
    fade([ink(0x040D26), ink(0x092149), ink(0x296598), ink(0xADA5D5)], 0, 910)
    glow(155, 575, 670, 0x1DE7D4, 0.46)
    glow(1890, 460, 580, 0x766CFF, 0.38)

    // Offset strands taper into a narrow luminous rim at the lower fold.
    c.saveGState()
    c.setBlendMode(.plusLighter)
    for i in 0..<88 {
        let t = CGFloat(i) / 87
        let offset = t * t * 440
        c.setStrokeColor(ink(i < 28 ? 0x41FFC3 : 0x0CDCC8, (1 - t) * 0.061))
        c.setLineWidth(4 + t * 20)
        c.move(to: CGPoint(x: -20, y: 540 - offset))
        c.addCurve(to: CGPoint(x: 403 + offset * 0.45, y: 251 - offset),
                   control1: CGPoint(x: 82, y: 345 - offset),
                   control2: CGPoint(x: 595, y: 372 - offset))
        c.addCurve(to: CGPoint(x: 870 + offset, y: -80 - offset),
                   control1: CGPoint(x: 108 + offset, y: 65 - offset),
                   control2: CGPoint(x: 590 + offset, y: 139 - offset))
        c.strokePath()
    }
    c.restoreGState()
    var seed: UInt32 = 779
    func randomUnit() -> CGFloat {
        seed = seed &* 1664525 &+ 1013904223
        return CGFloat(seed) / CGFloat(UInt32.max)
    }
    for _ in 0..<320 {
        let x = randomUnit() * 1920, y = randomUnit() * 600
        let size = randomUnit() * 1.8 + 0.6
        if size > 2.3 { glow(x, y, 6, 0xC8F6FF, 0.3) }
        c.setFillColor(ink(0xE7F8FF, 0.25 + randomUnit() * 0.55))
        c.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
    }

    shape([0,430, 225,582, 293,554, 510,650, 591,619, 845,727, 1120,635,
           1205,661, 1480,543, 1592,584, 1920,366, 1920,1080, 0,1080], 0x446695)
    shape([1480,543, 1592,584, 1920,366, 1750,594, 1623,604, 1548,654], 0x7593C3)
    shape([0,430, 225,582, 293,554, 230,628, 132,591], 0x80C1D8)
    shape([0,630, 318,501, 823,808, 1092,696, 1176,725, 1704,508, 1920,653,
           1920,1080, 0,1080], 0x173767)
    shape([0,630, 318,501, 230,619, 211,608, 83,714, 0,726], 0x5A96B7)
    shape([1704,508, 1655,601, 1660,616, 1472,702, 1544,629, 1300,674], 0x4D73A2)
    drift(557, .init(x: 585, y: 618), .init(x: 778, y: 1000), 687, 0x326B92, 0x0C2152)
    drift(917, .init(x: 880, y: 938), .init(x: 1170, y: 683), 672, 0xADC9E9, 0x305390)

    func fir(_ x: CGFloat, _ y: CGFloat, _ height: CGFloat, _ color: Int) {
        c.saveGState()
        c.translateBy(x: x, y: y)
        c.scaleBy(x: height, y: height)
        for n in 0..<5 {
            let width = 0.073 + CGFloat(n) * 0.026
            let tip = CGFloat(n) * 0.15 - 1
            shape([0,tip, width,tip+0.4, 0,tip+0.36, -width,tip+0.4], color)
        }
        c.restoreGState()
    }
    for _ in 0..<84 {
        let x = 1670 + randomUnit() * 280
        fir(x, 749 - (x - 1670) * 0.21, 22 + randomUnit() * (x - 1590) * 0.45, 0x274876)
    }
    drift(1046, .init(x: 716, y: 1042), .init(x: 1255, y: 752), 720, 0xD0E9FF, 0x506AB2)
    fir(1360, 838, 82, 0x183865)
    fir(1396, 838, 134, 0x112E55)
    fir(1604, 797, 66, 0x17305B)
    glow(1492, 821, 95, 0xFFC292, 0.68)
    shape([1450,827, 1483,767, 1549,754, 1585,806, 1516,820], 0x0D2145)
    shape([1474,770, 1550,751, 1592,806, 1512,819], 0x44659B)
    shape([1474,770, 1550,751, 1558,760, 1482,779], 0xEBF6FF)
    shape([1462,820, 1482,783, 1502,816], 0xFFBC64)
    shape([1480,782, 1484,782, 1484,820, 1480,820], 0x36253A)
    glow(1482, 808, 40, 0xFFAE41, 0.53)
    drift(764, .init(x: 740, y: 728), .init(x: 880, y: 1110), 978, 0x75ADD0, 0x142B60)
    for _ in 0..<53 {
        let x = randomUnit() * 550
        fir(x, 910 + x * 0.04, (1 - x / 565) * (80 + randomUnit() * 230), 0x0C254B)
    }
    drift(856, .init(x: 505, y: 854), .init(x: 932, y: 1060), 1140, 0x36759C, 0x0B1941)
    drift(1120, .init(x: 818, y: 1180), .init(x: 1275, y: 888), 848, 0x5A7BB3, 0x142552)
}
