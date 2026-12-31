#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import SwiftUI

/// Track fingers only. The system momentum tail must never skip a second song.
struct IslandSwipe {
    private var x: CGFloat = 0
    private var y: CGFloat = 0
    private var lastTime: TimeInterval?
    private var velocity: CGFloat = 0
    private var vertical = false
    private(set) var horizontal = false

    // Rubber-band the artwork inside its original frame.
    var progress: CGFloat { x / (84 + 2 * abs(x)) }

    mutating func move(dx: CGFloat, dy: CGFloat, time: TimeInterval) {
        guard !vertical else { return }
        if let lastTime, time > lastTime {
            let elapsed = time - lastTime
            let sample = dx / max(1.0 / 120, elapsed)
            velocity = elapsed > 0.09 ? 0 : 0.35 * velocity + 0.65 * sample
        }
        lastTime = time
        x += dx
        y += dy
        guard !horizontal, max(abs(x), abs(y)) >= 6 else { return }
        horizontal = abs(x) > abs(y) * 1.4
        vertical = !horizontal
    }

    func release(at time: TimeInterval) -> (step: Int, speed: CGFloat) {
        guard horizontal, let lastTime else { return (0, 0) }
        let v = time - lastTime < 0.09 ? min(1200, max(-1200, velocity)) : 0
        let projected = x + v * 0.055
        guard abs(x) >= 14, abs(projected) >= 32, projected * x > 0 else { return (0, 0) }
        return (x < 0 ? 1 : -1, abs(v))
    }
}

struct IslandSwipeMonitor: NSViewRepresentable {
    let drag: (CGFloat) -> Void
    let release: (Int, CGFloat) -> Void

    func makeNSView(context: Context) -> Receiver { Receiver() }
    func updateNSView(_ view: Receiver, context: Context) {
        view.drag = drag
        view.release = release
    }
    static func dismantleNSView(_ view: Receiver, coordinator: ()) { view.stop() }

    final class Receiver: NSView {
        var drag: ((CGFloat) -> Void)?
        var release: ((Int, CGFloat) -> Void)?
        private var ended = false
        private var monitor: Any?
        private var gesture = IslandSwipe()
        private var startedInside = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) else { return event }
                let handled = self.handle(at: event.locationInWindow, phase: event.phase,
                                          momentum: event.momentumPhase,
                                          dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, time: event.timestamp)
                return handled ? nil : event
            }
        }

        func handle(at location: CGPoint, phase: NSEvent.Phase, momentum: NSEvent.Phase,
                    dx: CGFloat, dy: CGFloat, time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            if phase.contains(.began) {
                if startedInside && !ended && gesture.horizontal { release?(0, 0) }
                ended = false
                gesture = IslandSwipe()
                startedInside = visibleRect.contains(convert(location, from: nil))
            }
            guard startedInside, !phase.isEmpty || !momentum.isEmpty else { return false }
            guard !ended else { return gesture.horizontal }
            if phase.contains(.cancelled) || phase.contains(.ended) || !momentum.isEmpty {
                ended = true
                if gesture.horizontal {
                    let result = gesture.release(at: time)
                    if phase.contains(.cancelled) { release?(0, 0) }
                    else { release?(result.step, result.speed) }
                }
            } else if !phase.intersection([.began, .changed]).isEmpty {
                gesture.move(dx: dx, dy: dy, time: time)
                if gesture.horizontal { drag?(gesture.progress) }
            }
            return gesture.horizontal
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            startedInside = false
        }
    }
}
#endif
