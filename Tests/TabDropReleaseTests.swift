import AppKit
import SwiftUI
import WebKit

// Native nested tracking may consume mouse-up before a local event monitor sees
// it. Observe dequeue as well, as in the interactive TabDragManualProbe.
@MainActor private final class DropReleaseApplication: NSApplication {
    var observedRelease: ((NSEvent) -> Void)?

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue flag: Bool) -> NSEvent? {
        let event = super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: flag)
        if flag, let event, event.type == .leftMouseUp { observedRelease?(event) }
        return event
    }
}

@MainActor private final class DropReleaseWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Queue complete native event sequences rather than invoking sendEvent
/// directly: tracking loops must release without a second click or command.
@main struct TabDropReleaseTests {
    @MainActor private static var watchdog: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        guard let app = DropReleaseApplication.shared as? DropReleaseApplication else {
            reportTestFailure(TestFailure(description: "Drop tests must own their native application event queue"))
        }
        app.setActivationPolicy(.accessory)
        watchdog = Timer(timeInterval: 20, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Queued native tab input stalled inside a tracking loop"))
        }
        if let watchdog { RunLoop.main.add(watchdog, forMode: .common) }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    if ProcessInfo.processInfo.arguments.contains("--common-mode-only") {
                        try await checkTrackingModeLanding()
                    } else {
                    if !ProcessInfo.processInfo.arguments.contains("--target-only") {
                        for privateMode in [false, true] { try await check(privateMode: privateMode) }
                    }
                    try await checkChangedReleaseTarget()
                    try await checkTrackingModeLanding()
                    }
                    if ProcessInfo.processInfo.arguments.contains("--transport-only") {
                        print("PASS: queued native header/split/pane drops commit on the original mouse-up without a second click in regular/private windows")
                    } else {
                        print("PASS: queued native header/split/pane drops commit on the original mouse-up, preserve documents and selection, and release presentation promptly in regular/private windows")
                    }
                    watchdog?.invalidate()
                    watchdog = nil
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func check(privateMode: Bool) async throws {
        let f = try await Fixture(privateMode: privateMode)
        defer { f.close() }
        let transportOnly = ProcessInfo.processInfo.arguments.contains("--transport-only")
        let a = f.model.webView(for: "A")
        // All events enter the real NSApplication queue in one physical
        // sequence; no follow-up click is posted to make the drop complete.
        let headerB = try f.frame("tab-slot-B")
        try await f.drag(from: NSPoint(x: headerB.minX + 8, y: headerB.midY),
                         to: NSPoint(x: 750, y: 350)) {
            f.model.visiblePageIDs == ["A", "B"]
        }
        try require(f.model.webView(for: "A") === a && f.model.activeID == "A",
                    "A queued header-to-split drop must reuse the selected native document")
        await f.settle()
        guard let b = f.model.webView(for: "B") else { throw TestFailure(description: "The queued split must mount B") }
        try await ready(b)
        _ = try await b.evaluateJavaScript("window.releaseMarker = 'kept'; document.body.innerHTML='<input id=draft value=unsent>'; null")
        let c = try f.frame("tab-slot-C")
        let pane = b.convert(b.bounds, to: f.host)
        try await f.drag(from: NSPoint(x: pane.midX, y: f.host.isFlipped ? pane.minY + 12 : pane.maxY - 12),
                         to: NSPoint(x: c.minX + 3, y: c.midY)) {
            f.model.topLevelPages.map(\.id) == ["A", "B", "C"] && f.model.activeID == "B" && f.model.splitLayout == nil
        }
        if !transportOnly { try await f.requireReleased("B") }
        await f.settle()
        try require(f.model.webView(for: "B") === b,
                    "A queued pane-to-row drop must keep the existing source WebKit document")
        let content = try await b.evaluateJavaScript("window.releaseMarker + ':' + document.getElementById('draft').value") as? String
        try require(content == "kept:unsent", "Releasing a pane must preserve JavaScript and unsent form input")

        let source = try f.frame("tab-slot-C")
        let target = try f.frame("tab-slot-A")
        try await f.drag(from: NSPoint(x: source.minX + 8, y: source.midY),
                         to: NSPoint(x: target.minX + 3, y: target.midY)) {
            f.model.topLevelPages.map(\.id) == ["C", "A", "B"]
        }
        try require(f.model.activeID == "B" && f.model.webView(for: "B") === b,
                    "A queued inactive header reorder must not activate or recreate that page")
        if !transportOnly { try await f.requireReleased("C") }
        if privateMode {
            let snapshot = try await f.store.execute(["op": "snapshot"])
            try require(snapshot.pages.isEmpty && snapshot.splitGroups.isEmpty,
                        "Private queued drops must not persist their pages or layout")
        }
    }

