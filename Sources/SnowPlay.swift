import Foundation

extension SnowBank {
    func surface(at x: CGFloat) -> CGFloat {
        let position = min(CGFloat(depth.count-1), max(0, (x-edge.minX)/step))
        let i = Int(position), next = min(depth.count-1, i+1)
        let a = base[i] - height(i)
        return a + (base[next] - height(next) - a) * (position - CGFloat(i))
    }

    mutating func compress(_ hit: SnowPlay.Impact) {
        let width = max(9, hit.radius * 1.2)
        let compression = hit.kind == .soft ? 0.32 : 0.85
        var displaced: CGFloat = 0
        var rim: [(Int, CGFloat)] = []
        for i in depth.indices {
            let d = abs(edge.minX + CGFloat(i) * step - hit.point.x) / width
            if d < 1 {
                let amount = height(i) * compression * hit.energy * (1 - d*d)
                depth[i] -= amount / contour[i]
                displaced += amount
            } else if d < 2 {
                rim.append((i, sin(.pi * (d - 1))))
            }
        }
        let total = max(1, rim.reduce(0) { $0 + $1.1 })
        for (i, weight) in rim {
            depth[i] = min(limit, depth[i] + displaced * 0.55 * weight / (total * contour[i]))
        }
    }

    func containsSnow(_ point: CGPoint) -> Bool {
        guard kind != .toolbar, point.x >= edge.minX, point.x <= edge.maxX,
              point.y <= edge.minY, point.y >= surface(at: point.x) - 2 else { return false }
        return edge.minY - surface(at: point.x) > 0.5
    }

    // Sample the swept segment so a quick drag collects the same strip as a slow one.
    mutating func scoop(from start: CGPoint, to end: CGPoint, capacity: CGFloat) -> CGFloat {
        let dx = end.x - start.x, dy = end.y - start.y
        let length2 = max(1, dx*dx + dy*dy)
        var area: CGFloat = 0
        for i in depth.indices {
            let x = edge.minX + CGFloat(i) * step
            let y = edge.minY - height(i) / 2
            let t = min(1, max(0, ((x-start.x)*dx + (y-start.y)*dy) / length2))
            let distance = hypot(x-start.x-t*dx, y-start.y-t*dy)
            let amount = min(capacity-area, height(i) * step * 0.64 * max(0, 1-distance/28))
            if amount > 0 {
                depth[i] -= amount / (step * contour[i])
                area += amount
            }
        }
        return area
    }
}

struct SnowPlay {
    struct Impact {
        enum Kind { case wall, floor, search, soft, light }
        let kind: Kind
        let point: CGPoint
        let radius: CGFloat
        let velocity: CGPoint
        let normal: CGPoint

        var bank: String? {
            switch kind {
            case .floor, .soft: return "floor"
            case .search: return "search"
            default: return nil
            }
        }
        var energy: CGFloat {
            min(1, (0.25 + radius / 48) * hypot(velocity.x, velocity.y) / 950)
        }
        var count: Int {
            if kind == .soft { return Int(energy * 24) }
            return min(54, Int(radius + 14 + energy * 22))
        }

        // Resolve the incoming velocity along the surface and its inward normal.
        func fragment(fraction: CGFloat, grain: CGFloat) -> CGPoint {
            let angle = (fraction - 0.5) * 2.72
            let speed = (kind == .soft ? 2.0 : 3.6) * (0.65 + 1.7 * energy) * (1.25 - grain * 0.63)
            if kind == .light {
                return CGPoint(x: cos(fraction * 2 * .pi) * speed, y: sin(fraction * 2 * .pi) * speed - 2)
            }
            let tangent = velocity.y * normal.x - velocity.x * normal.y
            let spread = speed * sin(angle) + tangent * 0.004
            let rebound = speed * cos(angle)
            return CGPoint(x: normal.x * rebound - normal.y * spread,
                           y: normal.y * rebound + normal.x * spread)
        }
    }

    struct Ball {
        var point: CGPoint
        var radius: CGFloat
        var angle: CGFloat = 0
        var part = 0
        var facing = 0
        var fraction: CGFloat = 0
    }

