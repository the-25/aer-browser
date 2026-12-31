import SwiftUI
import AppKit

struct SnowEdges: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct SnowBank {
    enum Kind { case toolbar, search, floor }
    enum Landing { case miss, settled, spill(CGPoint) }

    let edge: CGRect
    let kind: Kind
    let limit: CGFloat
    let step: CGFloat
    let contour: [CGFloat]
    let base: [CGFloat]
    var depth: [CGFloat]

    init(_ frame: CGRect, kind: Kind) {
        edge = frame
        self.kind = kind
        switch kind {
        case .floor: limit = 38
        case .search: limit = 16
        case .toolbar: limit = 7
        }
        let n = max(4, Int(frame.width / 4))
        step = frame.width / CGFloat(n)
        // Anchors already exclude the outer seven points of each toolbar capsule.
        let radius = min(frame.height / 2, frame.width / 2 + 7)
        let corner = kind == .toolbar ? max(0, radius - 7) : 0
        let spacing = frame.width / CGFloat(n)
        base = (0...n).map { i in
            let inset = min(i, n-i)
            let d = max(0, corner - CGFloat(inset) * spacing)
            return frame.minY + radius - sqrt(max(0, radius*radius - d*d))
        }
        contour = (0...n).map { i in
            let x = CGFloat(i) + frame.minX
            let ripple = 0.80 + 0.11 * sin(x * 0.21) + 0.06 * sin(x * 0.52) + 0.03 * sin(x * 1.7)
            let distance = CGFloat(min(i, n-i)) * spacing
            let support = min(1, (distance + 1) / max(12, corner + 5))
            return kind == .floor ? ripple : ripple * sqrt(support)
        }
        let initial = limit * 0.58
        depth = (0...n).map { i in
            initial * (1 + 0.23 * sin(CGFloat(i)*0.61 + frame.midX) + 0.10 * cos(CGFloat(i)*1.48))
        }
    }

    func height(_ i: Int) -> CGFloat { depth[i] * contour[i] }

    mutating func land(_ point: CGPoint, from oldY: CGFloat) -> Landing {
        guard point.x >= edge.minX, point.x <= edge.maxX, oldY <= edge.minY + 5,
              point.y >= oldY else { return .miss }
        let i = Int(((point.x - edge.minX) / step).rounded())
        guard oldY <= base[i], point.y >= base[i] - height(i) else { return .miss }

        // Roll downhill until supported. A full patch sheds its outer lip.
        var j = i
        let last = depth.count - 1
        for _ in 0..<6 {
            let left = max(0, j-1), right = min(last, j+1)
            let low = base[left] - height(left) > base[right] - height(right) ? left : right
            guard base[low] - height(low) - base[j] + height(j) > step * 0.48 else { break }
            j = low
        }
        if kind != .floor && (depth[j] >= limit || j == 0 || j == last) {
            // Only loosen the patch under the moving grain. The grain itself
            // follows the contour before dropping over the lip.
            depth[j] *= 0.82
            return .spill(CGPoint(x: edge.minX + CGFloat(j) * step, y: base[j] - height(j)))
        }
        for k in max(0,j-2)...min(last,j+2) {
            if depth[k] < limit { depth[k] = min(limit, depth[k] + CGFloat(3 - abs(k-j)) * 0.56) }
        }
        return .settled
    }

