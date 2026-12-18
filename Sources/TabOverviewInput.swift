#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
import AppKit
import SwiftUI
import WebKit

struct TabOverviewPinch {
    enum Direction {
        case opening, closing

        func accepts(_ delta: CGFloat) -> Bool {
            delta.isFinite && (self == .opening ? delta < 0 : delta > 0)
        }
    }

    private static let fullDistance: CGFloat = 0.46
    private static let commitDistance: CGFloat = 0.20

    let direction: Direction
    private(set) var travelled: CGFloat = 0
    private(set) var started = false

    init(direction: Direction = .opening) { self.direction = direction }

    mutating func update(_ delta: CGFloat) -> CGFloat? {
        guard delta.isFinite, started || direction.accepts(delta) else { return nil }
        started = true
        let step = direction == .opening ? -delta : delta
        travelled = min(Self.fullDistance, max(0, travelled + step))
        return min(1, travelled / Self.fullDistance)
    }

    mutating func finish(cancelled: Bool) -> Bool {
        let commits = started && !cancelled && travelled >= Self.commitDistance
        self = Self(direction: direction)
        return commits
    }
}

enum TabOverviewFramePacing {
    static func interval(screenHz: Int?) -> TimeInterval {
        1 / Double(min(120, max(30, screenHz ?? 60)))
    }
}

/// Local to the owning aer. window. No event tap, device setting or system gesture.
@MainActor struct TabOverviewInput: NSViewRepresentable {
    var direction: (CGPoint, NSEvent.ModifierFlags) -> TabOverviewPinch.Direction?
    var progress: (TabOverviewPinch.Direction, CGFloat, CGPoint) -> Void
    var finish: (TabOverviewPinch.Direction, Bool) -> Void
    var escape: () -> Bool

    struct PointerTarget {
        let id: String
        let slots: [CGRect]
    }
    var pointerTarget: (CGPoint) -> PointerTarget?
    var pointerDrag: (PointerTarget, CGSize) -> Void
    var pointerRelease: (PointerTarget, CGSize, Bool) -> Void
    var pointerCancel: () -> Void

    func makeNSView(context: Context) -> Receiver { Receiver() }

    func updateNSView(_ view: Receiver, context: Context) {
        view.input = self
    }

    static func dismantleNSView(_ view: Receiver, coordinator: ()) { view.stop() }

    @MainActor final class Receiver: NSView {
        var input: TabOverviewInput?
        private var monitor: Any?
        private struct Press {
            let target: PointerTarget
            let origin: CGPoint
            var dragged = false
        }
        private var press: Press?
        private var pinch: TabOverviewPinch?
        private var passesThrough = false
        private var phaseLessEnd: DispatchWorkItem?
        private var hasNativeBoundary = false
        private var pendingMotion: (TabOverviewPinch.Direction, CGFloat, CGPoint)?
        private var frameWork: DispatchWorkItem?
        private var lastMotionAt: TimeInterval?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .beginGesture, .endGesture, .keyDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            phaseLessEnd?.cancel()
            phaseLessEnd = nil
            pinch = nil
            passesThrough = false
            hasNativeBoundary = false
            discardMotion()
            press = nil
        }

        private func discardMotion() {
            frameWork?.cancel()
            frameWork = nil
            pendingMotion = nil
            lastMotionAt = nil
        }

        private func flushMotion() {
            frameWork?.cancel()
            frameWork = nil
            guard let sample = pendingMotion else { return }
            pendingMotion = nil
            lastMotionAt = ProcessInfo.processInfo.systemUptime
            input?.progress(sample.0, sample.1, sample.2)
        }

        private func queueMotion(_ direction: TabOverviewPinch.Direction, _ value: CGFloat, _ point: CGPoint) {
            pendingMotion = (direction, value, point)
            let interval = TabOverviewFramePacing.interval(screenHz: window?.screen?.maximumFramesPerSecond)
            let remaining = interval - (ProcessInfo.processInfo.systemUptime - (lastMotionAt ?? -.infinity))
            // First motion and both endpoints keep immediate response. In
            // between, one display interval gets at most one spring retarget.
            if remaining <= 0 || value <= 0 || value >= 1 { flushMotion() }
            else if frameWork == nil {
                let work = DispatchWorkItem { [weak self] in self?.flushMotion() }
                frameWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            }
        }