    /// AppKit tracking can keep the current main-actor callback on the stack.
    /// A common-mode cleanup must not depend on a new Swift Task being resumed.
    @MainActor private static func checkTrackingModeLanding() async throws {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
        model.activeID = "A"
        try require(model.placePage("B", on: .right, fraction: 0.5))
        let state = TabDragState()
        defer { state.cancel(); model.shutdown() }
        let bounds = CGRect(x: 0, y: 0, width: 700, height: 38)
        state.setLayout(frames: ["A": CGRect(x: 0, y: 0, width: 172, height: 32),
                                 "C": CGRect(x: 176, y: 0, width: 172, height: 32)], bounds: bounds)
        state.setViewports([false: bounds])
        state.beginOrUpdate(sourceID: "B", location: CGPoint(x: 180, y: 16), fromPane: true, in: model)
        state.setGap(TabGapGeometry(insertion: TabInsertion(targetID: "C", after: false),
                                      frame: CGRect(x: 176, y: 0, width: 172, height: 32)))
        try require(state.finish(sourceID: "B", location: CGPoint(x: 180, y: 16), animatePane: true, in: model))
        try require(model.topLevelPages.map(\.id) == ["A", "B", "C"], "The move must commit before entering native tracking")
        keepNativeTrackingLoopAlive()
        try require(state.landing == nil,
                    "A completed drop must release its card during native tracking, without waiting for the main actor's enclosing callback to return")
    }

    @MainActor private static func keepNativeTrackingLoopAlive() {
        let end = Date(timeIntervalSinceNow: 0.3)
        while Date() < end { _ = RunLoop.current.run(mode: .eventTracking, before: end) }
    }