    // Lift only a thin surface layer. The packed base stays available for a press.
    mutating func brush(from start: CGPoint, to end: CGPoint, budget: Int) -> [CGPoint] {
        let dx = end.x - start.x, dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.2, budget > 0, length < 200,
              min(start.y, end.y) <= edge.minY + 6, max(start.y, end.y) >= edge.minY - limit - 8,
              min(start.x, end.x) < edge.maxX + 12, max(start.x, end.x) > edge.minX - 12 else { return [] }
        var powder: [CGPoint] = []
        for i in depth.indices {
            let x = edge.minX + CGFloat(i) * step
            let t = min(1, max(0, ((x-start.x)*dx + (base[i]-height(i)/2-start.y)*dy)/(length*length)))
            let y = start.y + dy*t
            let distance = abs(x - start.x - dx*t)
            guard distance < 12, y >= base[i]-height(i)-7, y <= edge.minY+5,
                  depth[i] > limit * 0.24 else { continue }
            let lifted = min(depth[i] - limit*0.24, min(2.2, length*0.23) * (1-distance/12))
            guard lifted > 0.08 else { continue }
            powder.append(CGPoint(x: x, y: base[i]-height(i)))
            depth[i] -= lifted
            if powder.count >= budget { break }
        }
        return powder
    }
}

struct WinterSnow: NSViewRepresentable {
    static func surfaces(_ anchors: SnowEdges.Value, in proxy: GeometryProxy, search: CGRect?) -> [String: CGRect] {
        var edges = anchors.mapValues { proxy[$0].insetBy(dx: 7, dy: 0) }
        guard let search else { return edges }
        edges["search"] = search
        edges["floor"] = CGRect(x: 0, y: proxy.size.height, width: proxy.size.width, height: 1)
        return edges
    }

    let edges: [String: CGRect]
    let enabled: Bool
    let animated: Bool
    func makeNSView(context: Context) -> SnowView {
        let view = SnowView()
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: SnowView, context: Context) {
        view.acceptsInput = context.environment.isEnabled
        view.configure(edges, animated, enabled: enabled)
    }
}

