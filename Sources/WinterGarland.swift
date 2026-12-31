import AppKit
import SwiftUI
import QuartzCore

struct WinterGarland: NSViewRepresentable {
    let animated: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> GarlandView { GarlandView() }
    func updateNSView(_ view: GarlandView, context: Context) {
        view.acceptsInput = context.environment.isEnabled
        view.animated = animated && !reduceMotion
    }

    final class GarlandView: NSView {
        private let palettes: [[NSColor]] = [
            [.systemRed, .systemOrange, .systemMint, .systemBlue, .systemYellow, .systemPink],
            [0xFFAE29, 0xFFDB76, 0xFF9535, 0xFFF2BB].map(GarlandView.light),
            [0x14DAB1, 0x1BE6FF, 0x528CFF, 0xA677FF, 0x61E3F6, 0x6DFAB7].map(GarlandView.light)
        ]
        private static func light(_ rgb: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        private var palette = 0
        private var colors: [NSColor] { palettes[palette] }
        private static let instances = NSMapTable<NSWindow, GarlandView>.weakToWeakObjects()
        private var wire = CAShapeLayer()
        private var monitor: Any?
        private var glassLayers: [CAGradientLayer] = []
        private var halos: [CAGradientLayer] = []
        private var lamps: [CALayer] = []
        private var hovered: Int?
        private var lastWidth: CGFloat = 0
        var acceptsInput = true
        var animated = true {
            didSet {
                if !animated && oldValue {
                    wire.removeAnimation(forKey: "bounce")
                    for lamp in lamps {
                        lamp.removeAnimation(forKey: "swing")
                        lamp.removeAnimation(forKey: "bounce")
                    }
                }
            }
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, Self.instances.object(forKey: window) === self {
                Self.instances.removeObject(forKey: window)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            hovered = nil
            guard let window else { return }
            Self.instances.setObject(self, forKey: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
                guard let self, self.acceptsInput, let window = self.window, window === event.window,
                      window.isKeyWindow, !self.isHiddenOrHasHiddenAncestor else { return event }
                if event.type == .mouseMoved {
                    self.mouseMoved(with: event)
                } else if event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty {
                    self.changePalette(at: self.convert(event.locationInWindow, from: nil))
                }
                return event
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func layout() {
            super.layout()
            let width = bounds.width
            guard let layer, width > 0, width != lastWidth else { return }
            lastWidth = width
            hovered = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            layer.sublayers?.forEach { $0.removeFromSuperlayer() }
            lamps.removeAll()
            glassLayers.removeAll()
            halos.removeAll()
            let spans = max(1, Int((width / 375).rounded()))
            let span = width / CGFloat(spans)
            let sag = min(31, span * 0.082)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 5))
            for i in 0..<spans {
                path.addQuadCurve(to: CGPoint(x: CGFloat(i+1) * span, y: 5),
                                  control: CGPoint(x: (CGFloat(i) + 0.5) * span, y: 5 + sag * 2))
            }
            wire = CAShapeLayer()
            wire.path = path
            wire.fillColor = nil
            wire.strokeColor = NSColor(srgbRed: 0.13, green: 0.26, blue: 0.27, alpha: 0.65).cgColor
            wire.lineWidth = 1.25
            wire.shadowColor = NSColor.white.cgColor
            wire.shadowOpacity = 0.45
            wire.shadowOffset = CGSize(width: 0, height: 1)
            wire.shadowRadius = 0.5
            wire.frame = bounds
            layer.addSublayer(wire)
            let count = max(1, Int((width / 41).rounded()))
            for i in 0..<count {
                let x = (CGFloat(i) + 0.5) * width / CGFloat(count)
                let t = (x / span).truncatingRemainder(dividingBy: 1)
                let lamp = makeLamp(colors[i % colors.count])
                lamp.position = CGPoint(x: x, y: 5 + sag * 4 * t * (1 - t))
                lamp.setAffineTransform(CGAffineTransform(rotationAngle: 0.18 * sin(CGFloat(i) * 2.3)))
                layer.addSublayer(lamp)
                lamps.append(lamp)
            }
        }

        private func makeLamp(_ color: NSColor) -> CALayer {
            let lamp = CALayer()
            lamp.bounds = CGRect(x: 0, y: 0, width: 10, height: 21)
            lamp.anchorPoint = CGPoint(x: 0.5, y: 0)
            lamp.shadowColor = NSColor.white.cgColor
            lamp.shadowOffset = .zero
            lamp.shadowRadius = 3
            lamp.shadowPath = CGPath(ellipseIn: CGRect(x: -2, y: 4, width: 14, height: 17), transform: nil)
            let halo = CAGradientLayer()
            halo.type = .radial
            halo.frame = CGRect(x: -27, y: -19, width: 64, height: 64)
            halo.startPoint = CGPoint(x: 0.5, y: 0.5)
            halo.endPoint = CGPoint(x: 1, y: 1)
            halo.locations = [0, 0.32, 1]
            halo.colors = glowColors(color)
            halo.opacity = 0
            lamp.addSublayer(halo)
            halos.append(halo)
            let socket = CALayer()
            socket.frame = CGRect(x: 2.5, y: -0.5, width: 5, height: 7)
            socket.backgroundColor = NSColor(srgbRed: 0.19, green: 0.29, blue: 0.29, alpha: 1).cgColor
            socket.cornerRadius = 1.5
            lamp.addSublayer(socket)
            let glass = CAGradientLayer()
            glass.frame = CGRect(x: 0, y: 5, width: 10, height: 15)
            glass.cornerRadius = 5
            glass.colors = glassColors(color)
            glassLayers.append(glass)
            glass.shadowColor = color.cgColor
            glass.shadowOpacity = 0.9
            glass.shadowOffset = .zero
            glass.shadowRadius = 5
            glass.shadowPath = CGPath(ellipseIn: glass.bounds, transform: nil)
            lamp.addSublayer(glass)
            let glint = CALayer()
            glint.frame = CGRect(x: 2, y: 3, width: 2, height: 6)
            glint.cornerRadius = 1
            glint.backgroundColor = NSColor.white.withAlphaComponent(0.78).cgColor
            glass.addSublayer(glint)
            return lamp
        }

        private func glassColors(_ color: NSColor) -> [CGColor] {
            [color.cgColor, color.blended(withFraction: 0.52, of: .white)?.cgColor ?? color.cgColor]
        }

        private func glowColors(_ color: NSColor) -> [CGColor] {
            [NSColor.white.cgColor, color.withAlphaComponent(0.85).cgColor, color.withAlphaComponent(0).cgColor]
        }

        @MainActor static func strike(in window: NSWindow, from: CGPoint, to: CGPoint, radius: CGFloat) -> CGPoint? {
            guard let view = instances.object(forKey: window), view.window === window,
                  !view.isHiddenOrHasHiddenAncestor, !view.lamps.isEmpty else { return nil }
            let a = view.convert(from, from: nil), b = view.convert(to, from: nil)
            guard let point = view.contact(a, b, radius: radius) else { return nil }
            view.ring(at: point, upward: b.y < a.y)
            return view.convert(point, to: nil)
        }

        // Sweep in travel order so a fast throw encounters the nearest part first.
        private func contact(_ a: CGPoint, _ b: CGPoint, radius: CGFloat) -> CGPoint? {
            let area = bounds.insetBy(dx: -radius, dy: -radius)
            guard max(a.y, b.y) >= area.minY, min(a.y, b.y) <= area.maxY,
                  max(a.x, b.x) >= area.minX, min(a.x, b.x) <= area.maxX,
                  let path = wire.path else { return nil }
            let cable = path.copy(strokingWithWidth: 2 * radius + wire.lineWidth,
                                  lineCap: .round, lineJoin: .round, miterLimit: 1)
            let offset = (wire.presentation()?.position.y ?? wire.position.y) - wire.position.y
            let reach = radius + 22
            let nearby = lamps.compactMap { lamp -> CGAffineTransform? in
                guard lamp.position.x >= min(a.x, b.x) - reach,
                      lamp.position.x <= max(a.x, b.x) + reach else { return nil }
                let visible = lamp.presentation() ?? lamp
                var transform = visible.affineTransform()
                transform.tx += visible.position.x
                transform.ty += visible.position.y
                return transform.inverted()
            }
            let dx = b.x - a.x, dy = b.y - a.y
            let steps = max(1, Int(ceil(hypot(dx, dy) / max(0.5, radius * 0.3))))
            for k in 0...steps {
                let t = CGFloat(k) / CGFloat(steps)
                let p = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
                if cable.contains(CGPoint(x: p.x, y: p.y - offset)) { return p }
                for inverse in nearby {
                    let local = p.applying(inverse)
                    // Glass is a 10 x 15 capsule under a narrow socket.
                    let glassY = min(15, max(10, local.y))
                    if hypot(local.x, local.y - glassY) <= radius + 5 { return p }
                    if hypot(max(0, abs(local.x) - 2.5), max(0, abs(local.y - 3) - 3.5)) <= radius { return p }
                }
            }
            return nil
        }

        private func ring(at point: CGPoint, upward: Bool) {
            let now = CACurrentMediaTime()
            if animated {
                let bounce = CAKeyframeAnimation(keyPath: "position.y")
                let d: Double = upward ? -1 : 1
                bounce.values = [0, d * 8, -d * 5, d * 3, -d * 1.6, d * 0.8, 0]
                bounce.isAdditive = true
                bounce.calculationMode = .cubic
                bounce.duration = 0.95
                wire.add(bounce, forKey: "bounce")
                for lamp in lamps { lamp.add(bounce, forKey: "bounce") }
            }
            for i in lamps.indices {
                let distance = Double(lamps[i].position.x - point.x)
                let strength = 0.28 + 0.72 * exp(-abs(distance) / 380)
                let start = animated ? now + abs(distance) / 1450 : now
                let direction: Double = distance < 0 ? 1 : -1
                pulse(i, at: start, amplitude: direction * strength * 1.55)
                guard animated else { continue }
                let flash = CAKeyframeAnimation(keyPath: "opacity")
                flash.values = [0, strength, 0.08, strength * 0.78, 0, strength * 0.43, 0]
                flash.keyTimes = [0, 0.07, 0.25, 0.36, 0.58, 0.7, 1]
                flash.beginTime = start
                flash.duration = 1.2
                halos[i].add(flash, forKey: "halo")
            }
        }

        private func lampIndex(at p: CGPoint) -> Int? {
            guard bounds.contains(p), !lamps.isEmpty else { return nil }
            let i = Int(p.x / bounds.width * CGFloat(lamps.count))
            guard lamps.indices.contains(i) else { return nil }
            let lamp = lamps[i].presentation() ?? lamps[i]
            let offset = CGPoint(x: 0, y: 12).applying(lamp.affineTransform())
            return hypot(p.x - lamp.position.x - offset.x, p.y - lamp.position.y - offset.y) <= 14 ? i : nil
        }

        override func mouseMoved(with event: NSEvent) {
            guard let i = lampIndex(at: convert(event.locationInWindow, from: nil)) else {
                hovered = nil
                return
            }
            guard i != hovered else { return }
            hovered = i
            let now = CACurrentMediaTime()
            for j in max(0, i-4)...min(lamps.count-1, i+4) {
                let distance = abs(j-i)
                if distance > 0 && (!animated || lamps[j].animation(forKey: "glow") != nil) { continue }
                let direction: Double = j == i ? (event.deltaX < 0 ? 1 : -1) : (j < i ? 1 : -1)
                pulse(j, at: now + Double(distance) * 0.065, amplitude: direction * (1 - 0.16 * Double(distance)))
            }
        }

        func changePalette(at point: CGPoint) {
            guard let i = lampIndex(at: point) else { return }
            palette = (palette + 1) % palettes.count
            let now = CACurrentMediaTime()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            for j in lamps.indices {
                let color = colors[j % colors.count]
                let start = now + Double(abs(j-i)) * 0.04
                let glass = glassLayers[j]
                let fade = CABasicAnimation(keyPath: "colors")
                fade.fromValue = glass.presentation()?.colors ?? glass.colors
                glass.colors = glassColors(color)
                glass.shadowColor = color.cgColor
                halos[j].colors = glowColors(color)
                guard animated else {
                    glass.removeAnimation(forKey: "palette")
                    continue
                }
                fade.toValue = glass.colors
                fade.duration = 0.16
                fade.beginTime = start
                fade.fillMode = .backwards
                glass.add(fade, forKey: "palette")
                pulse(j, at: start, amplitude: j < i ? 1 : -1)
            }
        }

        private func pulse(_ i: Int, at start: CFTimeInterval, amplitude: Double) {
            let lamp = lamps[i]
            let glow = CAKeyframeAnimation(keyPath: "opacity")
            glow.values = [0, abs(amplitude), abs(amplitude) * 0.6, 0]
            glow.keyTimes = [0, 0.14, 0.4, 1]
            glow.beginTime = start
            glow.duration = 0.88
            halos[i].add(glow, forKey: "halo")
            let spark = CAKeyframeAnimation(keyPath: "shadowOpacity")
            spark.values = [0, 1, 0]
            spark.beginTime = start
            spark.duration = 0.55
            lamp.add(spark, forKey: "glow")
            guard animated else { return }
            let swing = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            swing.isAdditive = true
            swing.values = [0, amplitude * 0.98, -amplitude * 0.55, amplitude * 0.3, -amplitude * 0.1, 0]
            swing.calculationMode = .cubic
            swing.beginTime = start
            swing.duration = 1.12
            lamp.add(swing, forKey: "swing")
        }
    }
}
