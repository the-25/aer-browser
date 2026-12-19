import CoreGraphics
import Foundation

/// Draw in a top-down 1920 × 1080 design space.
func drawSatinRibbon(_ c: CGContext) {
    let space = CGColorSpaceCreateDeviceRGB()
    func color(_ rgb: Int) -> CGColor {
        CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    func blend(_ colors: [Int], _ start: CGPoint, _ end: CGPoint) {
        guard let gradient = CGGradient(colorsSpace: space, colors: colors.map(color) as CFArray,
                                        locations: nil) else { return }
        c.drawLinearGradient(gradient, start: start, end: end,
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    // Each panel follows a chain of cubic Bézier segments. Clip both the sheen
    // and the narrow metallic selvedge to the panel so adjacent folds meet.
    func fold(_ start: CGPoint, _ curves: [[CGFloat]], _ colors: [Int],
              from a: CGPoint, to b: CGPoint, trim: Bool = true) {
        let path = CGMutablePath()
        path.move(to: start)
        for p in curves {
            path.addCurve(to: CGPoint(x: p[4], y: p[5]), control1: CGPoint(x: p[0], y: p[1]),
                          control2: CGPoint(x: p[2], y: p[3]))
        }
        path.closeSubpath()
        c.saveGState()
        c.addPath(path)
        c.clip()
        blend(colors, a, b)
        if trim {
            c.addPath(path)
            c.setLineWidth(3)
            c.replacePathWithStrokedPath()
            c.clip()
            blend([0xAF5940, 0xFFE2A3, 0xB6683A, 0xFFF5CE, 0xDB8142, 0x943721, 0xFFE9AD],
                  CGPoint(x: 20, y: 300), CGPoint(x: 1900, y: 660))
        }
        c.restoreGState()
    }

    c.saveGState()
    defer { c.restoreGState() }
    c.clip(to: CGRect(x: 0, y: 0, width: 1920, height: 1080))
    blend([0x390521, 0x630522, 0x900924, 0xC3172C],
          CGPoint(x: 1140, y: 20), CGPoint(x: 830, y: 1100))

    // A turn at the upper left casts a burgundy shadow across the ground.
    fold(CGPoint(x: -50, y: 870), [
        [430, 540, 135, 83, 973, -60],
        [680, -70, 220, -80, -50, -80]
    ], [0x430018, 0x77021E, 0xAB0924, 0x57041E, 0x350119],
         from: CGPoint(x: 100, y: 620), to: CGPoint(x: 484, y: -50), trim: false)
    fold(CGPoint(x: -50, y: 725), [
        [260, 482, 94, 105, 825, -60],
        [570, -68, 225, -84, -50, -80]
    ], [0x74001D, 0xD11029, 0xFF463B, 0xFA2E2F, 0xB10624, 0x720023, 0x45001E],
         from: CGPoint(x: -10, y: 440), to: CGPoint(x: 542, y: -56))

    // Far end of the ribbon and the shaded reverse of the bend.
    fold(CGPoint(x: 1990, y: 100), [
        [1480, 191, 1755, 621, 1020, 731],
        [1110, 837, 1330, 949, 1520, 927],
        [1800, 895, 1820, 541, 1990, 535]
    ], [0x440019, 0x71001F, 0xBA0025, 0xF82136, 0xFF5941, 0xE80823, 0x79001F],
         from: CGPoint(x: 1370, y: 760), to: CGPoint(x: 1890, y: 135))
    fold(CGPoint(x: 1020, y: 731), [
        [1302, 670, 1700, 498, 1715, 757],
        [1720, 908, 1450, 1070, 1160, 1045],
        [864, 1020, 657, 822, 1020, 731]
    ], [0x8B0020, 0x520018, 0x2A0014, 0x490015, 0x9C001F, 0xF22D31],
         from: CGPoint(x: 1100, y: 750), to: CGPoint(x: 1710, y: 690))

    // Broad front sweep. The shared first curve keeps the roll tangent.
    fold(CGPoint(x: 1715, y: 757), [
        [1700, 498, 1302, 670, 1020, 731],
        [570, 828, 485, 437, -60, 602],
        [-60, 728, -60, 970, -60, 1190],
        [536, 762, 765, 1290, 1360, 910],
        [1508, 816, 1680, 618, 1715, 757]
    ], [0x93001F, 0xFA2330, 0xFF5544, 0xF41A29, 0xC20024, 0x82001F,
        0x63001A, 0x970019, 0xDA001F, 0xFF493D, 0xF11B27, 0xA80021, 0x5B001D],
         from: CGPoint(x: 0, y: 690), to: CGPoint(x: 1680, y: 890))
    fold(CGPoint(x: -60, y: 1210), [
        [428, 647, 965, 1354, 1980, 572],
        [1980, 824, 1980, 1030, 1980, 1210]
    ], [0x390018, 0x910024, 0xE20724, 0xFF322F, 0xB10023, 0x57001C],
         from: CGPoint(x: 648, y: 1000), to: CGPoint(x: 1918, y: 640))
}