    /// Mouse-up may have newer coordinates than the final dragged event. A
    /// correct model placement must never animate toward the older hover gap.
    @MainActor private static func checkChangedReleaseTarget() async throws {
        for fromPane in [false, true] {
            let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent())
            await model.restore()
            model.pages = (fromPane ? ["A", "B", "C", "D"] : ["A", "C", "D"]).map {
                PageRecord(id: $0, title: $0, url: "about:blank")
            }
            model.activeID = "A"
            if fromPane { try require(model.placePage("B", on: .right, fraction: 0.5)) }
            let state = TabDragState()
            defer { state.cancel(); model.shutdown() }
            let bounds = CGRect(x: 0, y: 0, width: 700, height: 38)
            let slot: (CGFloat) -> CGRect = { CGRect(x: $0, y: 0, width: 172, height: 32) }
            state.setLayout(frames: ["A": slot(0), "C": slot(176), "D": slot(352)], bounds: bounds)
            state.setViewports([false: bounds])
            let source = fromPane ? "B" : "A"
            state.beginOrUpdate(sourceID: source, location: CGPoint(x: 180, y: 16), fromPane: fromPane, in: model)
            let oldTarget = TabInsertion(targetID: "C", after: false)
            try require(state.insertion == oldTarget, "The hover must prepare a gap before C")
            state.setGap(TabGapGeometry(insertion: oldTarget, frame: slot(176)))
            try require(state.finish(sourceID: source, location: CGPoint(x: 510, y: 16), animatePane: true, in: model),
                        "A newer release coordinate must commit after D without another drag event")
            try require(model.topLevelPages.map(\.id) == (fromPane ? ["A", "C", "D", "B"] : ["C", "D", "A"]),
                        "The mouse-up target must determine the immediate final order")
            try await Task.sleep(for: .milliseconds(20))
            try require(state.landing != nil && state.landing?.targetFrame == nil,
                        "A drop after D must not fly toward the stale hover gap before C while fresh geometry is pending")
            let target = slot(fromPane ? 528 : 352)
            state.setLayout(frames: fromPane ? ["A": slot(0), "C": slot(176), "D": slot(352), "B": target] :
                              ["C": slot(0), "D": slot(176), "A": target], bounds: bounds)
            try await wait("Fresh geometry must send the card toward its actual committed slot", timeout: 0.1) {
                state.landing?.targetFrame == target
            }
        }
    }

    @MainActor private final class Fixture {
        let folder: URL
        let store: CoreStore
        let model: BrowserModel
        let host: NSHostingView<BrowserRootView>
        let window: DropReleaseWindow
        private var releaseMonitor: Any?
        private var expectedEventNumber = 0
        private var releaseAt: TimeInterval?
        private var releaseSource = ""

        init(privateMode: Bool) async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-drop-release-" + UUID().uuidString)
            store = CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3"))
            model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
            await model.restore()
            model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
            model.activeID = "A"
            host = NSHostingView(rootView: BrowserRootView(model: model))
            window = DropReleaseWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 700),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            func recordRelease(_ event: NSEvent, source: String) {
                guard self.releaseAt == nil, event.window === self.window, event.eventNumber == self.expectedEventNumber else { return }
                self.releaseAt = ProcessInfo.processInfo.systemUptime
                self.releaseSource = source
            }
            (NSApp as? DropReleaseApplication)?.observedRelease = { event in recordRelease(event, source: "dequeue") }
            releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in
                recordRelease(event, source: "monitor")
                return event
            }
            window.contentView = host
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await wait("The release fixture must own native input") { self.window.isKeyWindow && NSApp.isActive }
            await settle()
        }

        func close() {
            (NSApp as? DropReleaseApplication)?.observedRelease = nil
            if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
            model.shutdown()
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }

        func drag(from start: NSPoint, to end: NSPoint, committed: () -> Bool) async throws {
            releaseAt = nil
            expectedEventNumber += 1
            let postedAt = ProcessInfo.processInfo.systemUptime
            releaseSource = ""
            var events: [NSEvent] = []
            for step in 0...7 {
                let amount = Double(min(step, 6)) / 6
                let point = NSPoint(x: start.x + (end.x - start.x) * amount,
                                    y: start.y + (end.y - start.y) * amount)
                let type: NSEvent.EventType = step == 0 ? .leftMouseDown : (step == 7 ? .leftMouseUp : .leftMouseDragged)
                guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                    timestamp: postedAt + Double(step) * 0.001, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: expectedEventNumber, clickCount: 1,
                                                    pressure: step == 7 ? 0 : 1) else {
                    throw TestFailure(description: "Could not create queued native drag sequence")
                }
                events.append(event)
            }
            for event in events { NSApp.postEvent(event, atStart: false) }
            try await wait("The queued drop must commit on its own original mouse-up, without a second click", timeout: 0.15, committed)
            guard let releaseAt else { throw TestFailure(description: "Must see the actual queued mouse-up for sequence \(expectedEventNumber), never measure its queue submission") }
            let elapsed = ProcessInfo.processInfo.systemUptime - releaseAt
            print("DROP-COMMIT private=\(model.isPrivate) sequence=\(expectedEventNumber) release=\(releaseSource) queueMS=\(Int((releaseAt-postedAt)*1000)) commitMS=\(Int(elapsed*1000))")
            try require(elapsed < 0.15, "The queued drop model commit must not wait for decorative motion: \(elapsed)s")
        }

        func requireReleased(_ id: String) async throws {
            guard let start = releaseAt else { throw TestFailure(description: "Missing physical mouse-up timestamp") }
            // The 150 ms landing ends on an 8 ms timer tick. Allow the native
            // render and the next sample, without extending the commit deadline.
            let deadline = start + 0.185
            while ProcessInfo.processInfo.systemUptime < deadline {
                host.layoutSubtreeIfNeeded()
                if ProcessInfo.processInfo.systemUptime - start >= 0.15 &&
                    find("pane-landing-" + id, in: host) == nil &&
                    find("tab-insertion-gap", in: host) == nil &&
                    find("tab-slot-" + id, in: host) != nil { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            let elapsedMS = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            throw TestFailure(description: "The completed drop must release its card and gap and restore the native slot within 185 ms of mouse-up: id=\(id), private=\(model.isPrivate), observed=\(releaseSource), sampledMS=\(elapsedMS)")
        }

        func frame(_ name: String) throws -> CGRect {
            guard let view = find(name, in: host) else { throw TestFailure(description: "Missing native release fixture probe: " + name) }
            return view.convert(view.bounds, to: host)
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(280)); host.layoutSubtreeIfNeeded() }
    }

    @MainActor private static func find(_ name: String, in view: NSView) -> NSView? {
        if view.identifier == NSUserInterfaceItemIdentifier("aer-layout-" + name) { return view }
        for child in view.subviews { if let result = find(name, in: child) { return result } }
        return nil
    }
    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if !view.isLoading,
               (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: "The queued split source must finish its local document")
    }
    @MainActor private static func wait(_ message: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure(description: message)
    }
}