final class SnowView: NSView {
    private struct Flake {
        var point: CGPoint
        var speed: CGFloat
        var radius: CGFloat
        var wind: CGFloat = 0
        var life: CGFloat = 1
        var source: String?
        var sliding = false
        var phase = CGFloat.random(in: 0...6.28)
    }
    private var banks = [String: SnowBank]()
    private var flakes = [Flake]()
    private var particles = [CALayer]()
    private var surfaces = [String: CAShapeLayer]()
    private var dirty = Set<String>()
    private var keys = [String]()
    private var contacts: [(String, CGRect, CGFloat)] = []
    private let ice = NSColor(srgbRed: 0.39, green: 0.68, blue: 0.91, alpha: 0.55).cgColor
    private var timer: Timer?
    private var animated = false
    private var enabled: Bool?
    private var cleanup: Task<Void, Never>?
    private var pointer: CGPoint?
    var acceptsInput = true {
        didSet {
            if !acceptsInput && play.held { play.release(time: .infinity) }
        }
    }
    private var play = SnowPlay()
    private var toys: [(part: Int, facing: Int, art: CALayer)] = []
    private let visitor = WinterVisitor()
    private var visitIn = Double.random(in: 12...28)
    private var garlandHits = 0
    private var monitor: Any?
    private var lastFrame: CFTimeInterval = 0
    private var drift: CGFloat = 0
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(_ edges: [String: CGRect], _ animate: Bool, enabled: Bool) {
        let changed = self.enabled != enabled
        let entering = self.enabled == false && enabled && animate
        guard changed || animate != animated || (enabled && edges != banks.mapValues({ $0.edge })) else { return }
        self.enabled = enabled
        cleanup?.cancel()
        cleanup = nil
        if !enabled {
            animated = animate
            updateTimer()
            visitor.clear()
            if animate && changed && !banks.isEmpty {
                sweepAway()
                cleanup = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(560)) } catch { return }
                    self?.clearSnow()
                }
            } else {
                clearSnow()
            }
            return
        }
        if entering && !banks.isEmpty { clearSnow() }
        if changed || !animate {
            for item in snowLayers { item.removeAnimation(forKey: "winter") }
        }
        let resizing = banks["floor"]?.edge != edges["floor"]
        if resizing || !animate { visitor.clear() }
        if edges["floor"] == nil && edges["search"] == nil { play = SnowPlay(); garlandHits = 0 }
        banks = banks.filter { edges[$0.key] == $0.value.edge }
        for key in Array(surfaces.keys) where banks[key] == nil {
            surfaces.removeValue(forKey: key)?.removeFromSuperlayer()
        }
        for (key, frame) in edges where frame.width > 8 && banks[key] == nil {
            let kind: SnowBank.Kind
            switch key {
            case "search": kind = .search
            case "floor": kind = .floor
            default: kind = .toolbar
            }
            banks[key] = SnowBank(frame, kind: kind)
        }
        if resizing, let floor = banks["floor"] { play.resize(to: floor) }
        keys = Array(banks.keys)
        contacts = banks.map { ($0.key, $0.value.edge, $0.value.limit) }.sorted { $0.1.minY < $1.1.minY }
        dirty = Set(keys)
        animated = animate
        updateTimer()
        if entering { fillSky() }
        render()
        if entering { fallIn() }
    }

    private var snowLayers: [CALayer] {
        particles + Array(surfaces.values) + toys.map { $0.art }
    }

    private func clearSnow() {
        for item in snowLayers { item.removeFromSuperlayer() }
        particles.removeAll()
        flakes.removeAll()
        toys.removeAll()
        surfaces.removeAll()
        banks.removeAll()
        contacts.removeAll()
        keys.removeAll()
        dirty.removeAll()
        play = SnowPlay()
        garlandHits = 0
    }

    // Core Animation keeps running while Settings owns keyboard focus and physics is paused.
    private func fallIn() {
        for dot in particles {
            let depth = dot.position.y / max(1, bounds.height)
            let fall = CABasicAnimation(keyPath: "position.y")
            fall.isAdditive = true
            fall.fromValue = -dot.position.y - 6
            fall.toValue = 0
            fall.duration = 0.45 + 0.85 * depth + Double.random(in: 0...0.22)
            fall.timingFunction = CAMediaTimingFunction(controlPoints: 0.24, 0.5, 0.36, 1)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = dot.opacity
            fade.duration = 0.32
            let group = CAAnimationGroup()
            group.animations = [fall, fade]
            group.duration = fall.duration
            dot.add(group, forKey: "winter")
        }
        for (key, surface) in surfaces {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.beginTime = CACurrentMediaTime() + (key == "floor" ? 0.66 : key == "search" ? 0.3 : 0)
            fade.fillMode = .backwards
            fade.duration = 0.45
            surface.add(fade, forKey: "winter")
        }
    }

    private func sweepAway() {
        // Lift a little powder from the ledges before the packed snow fades.
        for bank in banks.values {
            for i in stride(from: 0, to: bank.depth.count, by: 6) where bank.height(i) > 1 && flakes.count < 240 {
                let point = CGPoint(x: bank.edge.minX + CGFloat(i) * bank.step, y: bank.base[i] - bank.height(i))
                flakes.append(Flake(point: point, speed: 0, radius: .random(in: 1...2.6), source: "powder"))
            }
        }
        render()
        for item in snowLayers {
            let visible = item.presentation() ?? item
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = visible.opacity
            fade.toValue = 0
            fade.duration = 0.22
            fade.fillMode = .forwards
            let group = CAAnimationGroup()
            group.animations = [fade]
            group.duration = 0.22
            if !(item is CAShapeLayer) {
                let start = visible.position
                let side: CGFloat = start.x < bounds.midX ? -1 : 1
                let end = CGPoint(x: side < 0 ? -50 : bounds.width + 50, y: start.y + .random(in: -90...75))
                let path = CGMutablePath()
                path.move(to: start)
                path.addQuadCurve(to: end, control: CGPoint(x: start.x + side * 55, y: start.y - .random(in: 22...150)))
                let gust = CAKeyframeAnimation(keyPath: "position")
                gust.path = path
                gust.duration = .random(in: 0.36...0.52)
                gust.timingFunction = CAMediaTimingFunction(controlPoints: 0.26, 0, 0.55, 1)
                fade.beginTime = gust.duration - fade.duration
                group.animations = [gust, fade]
                group.duration = gust.duration
            }
            group.isRemovedOnCompletion = false
            group.fillMode = .forwards
            item.add(group, forKey: "winter")
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            center.removeObserver(self, name: name, object: nil)
            if let window { center.addObserver(self, selector: #selector(updateTimer), name: name, object: window) }
        }
        dirty = Set(keys)
        render()
        updateTimer()
    }

    private func handleSnow(_ event: NSEvent) -> NSEvent? {
        guard acceptsInput, event.window === window, window?.isKeyWindow == true, banks["floor"] != nil else { return event }
        let point = convert(event.locationInWindow, from: nil)
        if event.type == .leftMouseDown {
            guard event.modifierFlags.intersection([.control, .command, .option]).isEmpty,
                  bounds.contains(point), !isHiddenOrHasHiddenAncestor,
                  play.begin(point, time: event.timestamp, onSnow: banks.values.contains { $0.containsSnow(point) })
            else { return event }
        }
        guard play.held else { return event }
        dirty.formUnion(play.drag(point, time: event.timestamp, banks: &banks))
        if event.type == .leftMouseUp { play.release(time: event.timestamp) }
        pointer = point
        render()
        return nil
    }

    @objc private func updateTimer() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard enabled == true, animated, let window, window.isKeyWindow, window.occlusionState.contains(.visible) else {
            timer?.invalidate()
            timer = nil
            if play.held { play.release(time: .infinity) }
            pointer = nil
            if !animated {
                flakes.removeAll()
                render()
            }
            return
        }
        if banks["floor"] != nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.handleSnow(event)
            }
        }
        let interval: TimeInterval = banks["floor"] == nil ? 1/30 : 1/60
        if timer?.timeInterval == interval { return }
        timer?.invalidate()
        lastFrame = CACurrentMediaTime()
        let clock = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.tick()
            }
        }
        clock.tolerance = 0.001
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
    }

    private func fillSky() {
        let initial = flakes.isEmpty
        let count = min(135, Int(bounds.width * bounds.height / 7600))
        if flakes.count > count + 12 && !flakes.contains(where: { $0.source != nil }) {
            flakes.removeFirst(flakes.count - count)
        }
        while flakes.count < count {
            let size = CGFloat.random(in: 0.9...3.1)
            flakes.append(Flake(point: CGPoint(x: CGFloat.random(in: 0...bounds.width),
                                              y: initial ? CGFloat.random(in: 0...bounds.height) : 0),
                                speed: 0.55 + size * 0.46, radius: size))
        }
    }

    private func tick() {
        guard let window, window.isKeyWindow, window.occlusionState.contains(.visible),
              bounds.width > 0, bounds.height > 0 else { return }
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0, now - lastFrame))
        lastFrame = now
        let scale = dt * 30
        drift += dt
        if banks["floor"] != nil, let layer {
            visitIn -= dt
            if visitIn <= 0 && play.ball == nil && !inLiveResize {
                let fromLeft = !play.stacks.contains { $0[0].point.x < bounds.midX }
                visitor.show(in: layer, size: bounds.size, fromLeft: fromLeft)
                visitIn = .random(in: 65...145)
            }
        }
        let strike: (CGPoint, CGPoint, CGFloat) -> CGPoint? = { [self] start, end, radius in
            guard let hit = WinterGarland.GarlandView.strike(in: window, from: convert(start, to: nil),
                                                             to: convert(end, to: nil), radius: radius) else { return nil }
            return convert(hit, from: nil)
        }
        if let floor = banks["floor"], let hit = play.advance(dt, size: bounds.size, floor: floor, search: banks["search"], strike: strike) {
            if hit.kind == .light {
                garlandHits += 1
                if garlandHits == 3 {
                    visitIn = 1.2
                    garlandHits = 0
                }
            }
            if let key = hit.bank {
                banks[key]?.compress(hit)
                dirty.insert(key)
            }
            for i in 0..<hit.count where flakes.count < 210 {
                let grain = CGFloat.random(in: 0...1)
                let angle = (CGFloat(i) + .random(in: 0...1)) / CGFloat(hit.count)
                let v = hit.fragment(fraction: angle, grain: grain)
                let r = 0.8 + grain * grain * (hit.kind == .soft ? 1.6 : 4.1)
                let origin = CGPoint(x: hit.point.x + hit.normal.x * (r + 1),
                                     y: hit.point.y + hit.normal.y * (r + 1))
                flakes.append(Flake(point: origin, speed: v.y, radius: r, wind: v.x, source: "burst"))
            }
        }
        let mouse = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !play.held, mouse != pointer, let previous = pointer {
            let gust = min(3, max(-3, (mouse.x-previous.x) / max(1, dt*220)))
            for key in keys {
                let powder = banks[key]?.brush(from: previous, to: mouse, budget: min(7, 182-flakes.count)) ?? []
                if !powder.isEmpty { dirty.insert(key) }
                for p in powder {
                    flakes.append(Flake(point: p, speed: .random(in: -3.8 ... -1.4),
                                        radius: .random(in: 0.9...2.5), wind: gust + .random(in: -2.4...2.4),
                                        source: "powder"))
                }
            }
        }
        pointer = mouse
        fillSky()
        for i in flakes.indices {
            var f = flakes[i]
            let oldY = f.point.y
            if f.sliding, let key = f.source, let bank = banks[key] {
                let direction: CGFloat = f.wind < 0 ? -1 : 1
                f.wind = direction * min(4.5, abs(f.wind) + scale * 0.26)
                f.point.x += f.wind * scale
                f.point.y = bank.surface(at: f.point.x) - f.radius * 0.45
                if f.point.x > bank.edge.minX && f.point.x < bank.edge.maxX {
                    flakes[i] = f
                    continue
                }
                f.sliding = false
                f.speed = abs(f.wind) * 0.62
                f.wind *= 0.55
            }
            if f.source == "burst" {
                // Fine powder slows quickly. Larger crumbs keep their momentum.
                let drag = exp(-dt * (1.2 + 3 / f.radius))
                f.speed = f.speed * drag + (0.33 + 0.12 * f.radius) * scale
                f.wind *= drag
            } else if f.source != nil {
                f.speed = min(7, f.speed + 0.21 * scale)
                f.wind *= pow(0.976, scale)
            } else {
                let dx = f.point.x - mouse.x
                let distance = hypot(dx, f.point.y - mouse.y)
                let target = (dx < 0 ? -5.0 : 5.0) * max(0, 1 - distance / 72)
                f.wind += (target - f.wind) * (1 - exp(-dt * 4))
            }
            let sway = sin(drift * (0.65 + f.radius * 0.27) + f.phase)
            let breeze = sin(drift * 0.52 + oldY / 200) * 0.36
            f.point.x += (f.wind + sway * 0.48 + breeze) * scale
            f.point.y += (f.speed + 0.12 * cos(drift * 1.3 + f.phase)) * scale
            collision: for (key, edge, maximum) in contacts {
                guard oldY <= edge.minY + 5, f.point.y >= edge.minY - maximum, key != f.source,
                      f.point.x >= edge.minX, f.point.x <= edge.maxX,
                      let landing = banks[key]?.land(f.point, from: oldY) else { continue }
                switch landing {
                case .miss: continue
                case .settled:
                    f.life = 0
                case .spill(let p):
                    f.point = p
                    f.source = key
                    f.sliding = true
                    f.wind = p.x < edge.midX ? -0.75 : 0.75
                    f.speed = 0.6
                    f.radius = min(4, f.radius + 1)
                }
                dirty.insert(key)
                break collision
            }
            if f.point.y >= bounds.height || f.point.x < 0 || f.point.x >= bounds.width { f.life = 0 }
            if f.life == 0 && f.source == nil {
                f.point = CGPoint(x: CGFloat.random(in: 0...bounds.width), y: 0)
                f.life = 1
            }
            flakes[i] = f
        }
        flakes.removeAll { $0.life <= 0 }
        render()
    }

    // Only move the existing flake layers. Rebuild a bank path on contact.
    private func render() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for key in dirty {
            guard let bank = banks[key] else { continue }
            let shape = surfaces[key] ?? CAShapeLayer()
            if shape.superlayer == nil {
                surfaces[key] = shape
                shape.fillColor = NSColor.white.cgColor
                shape.shadowColor = ice
                shape.shadowOpacity = 0.55
                shape.shadowRadius = 1.5
                shape.shadowOffset = CGSize(width: 0, height: 1)
                layer.addSublayer(shape)
            }
            // Both curves meet on the rounded support. No straight closing
            // line remains when a patch is brushed away.
            let c = CGMutablePath()
            let last = bank.depth.count - 1
            func trace(top: Bool) {
                var previous = CGPoint.zero
                for index in 0...last {
                    let i = top ? index : last-index
                    let h = bank.height(i)
                    let cap = bank.kind != .floor && (i == 0 || i == last)
                    let y = bank.base[i] + (cap ? 0 : (top ? -h : min(2.5, h * 0.28)))
                    let p = CGPoint(x: bank.edge.minX + CGFloat(i) * bank.step, y: y)
                    if index == 0 {
                        if top { c.move(to: p) } else { c.addLine(to: p) }
                    } else {
                        let mid = CGPoint(x: (previous.x+p.x)/2, y: (previous.y+p.y)/2)
                        c.addQuadCurve(to: mid, control: previous)
                    }
                    previous = p
                }
                c.addLine(to: previous)
            }
            trace(top: true)
            trace(top: false)
            c.closeSubpath()
            shape.frame = bounds
            if animated, let old = shape.path, !inLiveResize, bank.kind != .floor {
                let settle = CABasicAnimation(keyPath: "path")
                settle.fromValue = shape.presentation()?.path ?? old
                settle.toValue = c
                settle.duration = 0.16
                settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
                shape.add(settle, forKey: "settle")
            }
            shape.path = c
            shape.shadowPath = c
        }
        dirty.removeAll(keepingCapacity: true)
        while particles.count > flakes.count { particles.removeLast().removeFromSuperlayer() }
        while particles.count < flakes.count {
            let dot = CALayer()
            dot.backgroundColor = NSColor.white.cgColor
            dot.borderColor = ice
            dot.borderWidth = 0.6
            layer.addSublayer(dot)
            particles.append(dot)
        }
        if !play.stacks.isEmpty || play.ball != nil || !toys.isEmpty {
            var balls = play.stacks.flatMap { $0 }
            if let ball = play.ball { balls.append(ball) }
            while toys.count > balls.count { toys.removeLast().art.removeFromSuperlayer() }
            for (i, b) in balls.enumerated() {
                if i == toys.count || toys[i].part != b.part || toys[i].facing != b.facing {
                    if i < toys.count { toys.remove(at: i).art.removeFromSuperlayer() }
                    let art = SnowballArt.make(part: b.part, facing: b.facing)
                    art.zPosition = CGFloat(i + 1)
                    layer.addSublayer(art)
                    toys.insert((b.part, b.facing, art), at: i)
                }
                let art = toys[i].art
                art.position = b.point
                art.setAffineTransform(CGAffineTransform(rotationAngle: b.angle).scaledBy(x: b.radius/50, y: b.radius/50))
            }
        }
        let search = banks["search"]?.edge
        for (dot, f) in zip(particles, flakes) {
            dot.position = f.point
            dot.isHidden = search?.contains(f.point) == true
            if dot.cornerRadius != f.radius {
                dot.bounds = CGRect(x: 0, y: 0, width: f.radius * 2, height: f.radius * 2)
                dot.cornerRadius = f.radius
                dot.opacity = Float(min(1, f.radius / 2.6))
            }
        }
    }
}
