import AppKit
import Darwin
import SwiftUI
import WebKit

/// Feed the real application queue over time, including while AppKit is inside
/// a tracking loop. A Task-based producer can itself be starved by that loop.
@main struct TabDragTrackingTests {
    @MainActor private static var watchdog: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let timer = Timer(timeInterval: 20, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Paced native tab input stalled in a tracking loop"))
        }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    for privateMode in [false, true] { try await check(privateMode: privateMode) }
                    watchdog?.invalidate()
                    watchdog = nil
                    print("PASS: paced titled-window header reorder, header-to-content, pane-to-row drops commit on their original release within 150ms, release cards/gaps, and permit the next divider gesture in regular/private windows")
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
        let source = try f.frame("tab-slot-D"), target = try f.frame("tab-slot-A")
        try await f.drag("header-to-row", sourceID: "D", from: NSPoint(x: source.minX + 8, y: source.midY),
                         to: NSPoint(x: target.minX + 3, y: target.midY)) {
            f.model.topLevelPages.map(\.id) == ["D", "A", "B", "C"] && f.model.activeID == "A"
        }
        guard let a = f.model.webView(for: "A") else { throw TestFailure(description: "The active A document must exist") }
        let aFrame = a.convert(a.bounds, to: f.host)
        let bHeader = try f.frame("tab-slot-B")
        try await f.drag("header-to-content", sourceID: "B", from: NSPoint(x: bHeader.minX + 8, y: bHeader.midY),
                         to: NSPoint(x: aFrame.maxX - aFrame.width * 0.25, y: aFrame.midY)) {
            f.model.visiblePageIDs == ["A", "B"] && f.model.activeID == "A"
        }
        guard let b = f.model.webView(for: "B") else { throw TestFailure(description: "The split must mount B") }
        try require(f.model.webView(for: "A") === a, "A paced split drop must preserve A's native document")

        // Start the very next native gesture on the divider: a header recognizer
        // left tracking after mouse-up must not steal or swallow this drag.
        f.host.layoutSubtreeIfNeeded()
        let left = a.convert(a.bounds, to: f.host), right = b.convert(b.bounds, to: f.host)
        let divider = NSPoint(x: (left.maxX + right.minX) / 2, y: left.midY)
        let before = f.fraction
        try await f.drag("next-divider", sourceID: "B", from: divider,
                         to: NSPoint(x: divider.x + 60, y: divider.y)) { abs(f.fraction - before) > 0.04 }

