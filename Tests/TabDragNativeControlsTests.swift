import AppKit
import Combine
import Darwin
import SwiftUI
import WebKit

@MainActor private final class NativeControlsWindow: NSWindow {
    var controlDowns = 0
    var rightDowns = 0
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.modifierFlags.contains(.control) { controlDowns += 1 }
        if event.type == .rightMouseDown { rightDowns += 1 }
        super.sendEvent(event)
    }
}

/// SwiftUI opens the real menu after the mouse event. Cancel from its native
/// tracking mode, then wait for didEndTracking before issuing another click.
@MainActor private final class NativeMenuDismissal {
    private(set) var active = Set<ObjectIdentifier>()
    private(set) var began = 0
    private(set) var ended = 0
    private var observers: [NSObjectProtocol] = []
    private var timers: [Timer] = []

    init() {
        observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let menu = note.object as? NSMenu else { return }
                self.began += 1
                self.active.insert(ObjectIdentifier(menu))
                let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self, weak menu] timer in
                    MainActor.assumeIsolated {
                        guard let self, let menu, self.active.contains(ObjectIdentifier(menu)) else { timer.invalidate(); return }
                        menu.cancelTracking()
                    }
                }
                self.timers.append(timer)
                RunLoop.main.add(timer, forMode: .common)
                RunLoop.main.add(timer, forMode: .eventTracking)
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let menu = note.object as? NSMenu else { return }
                self.ended += 1
                self.active.remove(ObjectIdentifier(menu))
            }
        })
    }

    func close() {
        timers.forEach { $0.invalidate() }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        timers.removeAll(); observers.removeAll()
    }
}

@main struct TabDragNativeControlsTests {
    @MainActor private static var watchdog: Timer?
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let timer = Timer(timeInterval: 15, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Native tab control input stalled"))
        }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await check()
                    watchdog?.invalidate(); watchdog = nil
                    print("PASS: native tab controls preserve short-click, hidden-row WebKit input, and close targeting; geometryOnly=\(CommandLine.arguments.contains("--geometry-only"))")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func check() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-native-controls-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        model.activeID = "A"
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = NativeControlsWindow(contentRect: CGRect(x: 100, y: 100, width: 1_000, height: 700),
                                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "aer native tab control checks"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        defer { model.shutdown(); window.contentView = nil; window.close(); try? FileManager.default.removeItem(at: folder) }
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await wait("Native controls fixture must own input") { NSApp.isActive && window.isKeyWindow }
        try await Task.sleep(for: .milliseconds(280))
        host.layoutSubtreeIfNeeded()
        let label = try frame("tab-select-B", in: host)
        let labelPoint = NSPoint(x: label.midX, y: label.midY)
        var activations = 0
        let observation = model.$activeID.dropFirst().sink { if $0 == "B" { activations += 1 } }
        defer { observation.cancel() }
        try await click(labelPoint, in: host, window: window)
        try require(model.activeID == "B" && activations == 1, "A native short label click must activate B exactly once, got \(activations)")

        if !CommandLine.arguments.contains("--geometry-only") {
            let controlMenus = try await click(labelPoint, in: host, window: window, modifiers: .control, escape: true)
            try require(controlMenus > 0, "Control-left-click must open its native context menu; menus=\(controlMenus) controlDowns=\(window.controlDowns) rightDowns=\(window.rightDowns)")
            _ = try await click(labelPoint, in: host, window: window, right: true, escape: true)
            try require(window.rightDowns == 1, "Right-click must stay on the native window input path; rightDowns=\(window.rightDowns)")
        }

        // This exact native label location becomes WebKit content when the
        // final ordinary row disappears. Stale capture geometry must not eat it.
        let oldLabel = try frame("tab-select-B", in: host)
        let oldPoint = NSPoint(x: oldLabel.midX, y: oldLabel.midY)
        model.closeOtherPages("B")
        try require(model.pages.map(\.id) == ["B"], "Close Others must leave B before checking native row teardown")
        try require(!model.preferences.appearance.alwaysShowTabs && model.selectableTabCount == 1,
                    "This fixture must leave exactly one ordinary tab with Always show tabs off")
        try await wait("The tab row must disappear when only B remains") {
            host.layoutSubtreeIfNeeded()
            return find("tab-strip", in: host) == nil
        }
        guard let web = model.webView(for: "B") else { throw TestFailure(description: "B must retain its actual WebKit view") }
        web.loadHTMLString("<!doctype html><html><head><title>Page B</title><style>html,body{margin:0;width:100%;height:100%;background:#e9f2e7}</style></head><body><script>window.nativeDowns=0;document.addEventListener('mousedown',()=>window.nativeDowns++);</script></body></html>", baseURL: nil)
        let readyDeadline = ProcessInfo.processInfo.systemUptime + 5
        while true {
            let kind = (try? await web.evaluateJavaScript("typeof window.nativeDowns")) as? String
            if !web.isLoading && kind == "number" { break }
            if ProcessInfo.processInfo.systemUptime > readyDeadline { throw TestFailure(description: "The isolated click-counting document did not load") }
            try await Task.sleep(for: .milliseconds(10))
        }
        host.layoutSubtreeIfNeeded()
        let webPoint = web.convert(oldPoint, from: host)
        let hit = host.hitTest(oldPoint)
        try require(web.bounds.contains(webPoint) && (hit === web || hit?.isDescendant(of: web) == true),
                    "The previous B label point must now hit the actual WKWebView: old=\(oldPoint) web=\(webPoint) hit=\(String(describing: hit))")
        try await click(oldPoint, in: host, window: window)
        let downCount = (try await web.evaluateJavaScript("window.nativeDowns")) as? Int
        try require(downCount == 1, "A hidden tab row must not retain drag capture: WebKit mousedown count=\(String(describing: downCount)) at the previous B label")
        try require(model.pages.map(\.id) == ["B"] && model.activeID == "B", "Clicking content after row removal must preserve the remaining tab")

        model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        try await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        let close = try frame("tab-close-B", in: host)
        try await click(NSPoint(x: close.midX, y: close.midY), in: host, window: window)
        try require(model.pages.map(\.id) == ["A", "C"], "The actual native B close button must close B only")
    }