    private(set) var ball: Ball?
    private(set) var stacks: [[Ball]] = []
    private(set) var held = false
    private var last = CGPoint.zero
    private var lastTime: TimeInterval = 0
    private var velocity = CGPoint.zero
    private var thrown = false
    private var rolling = false
    private var lastMotion: TimeInterval = 0

    mutating func begin(_ p: CGPoint, time: TimeInterval, onSnow: Bool) -> Bool {
        guard ball == nil else { return false }
        if let i = stacks.lastIndex(where: { stack in
            guard let top = stack.last else { return false }
            return hypot(top.point.x-p.x, top.point.y-p.y) <= top.radius + 3
        }) {
            ball = stacks[i].removeLast()
            ball?.part = 0
            ball?.facing = 0
            if stacks[i].isEmpty { stacks.remove(at: i) }
        } else if onSnow {
            ball = Ball(point: p, radius: 5)
        } else { return false }
        held = true
        thrown = false
        last = p
        lastTime = time
        lastMotion = time
        velocity = .zero
        return true
    }

    mutating func drag(_ p: CGPoint, time: TimeInterval, banks: inout [String: SnowBank]) -> Set<String> {
        guard held, var b = ball else { return [] }
        let dx = p.x-last.x, dy = p.y-last.y
        let dt = max(0.002, time-lastTime)
        if hypot(dx, dy) > 0.1 {
            let weight = 1 - exp(-dt / 0.042)
            velocity.x += (dx/dt - velocity.x) * weight
            velocity.y += (dy/dt - velocity.y) * weight
            lastMotion = time
        }
        var changed = Set<String>()
        if hypot(dx, dy) > 0.1 || b.radius == 5 {
            for key in Array(banks.keys) {
                guard let bank = banks[key], bank.kind != .toolbar,
                      min(last.y,p.y) < bank.edge.minY + 28,
                      max(last.y,p.y) > bank.edge.minY - bank.limit - 28 else { continue }
                let area = banks[key]?.scoop(from: last, to: p, capacity: .pi * (36*36 - b.radius*b.radius)) ?? 0
                if area > 0 {
                    b.radius = min(36, sqrt(b.radius*b.radius + area / .pi))
                    changed.insert(key)
                }
            }
        }
        b.angle += dx / b.radius
        b.point = p
        if let floor = banks["floor"] {
            rolling = p.y >= min(floor.surface(at: p.x) - 6, floor.edge.minY - 24) && p.y <= floor.edge.minY
            if rolling { b.radius = max(15, b.radius) }
            b.point.y = min(p.y, floor.surface(at: p.x) - b.radius * 0.78)
        }
        ball = b
        last = p
        lastTime = time
        return changed
    }

    mutating func release(time: TimeInterval) {
        guard held else { return }
        held = false
        let speed = hypot(velocity.x, velocity.y)
        thrown = time-lastMotion < 0.095 && speed > 300 && (!rolling || abs(velocity.y) > abs(velocity.x))
        let scale = thrown ? min(1.28, 2400 / speed) : 0
        velocity.x *= scale
        velocity.y *= scale
    }

    // Reposition a stack as a unit so repeated live resize events keep its pose.
    mutating func resize(to floor: SnowBank) {
        for i in stacks.indices {
            let base = stacks[i][0]
            let width = floor.edge.width
            let x = min(width-base.radius, max(base.radius, width * base.fraction))
            let y = floor.surface(at: x) - base.radius * 0.78
            for j in stacks[i].indices {
                stacks[i][j].point.x += x - base.point.x
                stacks[i][j].point.y += y - base.point.y
            }
        }
    }