        f.host.layoutSubtreeIfNeeded()
        let grip = try f.gripFrame("B"), c = try f.frame("tab-slot-C")
        let handle = NSPoint(x: grip.midX, y: grip.midY)
        try await f.drag("pane-to-row", sourceID: "B", from: handle, to: NSPoint(x: c.minX + 3, y: c.midY)) {
            f.model.topLevelPages.map(\.id) == ["D", "A", "B", "C"] &&
                f.model.activeID == "B" && f.model.splitLayout == nil
        }
        try require(f.model.webView(for: "B") === b, "A paced pane extraction must preserve B's native document")
        if privateMode {
            let snapshot = try await f.store.execute(["op": "snapshot"])
            try require(snapshot.pages.isEmpty && snapshot.splitGroups.isEmpty, "Paced private drags must not persist their pages or layout")
        }
    }

    @MainActor private final class Fixture {
        let folder: URL
        let store: CoreStore
        let model: BrowserModel
        let host: NSHostingView<BrowserRootView>
        let window: NSWindow
        private var eventNumber = 0
        var fraction: Double {
            model.splitGeometry(in: CGRect(x: 0, y: 0, width: 1_000, height: 600)).dividers.first?.fraction ?? 0
        }

        init(privateMode: Bool) async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-tracking-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            store = CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3"))
            model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
            await model.restore()
            model.pages = ["A", "B", "C", "D"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
            model.activeID = "A"
            host = NSHostingView(rootView: BrowserRootView(model: model))
            window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 1_000, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "aer tracking tests"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = false
            window.tabbingMode = .disallowed
            window.contentView = host
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await wait("The paced fixture must own native input") { self.window.isKeyWindow && NSApp.isActive }
            try await Task.sleep(for: .milliseconds(280))
            host.layoutSubtreeIfNeeded()
        }

        func close() {
            model.shutdown()
            window.contentView = nil
            window.close()
            do { try FileManager.default.removeItem(at: folder) }
            catch { reportTestFailure(TestFailure(description: "Could not clean isolated tracking fixture: \(error)")) }
        }

        func frame(_ name: String) throws -> CGRect {
            guard let view = find(name, in: host) else { throw TestFailure(description: "Missing paced native probe: " + name) }
            return view.convert(view.bounds, to: host)
        }

        func gripFrame(_ id: String) throws -> CGRect {
            guard let view = find("aer-split-grip-" + id, in: host) as? SplitPaneGripView else {
                throw TestFailure(description: "Missing actual native pane grip: " + id)
            }
            return view.convert(view.bounds, to: host)
        }

        func drag(_ name: String, sourceID: String, from start: NSPoint, to end: NSPoint,
                  committed: @escaping () -> Bool) async throws {
            try await wait("Paced \(name) must own window \(window.windowNumber) before input") {
                NSApp.isActive && self.window.isKeyWindow
            }
            eventNumber += 1
            let number = eventNumber
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var step = 0
                var firstAt: TimeInterval?
                var upAt: TimeInterval?
                var commitAt: TimeInterval?
                var lastTick = ProcessInfo.processInfo.systemUptime
                let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
                    if event.window === self.window {
                        print("EVENT: \(name) type=\(event.type.rawValue) queueMS=\(Int((ProcessInfo.processInfo.systemUptime-event.timestamp)*1000)) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")")
                    }
                    return event
                }
                var timer: Timer?
                func finish(_ result: Result<Void, Error>) {
                    timer?.invalidate()
                    timer = nil
                    if let monitor { NSEvent.removeMonitor(monitor) }
                    continuation.resume(with: result)
                }
                timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [self] _ in
                    MainActor.assumeIsolated {
                        let now = ProcessInfo.processInfo.systemUptime
                        if now-lastTick > 0.05 { print("TICKSTALL: \(name) step=\(step) gapMS=\(Int((now-lastTick)*1000)) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")") }
                        lastTick = now
                        if step <= 37 {
                            let type: NSEvent.EventType = step == 0 ? .leftMouseDown : (step == 37 ? .leftMouseUp : .leftMouseDragged)
                            let t = Double(min(step, 36)) / 36
                            // Advance halfway, hold, reverse briefly, then finish.
                            let amount = t < 0.3 ? t / 0.3 * 0.5 : t < 0.43 ? 0.5 :
                                t < 0.6 ? 0.5 - (t - 0.43) / 0.17 * 0.15 : 0.35 + (t - 0.6) / 0.4 * 0.65
                            let point = NSPoint(x: start.x + (end.x - start.x) * amount, y: start.y + (end.y - start.y) * amount)
                            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                                timestamp: now, windowNumber: window.windowNumber, context: nil,
                                                                eventNumber: number, clickCount: 1, pressure: step == 37 ? 0 : 1) else {
                                finish(.failure(TestFailure(description: "Could not create paced \(name) event"))); return
                            }
                            if step == 0 { firstAt = now }
                            if step == 37 { upAt = now; print("POSTUP: \(name) heldMS=\(Int((now-(firstAt ?? now))*1000))") }
                            NSApp.postEvent(event, atStart: false)
                            step += 1
                            return
                        }
                        guard let upAt, let firstAt else {
                            finish(.failure(TestFailure(description: "Paced \(name) never posted its release"))); return
                        }
                        host.layoutSubtreeIfNeeded()
                        if committed(), commitAt == nil { commitAt = now }
                        let cleared = find("pane-landing-" + sourceID, in: host) == nil && find("tab-insertion-gap", in: host) == nil
                        // Model commit has no decorative delay. The passive
                        // landing has its own 150 ms clock, followed by an
                        // 8 ms timer tick and a native render before this
                        // independent 60 Hz sampler can observe the view.
                        let commitLimit = 0.15 + 1.0 / 60
                        let cleanupLimit = 0.15 + 0.008 + 2.0 / 60
                        if let commitAt, commitAt - upAt <= commitLimit, cleared,
                           now - upAt <= cleanupLimit, upAt - firstAt >= 0.55 {
                            print("PASS: \(name) private=\(model.isPrivate) pacedMS=\(Int((upAt - firstAt) * 1_000)) releaseToCommitMS=\(Int((commitAt - upAt) * 1_000)) releaseToClearMS=\(Int((now - upAt) * 1_000))")
                            finish(.success(()))
                        } else if (commitAt ?? now) - upAt > commitLimit || now - upAt > cleanupLimit {
                            print("RELEASELATE: \(name) elapsedMS=\(Int((now-upAt)*1000)) commitMS=\(commitAt.map { Int(($0-upAt)*1000) } ?? -1)")
                            finish(.failure(TestFailure(description: "Paced \(name) private=\(model.isPrivate) must commit on the original mouse-up within 150ms (+ sampling) and promptly remove its card/gap without a second click; committed=\(committed()) cleared=\(cleared) appActive=\(NSApp.isActive) windowKey=\(window.isKeyWindow) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")")))
                        }
                    }
                }
                if let timer { RunLoop.main.add(timer, forMode: .common) }
            }
        }
    }

    @MainActor private static func find(_ name: String, in view: NSView) -> NSView? {
        if view.identifier == NSUserInterfaceItemIdentifier("aer-layout-" + name) ||
            view.identifier == NSUserInterfaceItemIdentifier(name) { return view }
        for child in view.subviews { if let result = find(name, in: child) { return result } }
        return nil
    }

    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure(description: message + "; appActive=\(NSApp.isActive) keyWindow=\(NSApp.keyWindow?.windowNumber ?? -1)")
    }
}