    @MainActor @discardableResult private static func click(_ point: NSPoint, in host: NSView, window: NSWindow,
                                        modifiers: NSEvent.ModifierFlags = [], right: Bool = false, escape: Bool = false) async throws -> Int {
        try require(NSApp.isActive && window.isKeyWindow, "Native click requires an active key window")
        let dismissal = escape ? NativeMenuDismissal() : nil
        defer { dismissal?.close() }
        let now = ProcessInfo.processInfo.systemUptime
        for (index, type) in (right ? [NSEvent.EventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]).enumerated() {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: modifiers,
                                                timestamp: now + Double(index) * 0.001, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 100 + index, clickCount: 1, pressure: index == 0 ? 1 : 0) else {
                throw TestFailure(description: "Could not create native control click")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(180))
        if let dismissal {
            try await wait("The previous native context menu must finish tracking before the next click") { dismissal.active.isEmpty }
            print("MENU: right=\(right) control=\(modifiers.contains(.control)) began=\(dismissal.began) ended=\(dismissal.ended) active=\(dismissal.active.count)")
        }
        return dismissal?.began ?? 0
    }

    @MainActor private static func find(_ name: String, in view: NSView) -> NSView? {
        if view.identifier == NSUserInterfaceItemIdentifier("aer-layout-" + name) { return view }
        for child in view.subviews { if let value = find(name, in: child) { return value } }
        return nil
    }
    @MainActor private static func frame(_ name: String, in host: NSView) throws -> CGRect {
        guard let view = find(name, in: host) else { throw TestFailure(description: "Missing native control probe: " + name) }
        return view.convert(view.bounds, to: host)
    }
    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure(description: message)
    }
}
