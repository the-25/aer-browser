import AppKit
import QuartzCore

@MainActor enum SnowballArt {
    // Keep the collision bounds independent of the extended twig and bucket artwork.
    private static var sprites: [Int: CGImage] = [:]

    static func make(part: Int, facing: Int = 0) -> CALayer {
        let direction = part == 0 ? 0 : facing.signum()
        let key = part * 3 + direction
        let ball = CALayer()
        ball.bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let sprite = CALayer()
        let frame: CGRect
        switch part {
        case 1: frame = CGRect(x: -70, y: -24, width: 240, height: 132)
        case 2: frame = CGRect(x: -24, y: -48, width: 148, height: 184)
        default: frame = ball.bounds.insetBy(dx: -8, dy: -8)
        }
        if sprites[key] == nil { sprites[key] = draw(part: part, facing: CGFloat(direction), frame: frame) }
        sprite.contents = sprites[key]
        sprite.frame = frame
        sprite.minificationFilter = .trilinear
        ball.addSublayer(sprite)
        return ball
    }

    private static func draw(part: Int, facing: CGFloat, frame: CGRect) -> CGImage? {
        guard let c = CGContext(data: nil, width: Int(frame.width * 2), height: Int(frame.height * 2),
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: 2, y: -2)
        c.translateBy(x: -frame.minX, y: -frame.maxY)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: alpha)
        }
        func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ ink: CGColor) {
            c.setFillColor(ink)
            c.fillEllipse(in: CGRect(x: x-radius, y: y-radius, width: 2*radius, height: 2*radius))
        }
        func line(_ ink: CGColor, _ width: CGFloat, _ points: (CGFloat, CGFloat)...) {
            c.setStrokeColor(ink)
            c.setLineWidth(width)
            c.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
            c.strokePath()
        }
        let white = color(0xffffff), coal = color(0x242b30)

        if part == 1 {
            let twig = color(0x614737)
            line(twig, 5, (14, 46), (-15, 32), (-31, 14), (-55, 4))
            line(twig, 3, (-31, 14), (-34, -6), (-41, -14))
            line(twig, 3, (-15, 32), (-40, 29))
            line(twig, 5, (87, 45), (114, 40), (135, 24), (157, 19))
            line(twig, 3, (135, 24), (142, 4))
            line(twig, 3, (114, 40), (137, 42), (149, 37))
        }

        let circle = CGRect(x: 0, y: 0, width: 100, height: 100)
        c.saveGState()
        c.addEllipse(in: circle)
        c.clip()
        c.setFillColor(white)
        c.fill(circle)
        if let frost = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [white, color(0xf5fcff), color(0xc7e6fa), color(0x93c5eb)] as CFArray,
                                  locations: [0, 0.55, 0.86, 1]) {
            c.drawRadialGradient(frost, startCenter: CGPoint(x: 29, y: 20), startRadius: 0,
                                 endCenter: CGPoint(x: 39, y: 31), endRadius: 71, options: .drawsAfterEndLocation)
        }
        c.restoreGState()
        c.setStrokeColor(color(0x86b6d4, 0.6))
        c.setLineWidth(1.5)
        c.strokeEllipse(in: circle)

        if part == 1 {
            dot(50 + facing * 9, 30, 5, coal)
            dot(50 + facing * 10, 50, 5, coal)
            dot(50 + facing * 9, 70, 5, coal)
        } else if part == 2 {
            // The far eye and cheek foreshorten as the face turns.
            for side: CGFloat in [-1, 1] {
                let far = max(0, side * facing)
                let x = 50 + facing * 17 + side * (18 - far * 5)
                dot(x, 41 + far, 4.7 - far * 0.8, coal)
            }
            for i in -2...2 {
                let t = CGFloat(i) / 2
                let x = 50 + facing * 15 + t * (20 - max(0, t * facing) * 6)
                dot(x, 73 - 7*t*t, 2.9, coal)
            }
            let nose = 50 + facing * 21
            let tip = facing == 0 ? CGPoint(x: 70, y: 59) : CGPoint(x: nose + facing * 38, y: 54)
            c.setFillColor(color(0xe77820))
            c.move(to: CGPoint(x: nose, y: 47))
            c.addLine(to: tip)
            c.addLine(to: CGPoint(x: nose, y: 60))
            c.fillPath()
            dot(nose, 53.5, 6.5, color(0xe77820))

            let red = color(0xb72b27)
            line(red, 11, (76, 91), (80, 109), (92, 125))
            line(color(0x93231e), 13, (14, 88), (43, 95), (66, 94), (86, 87))
            line(red, 10, (14, 86), (43, 93), (66, 92), (86, 85))

            // Inverted zinc bucket, wider at its rolled rim.
            c.translateBy(x: 47, y: 16)
            c.rotate(by: -0.16)
            c.saveGState()
            c.move(to: CGPoint(x: -38, y: 0))
            c.addLine(to: CGPoint(x: -29, y: -46))
            c.addLine(to: CGPoint(x: 29, y: -46))
            c.addLine(to: CGPoint(x: 38, y: 0))
            c.closePath()
            c.clip()
            if let zinc = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [color(0x66757e), color(0xc2cbd0), color(0x83919a), color(0x52616c)] as CFArray,
                                     locations: [0, 0.26, 0.67, 1]) {
                c.drawLinearGradient(zinc, start: CGPoint(x: -38, y: 0), end: CGPoint(x: 38, y: 0), options: [])
            }
            c.restoreGState()
            line(color(0x78868e), 4, (-29, -46), (29, -46))
            line(color(0x505f68), 6, (-39, 0), (39, 0))
            line(color(0xb1bdc4), 2, (-38, -2), (38, -2))
        }
        return c.makeImage()
    }
}