        private func end(_ cancelled: Bool) {
            if !cancelled { flushMotion() }
            discardMotion()
            phaseLessEnd?.cancel()
            phaseLessEnd = nil
            passesThrough = false
            hasNativeBoundary = false
            let active = pinch
            pinch = nil
            guard var active else { return }
            let commits = active.finish(cancelled: cancelled)
            input?.finish(active.direction, commits)
        }

        private func consume(_ delta: CGFloat, at point: CGPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
            guard let input, !passesThrough, delta.isFinite, delta != 0 else { return pinch != nil }
            if pinch == nil {
                guard let direction = input.direction(point, modifiers), direction.accepts(delta) else {
                    // Let WebKit own the complete native zoom gesture if it starts outside
                    // the overview action, even if the fingers later change directions.
                    passesThrough = true
                    return false
                }
                pinch = TabOverviewPinch(direction: direction)
            }
            guard var current = pinch, let value = current.update(delta) else { return pinch != nil }
            pinch = current
            queueMotion(current.direction, value, point)
            return true
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let input, let window, event.window === window else { return event }
            if event.type == .keyDown {
                let modifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
                guard event.keyCode == 53, event.modifierFlags.intersection(modifiers).isEmpty else { return event }
                if press != nil {
                    press = nil
                    input.pointerCancel()
                    return nil
                }
                return input.escape() ? nil : event
            }
            if event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp {
                let point = convert(event.locationInWindow, from: nil)
                if event.type == .leftMouseDown {
                    if press != nil { input.pointerCancel() }
                    press = input.pointerTarget(point).map { Press(target: $0, origin: point) }
                    return press == nil ? event : nil
                }
                guard var current = press else { return event }
                let delta = CGSize(width: point.x - current.origin.x, height: point.y - current.origin.y)
                if event.type == .leftMouseUp {
                    press = nil
                    input.pointerRelease(current.target, delta, current.dragged)
                } else if current.dragged || hypot(delta.width, delta.height) >= 6 {
                    current.dragged = true
                    press = current
                    input.pointerDrag(current.target, delta)
                }
                return nil
            }
            if event.type == .beginGesture {
                end(true)
                hasNativeBoundary = true
                return event
            }
            if event.type == .endGesture || event.phase.contains(.cancelled) || event.phase.contains(.ended) {
                let captured = pinch != nil
                end(event.phase.contains(.cancelled))
                return captured && event.type == .magnify ? nil : event
            }
            if event.phase.contains(.began) {
                end(true)
                hasNativeBoundary = true
            }
            let captured = consume(event.magnification, at: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
            if !hasNativeBoundary && event.phase.isEmpty && (pinch != nil || passesThrough) {
                phaseLessEnd?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.end(false) }
                phaseLessEnd = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
            }
            return captured ? nil : event
        }

        #if AER_TAB_OVERVIEW_TESTING
        func simulateMagnification(_ delta: CGFloat, at point: CGPoint, modifiers: NSEvent.ModifierFlags = []) -> Bool {
            consume(delta, at: point, modifiers: modifiers)
        }
        func simulateEnd(cancelled: Bool = false) { end(cancelled) }
        #endif
    }
}

@MainActor final class TabOverviewSnapshots: ObservableObject {
    private struct Entry {
        let id: String
        let url: URL
        let image: NSImage
    }

    private var entries: [Entry] = []
    private var pending = Set<String>()

    func image(for id: String, url: URL?) -> NSImage? {
        guard let url else { return nil }
        return entries.first { $0.id == id && $0.url == url }?.image
    }

    func capture(id: String, view: WKWebView, completion: ((NSImage) -> Void)? = nil) {
        guard !pending.contains(id), view.window != nil, !view.isLoading,
              let url = view.url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              view.bounds.width >= 40, view.bounds.height >= 40 else { return }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 720
        config.afterScreenUpdates = false
        pending.insert(id)
        view.takeSnapshot(with: config) { [weak self, weak view] image, _ in
            guard let self else { return }
            self.pending.remove(id)
            guard let view, view.url == url, let image else { return }
            self.entries.removeAll { $0.id == id }
            self.entries.append(Entry(id: id, url: url, image: image))
            if self.entries.count > 14 { self.entries.removeFirst(self.entries.count - 14) }
            completion?(image)
        }
    }
}
#endif