    // Gentle drops keep the ball intact. A long fall breaks it even without a flick.
    mutating func advance(_ dt: CGFloat, size: CGSize, floor: SnowBank, search: SnowBank? = nil,
                          strike: (CGPoint, CGPoint, CGFloat) -> CGPoint? = { _, _, _ in nil }) -> Impact? {
        for i in stacks.indices {
            let base = stacks[i][0]
            let target = floor.surface(at: base.point.x) - base.radius * 0.78
            let shift = (target - base.point.y) * min(1, dt * 7)
            if abs(shift) > 0.01 {
                for j in stacks[i].indices { stacks[i][j].point.y += shift }
            }
        }
        guard var b = ball, !held else { return nil }
        let r = b.radius
        let previous = b.point
        velocity.y += 1250 * dt
        b.point.x += velocity.x * dt
        b.point.y += velocity.y * dt
        b.angle += velocity.x * dt / r
        if thrown, let impact = strike(previous, b.point, r) {
            ball = nil
            return Impact(kind: .light, point: impact, radius: r, velocity: velocity, normal: .zero)
        }
        ball = b
        let up = CGPoint(x: 0, y: -1)
        if let search, velocity.y > 0, previous.y + r <= search.edge.minY,
           b.point.y + r >= search.edge.minY - search.limit {
            let travel = b.point.y - previous.y
            let t = min(1, max(0, (search.surface(at: b.point.x) - previous.y - r) / max(0.001, travel)))
            let x = previous.x + (b.point.x - previous.x) * t
            if x >= search.edge.minX, x <= search.edge.maxX, b.point.y + r >= search.surface(at: x) {
                ball = nil
                return Impact(kind: .search, point: CGPoint(x: x, y: search.surface(at: x)),
                              radius: r, velocity: velocity, normal: up)
            }
        }
        let bottom = floor.surface(at: b.point.x)
        if !thrown {
            b.point.x = min(size.width-r, max(r, b.point.x))
            if let i = stacks.firstIndex(where: { stack in
                guard let top = stack.last, stack.count < 3 else { return false }
                return abs(top.point.x-b.point.x) < top.radius + r + 8
            }), let top = stacks[i].last {
                let radius = top.radius * 0.78
                let center = top.point.y - (top.radius + radius) * 0.86
                if b.point.y >= center {
                    let offset = (b.point.x - top.point.x) / top.radius
                    let lean = min(1, max(-1, offset))
                    let part = stacks[i].count
                    let facing = abs(offset) > 0.16 ? (offset < 0 ? -1 : 1) : top.facing
                    let x = top.point.x + radius * lean * 0.32
                    let angle = lean * 0.21 + CGFloat(facing) * (part == 2 ? 0.10 : 0.04)
                    stacks[i].append(Ball(point: CGPoint(x: x, y: center), radius: radius,
                                          angle: angle, part: part, facing: facing))
                    ball = nil
                }
                return nil
            }
            if b.point.y + r >= bottom && velocity.y < 850 {
                let radius = max(15, r)
                let x = max(radius, min(size.width-radius, b.point.x))
                if stacks.count < 8 && !stacks.contains(where: { abs(($0.first?.point.x ?? 0)-x) < radius + ($0.first?.radius ?? 0) }) {
                    let facing = Int.random(in: -1...1)
                    stacks.append([Ball(point: CGPoint(x: x, y: bottom - radius * 0.78), radius: radius,
                                        facing: facing, fraction: x / size.width)])
                    ball = nil
                    guard velocity.y > 110 else { return nil }
                    return Impact(kind: .soft, point: CGPoint(x: x, y: bottom), radius: radius,
                                  velocity: velocity, normal: up)
                }
            }
        }
        guard b.point.x <= r || b.point.x >= size.width-r || b.point.y <= r || (velocity.y >= 0 && b.point.y >= bottom-r) else { return nil }
        ball = nil
        if velocity.y >= 0 && b.point.y >= bottom-r {
            return Impact(kind: .floor, point: CGPoint(x: min(size.width, max(0, b.point.x)), y: bottom),
                          radius: r, velocity: velocity, normal: up)
        }
        let normal: CGPoint
        if b.point.y <= r {
            normal = CGPoint(x: 0, y: 1)
            b.point.y = 0
        } else {
            normal = CGPoint(x: b.point.x <= r ? 1 : -1, y: 0)
            b.point.x = b.point.x <= r ? 0 : size.width
        }
        return Impact(kind: .wall, point: b.point, radius: r, velocity: velocity, normal: normal)
    }
}
