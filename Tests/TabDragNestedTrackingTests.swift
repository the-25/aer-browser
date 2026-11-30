import AppKit
import Darwin
import SwiftUI
import WebKit

/// Model a native control's documented tracking transport: its mouseDown
/// obtains the remaining gesture with nextEvent, bypassing local monitors.
@MainActor private final class NestedTrackingWindow: NSWindow {
    var armedLabelRect: CGRect?
    private(set) var trackingEntered = false
    private(set) var swallowedDrags = 0
    private(set) var swallowedUp = false

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown, let rect = armedLabelRect,
              rect.contains(event.locationInWindow) else { super.sendEvent(event); return }
        armedLabelRect = nil
        trackingEntered = true
        let deadline = Date(timeIntervalSinceNow: 1)
        print("TRACKING: native label received down; entering nextEvent loop")
        while let tail = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: deadline,
                                         inMode: .eventTracking, dequeue: true) {
            if tail.type == .leftMouseDragged { swallowedDrags += 1 }
            if tail.type == .leftMouseUp { swallowedUp = true; break }
        }
        print("TRACKING: exited drags=\(swallowedDrags) originalUp=\(swallowedUp)")
        // A native control owns this tail; do not redispatch it via sendEvent.
    }
}

@main struct TabDragNestedTrackingTests {
    @MainActor private static var watchdog: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let timer = Timer(timeInterval: 10, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Nested native tab tracking stalled"))
        }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await check()
                    watchdog?.invalidate()
                    watchdog = nil
                    print("PASS: header reorder survives native nested tracking transport and the next ordinary tab click works")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func check() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-nested-tracking-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        model.activeID = "A"
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = NestedTrackingWindow(contentRect: CGRect(x: 100, y: 100, width: 1_000, height: 700),
                                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "aer nested tracking checks"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        defer {
            model.shutdown()
            window.contentView = nil
            window.close()
            do { try FileManager.default.removeItem(at: folder) }
            catch { reportTestFailure(TestFailure(description: "Could not clean nested tracking fixture: \(error)")) }
        }
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let focusDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !NSApp.isActive || !window.isKeyWindow {
            if ProcessInfo.processInfo.systemUptime >= focusDeadline {
                throw TestFailure(description: "Nested fixture must own input: active=\(NSApp.isActive) key=\(window.isKeyWindow)")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(280))
        host.layoutSubtreeIfNeeded()
        let source = try frame("tab-slot-C", in: host), target = try frame("tab-slot-A", in: host)
        let start = NSPoint(x: source.minX + 8, y: source.midY)
        let end = NSPoint(x: target.minX + 3, y: target.midY)
        window.armedLabelRect = host.convert(source, to: nil)
        try await sequence(window: window, host: host, from: start, to: end, dragSteps: 24, number: 1,
                           failure: { "Header reorder missed its original mouse-up; nestedEntered=\(window.trackingEntered) swallowedDrags=\(window.swallowedDrags) swallowedUp=\(window.swallowedUp) order=\(model.topLevelPages.map(\.id)) active=\(NSApp.isActive) key=\(window.isKeyWindow)" }) {
            model.topLevelPages.map(\.id) == ["C", "A", "B"] && model.activeID == "A"
        }
        host.layoutSubtreeIfNeeded()
        let b = try frame("tab-slot-B", in: host)
        let click = NSPoint(x: b.minX + 8, y: b.midY)
        try await sequence(window: window, host: host, from: click, to: click, dragSteps: 0, number: 2,
                           failure: { "The next native tab click must activate B without a stuck recognizer" }) { model.activeID == "B" }
        do {
            host.layoutSubtreeIfNeeded()
            let c = try frame("tab-slot-C", in: host)
            let point = NSPoint(x: c.minX + 8, y: c.midY)
            func post(_ type: NSEvent.EventType) throws {
                guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 4, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                    throw TestFailure(description: "Could not create pending native click")
                }
                NSApp.postEvent(event, atStart: false)
            }
            try post(.leftMouseDown)
            try await Task.sleep(for: .milliseconds(40))
            model.togglePagePin("C")
            try await Task.sleep(for: .milliseconds(60))
            try post(.leftMouseUp)
            try await Task.sleep(for: .milliseconds(40))
            try require(model.activeID == "B", "Pinning a captured tab before its drag threshold must cancel the old click")
            model.togglePagePin("C")
            try await Task.sleep(for: .milliseconds(40))
        }
        do {
            host.layoutSubtreeIfNeeded()
            let c = try frame("tab-slot-C", in: host), b = try frame("tab-slot-B", in: host)
            try await sequence(window: window, host: host, from: NSPoint(x: c.minX + 8, y: c.midY),
                               to: NSPoint(x: b.minX + 3, y: b.midY), dragSteps: 0, number: 3,
                               failure: { "A down/up-only displacement must cross the drag threshold on its original mouse-up" }) {
                model.topLevelPages.map(\.id) == ["A", "C", "B"] && model.activeID == "B"
            }
        }
    }

    @MainActor private static func sequence(window: NestedTrackingWindow, host: NSView, from start: NSPoint, to end: NSPoint,
                                           dragSteps: Int, number: Int, failure: @escaping () -> String,
                                           committed: @escaping () -> Bool) async throws {
        try require(NSApp.isActive && window.isKeyWindow, "Nested sequence must begin in the active key window")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var step = 0
            var upAt: TimeInterval?
            var timer: Timer?
            func finish(_ result: Result<Void, Error>) {
                timer?.invalidate(); timer = nil
                continuation.resume(with: result)
            }
            timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
                MainActor.assumeIsolated {
                    let now = ProcessInfo.processInfo.systemUptime
                    if step <= dragSteps + 1 {
                        let type: NSEvent.EventType = step == 0 ? .leftMouseDown : (step == dragSteps + 1 ? .leftMouseUp : .leftMouseDragged)
                        let t = step == 0 ? 0 : dragSteps == 0 ? 1 : Double(min(step, dragSteps)) / Double(dragSteps)
                        let point = NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                        guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                            timestamp: now, windowNumber: window.windowNumber, context: nil,
                                                            eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                            finish(.failure(TestFailure(description: "Could not create nested tracking event"))); return
                        }
                        if type == .leftMouseUp { upAt = now }
                        NSApp.postEvent(event, atStart: false)
                        step += 1
                    } else if let upAt {
                        if committed() {
                            print("COMMIT: event=\(number) releaseMS=\(Int((now - upAt) * 1_000)) nestedEntered=\(window.trackingEntered)")
                            finish(.success(()))
                        } else if now - upAt > 0.15 { finish(.failure(TestFailure(description: failure()))) }
                    }
                }
            }
            if let timer { RunLoop.main.add(timer, forMode: .common) }
        }
    }

    @MainActor private static func frame(_ name: String, in host: NSView) throws -> CGRect {
        func find(_ view: NSView) -> NSView? {
            if view.identifier == NSUserInterfaceItemIdentifier("aer-layout-" + name) { return view }
            for child in view.subviews { if let value = find(child) { return value } }
            return nil
        }
        guard let view = find(host) else { throw TestFailure(description: "Missing nested tracking probe: " + name) }
        return view.convert(view.bounds, to: host)
    }
}
