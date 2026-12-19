import AppKit
import QuartzCore

@MainActor final class WinterVisitor {
    private var scene: CALayer?
    private var cleanup: Task<Void, Never>?

    func clear() {
        cleanup?.cancel()
        cleanup = nil
        scene?.removeFromSuperlayer()
        scene = nil
    }

    func show(in layer: CALayer, size: CGSize, fromLeft: Bool) {
        clear()
        guard size.width > 190, size.height > 150 else { return }
        let root = CALayer()
        root.bounds = CGRect(origin: .zero, size: size)
        root.position = CGPoint(x: size.width / 2, y: size.height / 2)
        root.zPosition = 0.5
        if !fromLeft { root.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1)) }
        layer.addSublayer(root)
        scene = root

        let stop = min(260, (size.width * 0.26).rounded())
        let ground = size.height - 21
        let fox = sprite(width: 33, height: 22, on: root)
        let gift = sprite(width: 18, height: 21, on: root)
        gift.position = CGPoint(x: stop + 42, y: ground - 21)
        let frames = (0..<8).compactMap { foxFrame($0) }
        let box = (0..<3).compactMap { giftFrame($0) }
        guard frames.count == 8, box.count == 3 else { clear(); return }

        // One finite sequence. Movement snaps to whole points, the walk cycle to 10 fps.
        var positions: [NSValue] = []
        var poses: [CGImage] = []
        var gifts: [CGImage] = []
        for i in 0...210 {
            let running = i < 51 || i >= 104
            let phase = i / 3 % 4
            let approach = min(1, Double(i) / 51)
            let retreat = max(0, Double(i - 104) / 45)
            let x = -36 + (stop + 36) * (approach - retreat)
            let bob: CGFloat = running && phase.isMultiple(of: 2) ? 2 : 0
            positions.append(NSValue(point: CGPoint(x: x.rounded(), y: ground - 22 - bob)))
            poses.append(frames[running ? phase : 4 + i / 8 % 4])
            gifts.append(box[i / 6 % 3])
        }
        animate(fox, "position", positions)
        animate(fox, "contents", poses)
        animate(fox, "transform.scale.x", [1, -1, -1], times: [0, 0.481, 1])
        animate(gift, "contents", gifts)
        animate(gift, "opacity", [0, 1, 1, 0], times: [0, 0.04, 0.94, 1], discrete: false, delay: 0.35)
        animate(gift, "transform.scale", [0, 1.16, 1, 1], times: [0, 0.04, 0.07, 1], discrete: false, delay: 0.35)
        cleanup = Task { [weak self] in
            try? await Task.sleep(for: .seconds(7))
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    private func sprite(width: Int, height: Int, on root: CALayer) -> CALayer {
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: width * 2, height: height * 2)
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        root.addSublayer(layer)
        return layer
    }

    private func animate(_ layer: CALayer, _ key: String, _ values: [Any],
                         times: [NSNumber]? = nil, discrete: Bool = true, delay: Double = 0) {
        let motion = CAKeyframeAnimation(keyPath: key)
        motion.values = values
        motion.keyTimes = times
        motion.calculationMode = discrete ? .discrete : .linear
        motion.beginTime = CACurrentMediaTime() + delay * 7
        motion.duration = 7 * (1 - delay)
        motion.fillMode = .both
        motion.isRemovedOnCompletion = false
        layer.add(motion, forKey: key)
    }

    private func foxFrame(_ pose: Int) -> CGImage? {
        let stride = pose < 4 ? [2, 0, -2, 0][pose] : 0
        let wag = [0, 1, 2, 1][pose % 4]
        return image(width: 33, height: 22) { stamp in
            stamp(0, 8 + wag, [
                ".kkkk", "kwwwwkk", "kwwwwookk", ".kwwoooookk", ".kwooooooook",
                "..kooooorrork", "...kroorrrrk", "....kkrrrrk", "......kkkk"
            ])
            for (x, step) in [(12, -stride), (15, stride), (21, -stride), (24, stride)] {
                stamp(x, 17, ["rr", "rr", "kk"])
                stamp(x + step / 2, 19, ["kk", "kk"])
                stamp(x + step, 20, ["kk", "kkk"])
            }
            stamp(10, 11, [
                "...kkkkkkkkkkkk", ".kkooooooooooowk", "kooooooooooooowwk", "kooooooooooooowwk",
                "kooorrooooooowwk", "kroorrrrrrrrwwk", ".krrrwwwwwwwkk", "..kkkkkkkkkk"
            ])
            stamp(18, 5, [
                "kk.......kk", "kok.....kok", "korkkkkkrok",
                "koooooooook", ".kooooooook", ".koooowwoook",
                ".koowwwkwwok", ".kwwwwwkwwwkkk",
                "..kwwwwwwwwwkk", "...kkwwwwwwwk", ".....kkkkkkk"
            ])
            if pose == 6 { stamp(24, 11, ["www", "kkk"]) }
            stamp(13, 0, [
                ".....kkkkkk", "...kkddddddk", "..kdddddrrddk", ".kddkkdrrrdddk",
                ".kdk.kddddddddk", "kwwk.kwwwwwwwwk",
                "kwwk..kkkkkkkk", ".kk"
            ])
            stamp(19, 15, ["dddddddk", ".rrrrrk"])
        }
    }

    private func giftFrame(_ pose: Int) -> CGImage? {
        image(width: 18, height: 21) { stamp in
            stamp(2, 7, [
                "...kkk..kkk", "..kyyykkyyyk", "..kykkyykkyk", "kkkyyyyyyyykkk",
                "kdddddyydddddk", "kdddddyydddddk", "kkkkkkyykkkkkk", ".krrrdyydddrk",
                ".kddddyydddrk",
                ".kddddyydddrk",
                ".kddddyydddrk",
                ".kddddyydddrk",
                ".krrrryyrrrrk", ".kkkkkkkkkkkk"
            ])
            let star = ["..y", "..w", "ywwwy", "..w", "..y"]
            stamp([1, 7, 12][pose], [3, 0, 2][pose], star)
            stamp([13, 1, 6][pose], 5, ["w"])
        }
    }

    private func image(width: Int, height: Int, draw: ((_ x: Int, _ y: Int, _ rows: [String]) -> Void) -> Void) -> CGImage? {
        guard let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let palette: [Character: Int] = ["k": 0x382335, "w": 0xfff6df, "o": 0xff892e,
                                        "r": 0xb83c22, "d": 0xf02b49, "y": 0xffd335]
        draw { x, y, rows in
            for (row, line) in rows.enumerated() {
                for (column, symbol) in line.enumerated() {
                    guard let color = palette[symbol] else { continue }
                    c.setFillColor(red: CGFloat(color >> 16) / 255, green: CGFloat(color >> 8 & 255) / 255,
                                   blue: CGFloat(color & 255) / 255, alpha: 1)
                    c.fill(CGRect(x: x + column, y: height - y - row - 1, width: 1, height: 1))
                }
            }
        }
        return c.makeImage()
    }
}
