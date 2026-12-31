import AppKit
import SwiftUI
import WebKit

@MainActor private final class PaneAnimationWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    var observeLandingEscape = false
    var landingEscapeEvents = 0

    override func sendEvent(_ event: NSEvent) {
        if observeLandingEscape && event.type == .keyDown && event.keyCode == 53 { landingEscapeEvents += 1 }
        super.sendEvent(event)
    }
}

/// The model commit must not wait for the decorative landing card. Exercise
/// its real native root presence/lifetime, not a SwiftUI animation constant.
@main struct SplitPaneAnimationTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await run(privateMode: false)
                    try await run(privateMode: true)
                    try await checkLandingLifecycle()
                    print("PASS: pane pickup preserves native viewport/document state; row drops commit immediately while a passive landing card appears, then hands off to the real tab without changing focus or session")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run(privateMode: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-pane-animation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
        await model.restore()
        model.pages = ["A", "B", "C", "outside"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        model.activeID = "A"
        try require(model.placePage("B", on: .right, fraction: 0.5))
        try require(model.placePage("C", on: .bottom, fraction: 0.5, relativeTo: "B"))
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = PaneAnimationWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 700),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer {
            model.shutdown()
            window.contentView = nil
            window.close()
        }
        try await wait("The animation fixture must own native input") { window.isKeyWindow && NSApp.isActive }
        await settle(host)
        guard let a = model.webView(for: "A"), let b = model.webView(for: "B"), let c = model.webView(for: "C") else {
            throw TestFailure(description: "The animation fixture requires three mounted real WebKit documents")
        }
        for view in [a, b, c] { try await ready(view) }
        _ = try await b.evaluateJavaScript("window.aerAnimationMarker = 'retained-B'; document.body.innerHTML = '<input id=draft value=unsent-B>'; document.getElementById('draft').focus(); null")
        try require(window.makeFirstResponder(b), "The source document must accept native focus before the cosmetic gesture")
        let responderBefore = window.firstResponder
        let viewportBefore = b.bounds.size
        let documentViewportBefore = try await b.evaluateJavaScript("window.innerWidth + ',' + window.innerHeight") as? String
        let pagesBefore = model.pages
        let layoutBefore = model.splitLayout
        let windowBefore = window.frame
        let start = try gripPoint("B", model: model, host: host)
        let target = try tabPoint("outside", in: host)
        try send(.leftMouseDown, at: start, host: host, window: window)
        for step in 1...6 {
            let amount = Double(step) / 6
            try send(.leftMouseDragged, at: NSPoint(x: start.x + (target.x - start.x) * amount,
                                                  y: start.y + (target.y - start.y) * amount), host: host, window: window)
            try await Task.sleep(for: .milliseconds(12))
        }
        try await Task.sleep(for: .milliseconds(35))
        host.layoutSubtreeIfNeeded()
        try require(model.pages == pagesBefore && model.splitLayout == layoutBefore && model.activeID == "A" &&
                    b.bounds.size == viewportBefore && window.frame == windowBefore,
                    "Pickup presentation must not mutate the arrangement, native viewport or window geometry")
        let documentViewportDuring = try await b.evaluateJavaScript("window.innerWidth + ',' + window.innerHeight") as? String
        try require(documentViewportDuring == documentViewportBefore && model.webView(for: "B") === b,
                    "Pickup must be a render effect, preserving the existing WebKit document and its viewport size")
        if !privateMode { try writeBitmap(host, name: "pane-pickup-preview") }

        try send(.leftMouseUp, at: target, host: host, window: window)
        // Immediate assertion: landing animation must never defer the actual
        // session edit or block a user's next command.
        try require(model.topLevelPages.map(\.id) == ["A", "outside", "B"] && model.activeID == "B" &&
                    model.splitLayout == nil && model.tabPaneCount("A") == 2 && model.livePageCount == 3,
                    "The row drop must commit membership, order and selection immediately before cosmetic landing completes")
        let committed = try await store.execute(["op": "snapshot"])
        let landingID = NSUserInterfaceItemIdentifier("aer-layout-pane-landing-B")
        let landingDeadline = ContinuousClock.now + .milliseconds(110)
        while find(landingID, in: host) == nil, ContinuousClock.now < landingDeadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let landing = find(landingID, in: host) else {
            throw TestFailure(description: "A successful pane drop must keep a visible passive landing card until it joins the real tab")
        }
        try require(landing.bounds.width > 0 && landing.bounds.height > 0,
                    "The landing presentation must have a real native rendered surface")
        host.layoutSubtreeIfNeeded()
        guard let strip = find(NSUserInterfaceItemIdentifier("aer-layout-tab-strip"), in: host) else {
            throw TestFailure(description: "The landing fixture requires the real top tab strip")
        }
        let stripFrame = strip.convert(strip.bounds, to: host)
        let expectedHeight = host.isFlipped ? host.bounds.maxY - stripFrame.maxY : stripFrame.minY - host.bounds.minY
        let finalViewport = CGSize(width: host.bounds.width, height: expectedHeight)
        let landingViewport = b.bounds.size
        let documentViewport = try await b.evaluateJavaScript("window.innerWidth + ',' + window.innerHeight") as? String
        let expectedDocumentViewport = "\(Int(finalViewport.width)),\(Int(finalViewport.height))"
        try require(landingViewport == finalViewport && landingViewport != viewportBefore &&
                    documentViewport == expectedDocumentViewport,
                    "The selected WebView must fill the space below the visible header while only the tab card animates: expected=\(finalViewport), native=\(landingViewport), document=\(documentViewport ?? "nil")")
        if !privateMode { try writeBitmap(host, name: "pane-landing-preview") }
        if privateMode {
            window.observeLandingEscape = true
            try sendEscape(window)
            window.observeLandingEscape = false
            try require(window.landingEscapeEvents == 0,
                        "Escape during the post-drop landing must cancel the presentation before the key reaches the native website window")
        }
        try await wait("The landing card must hand off to the real tab without remaining as a stale overlay", timeout: 1) {
            host.layoutSubtreeIfNeeded()
            return find(landingID, in: host) == nil
        }
        try require(find(NSUserInterfaceItemIdentifier("aer-layout-tab-select-B"), in: host) != nil &&
                    model.webView(for: "A") === a && model.webView(for: "B") === b && model.webView(for: "C") === c &&
                    model.activeID == "B" && window.firstResponder === responderBefore && window.frame == windowBefore &&
                    !model.canReopenClosedPage,
                    "Landing must reveal the actual selected tab while retaining native documents, focus, window geometry and undo state")
        let settledDocumentViewport = try await b.evaluateJavaScript("window.innerWidth + ',' + window.innerHeight") as? String
        try require(b.bounds.size == landingViewport && settledDocumentViewport == documentViewport,
                    "The decorative landing handoff must not resize the already committed native or document viewport")
        let marker = try await b.evaluateJavaScript("window.aerAnimationMarker") as? String
        let draft = try await b.evaluateJavaScript("document.getElementById('draft').value") as? String
        try require(marker == "retained-B" && draft == "unsent-B", "The landing effect must retain the source page's JavaScript and unsent form")
        let settled = try await store.execute(["op": "snapshot"])
        try require(settled.pages == committed.pages && settled.splitGroups == committed.splitGroups && settled.activeID == committed.activeID,
                    "Finishing decorative landing must not edit the already committed session")
        if privateMode {
            try require(settled.pages.isEmpty && settled.splitGroups.isEmpty,
                        "Private landing presentation must not persist its pages or group metadata")
        }
    }

    @MainActor private static func stateFixture(animated: Bool = true) async throws -> (BrowserModel, TabDragState) {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = ["A", "B", "outside"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        model.activeID = "A"
        try require(model.placePage("B", on: .right, fraction: 0.5))
        let state = TabDragState()
        state.setLayout(frames: ["A": CGRect(x: 0, y: 0, width: 172, height: 32),
                                 "outside": CGRect(x: 180, y: 0, width: 172, height: 32)],
                        bounds: CGRect(x: 0, y: 0, width: 600, height: 38))
        state.setViewports([false: CGRect(x: 0, y: 0, width: 600, height: 32)])
        state.setContentBounds(CGRect(x: 0, y: 38, width: 600, height: 400))
        state.beginOrUpdate(sourceID: "B", location: CGPoint(x: 340, y: 16), fromPane: true, in: model)
        try require(state.finish(sourceID: "B", location: CGPoint(x: 340, y: 16), animatePane: animated, in: model) &&
                    model.topLevelPages.map(\.id) == ["A", "outside", "B"] && model.activeID == "B",
                    "A decorative state fixture must begin with an already committed physical pane extraction")
        return (model, state)
    }

    @MainActor private static func checkLandingLifecycle() async throws {
        // A stale pre-drop row must never be used as the landing destination.
        do {
            let (model, state) = try await stateFixture()
            defer { state.cancel(); model.shutdown() }
            let b = model.webView(for: "B")
            try require(state.landing?.page.id == "B" && state.landing?.targetFrame == nil &&
                        state.draggingID == nil && state.motion.frame == nil && b != nil,
                        "Finishing the gesture must retain only landing metadata while clearing pointer-drag presentation")
            try await Task.sleep(for: .milliseconds(35))
            try require(state.landing?.targetFrame == nil, "Landing must wait for fresh post-drop row geometry")
            state.setLayout(frames: ["A": CGRect(x: 0, y: 0, width: 172, height: 32),
                                     "outside": CGRect(x: 180, y: 0, width: 172, height: 32),
                                     "B": CGRect(x: 360, y: 0, width: 172, height: 32)],
                            bounds: CGRect(x: 0, y: 0, width: 600, height: 38))
            try await wait("Fresh header geometry must give the committed pane a real landing destination", timeout: 1) {
                state.landing?.targetFrame == CGRect(x: 360, y: 0, width: 172, height: 32)
            }
            try await wait("A completed state landing must release its metadata", timeout: 1) { state.landing == nil }
            try require(model.activeID == "B" && model.webView(for: "B") === b && !model.canReopenClosedPage,
                        "Completing the cosmetic lifecycle must not change selected document identity or create undo history")
        }
        // A detached page must be usable even if no new row layout arrives.
        do {
            let (model, state) = try await stateFixture()
            defer { state.cancel(); model.shutdown() }
            try await wait("Missing row geometry must time out rather than hide the real header indefinitely", timeout: 1) { state.landing == nil }
            try require(model.activeID == "B" && model.topLevelPages.map(\.id) == ["A", "outside", "B"],
                        "A presentation timeout must keep the immediately committed extraction")
        }
        // New work and source invalidation must cancel the old cosmetic task.
        for edit in ["begin", "cancel", "close", "selection"] {
            let (model, state) = try await stateFixture()
            defer { state.cancel(); model.shutdown() }
            switch edit {
            case "begin": state.beginOrUpdate(sourceID: "outside", location: CGPoint(x: 40, y: 16), in: model)
            case "cancel": state.cancel()
            case "close": model.closePage("B"); state.validateLanding(in: model)
            default: model.activatePage("outside"); state.validateLanding(in: model)
            }
            try require(state.landing == nil, "A new gesture, cancellation or stale source/selection must release landing immediately: \(edit)")
            try await Task.sleep(for: .milliseconds(330))
            try require(state.landing == nil, "A cancelled landing task must not resurrect its old presentation: \(edit)")
        }
        do {
            let (model, state) = try await stateFixture(animated: false)
            defer { state.cancel(); model.shutdown() }
            try require(state.landing == nil && model.activeID == "B" && model.tabPaneCount("A") == 1,
                        "Disabling decorative landing must perform the same immediate extraction without a lingering presentation")
        }
    }

    @MainActor private static func gripPoint(_ id: String, model: BrowserModel, host: NSView) throws -> NSPoint {
        guard let page = model.webView(for: id), page.window != nil else { throw TestFailure(description: "A grip requires a mounted native page") }
        let frame = page.convert(page.bounds, to: host)
        let point = NSPoint(x: frame.midX, y: host.isFlipped ? frame.minY + 12 : frame.maxY - 12)
        guard let hit = host.hitTest(host.superview.map { host.convert(point, to: $0) } ?? point),
              ancestor(hit, id: NSUserInterfaceItemIdentifier("aer-split-grip-" + id)) != nil else {
            throw TestFailure(description: "The source grip must receive input above WebKit")
        }
        return point
    }

    @MainActor private static func tabPoint(_ id: String, in host: NSView) throws -> NSPoint {
        guard let probe = find(NSUserInterfaceItemIdentifier("aer-layout-tab-select-" + id), in: host) else {
            throw TestFailure(description: "Compile the animation fixture with AER_LAYOUT_TESTING to measure the real tab row")
        }
        let frame = probe.convert(probe.bounds, to: host)
        return NSPoint(x: frame.maxX - 4, y: frame.midY)
    }

    @MainActor private static func ancestor(_ view: NSView, id: NSUserInterfaceItemIdentifier) -> NSView? {
        if view.identifier == id { return view }
        return view.superview.flatMap { ancestor($0, id: id) }
    }

    @MainActor private static func find(_ id: NSUserInterfaceItemIdentifier, in view: NSView) -> NSView? {
        if view.identifier == id { return view }
        for child in view.subviews { if let found = find(id, in: child) { return found } }
        return nil
    }

    @MainActor private static func send(_ type: NSEvent.EventType, at point: NSPoint, host: NSView, window: NSWindow) throws {
        guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            throw TestFailure(description: "Could not construct a native pane animation gesture")
        }
        NSApp.sendEvent(event)
    }

    @MainActor private static func sendEscape(_ window: NSWindow) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not construct post-drop Escape cancellation")
        }
        NSApp.sendEvent(event)
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "The local pane animation document did not finish loading")
    }

    @MainActor private static func settle(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
    }

    @MainActor private static func wait(_ message: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: message)
    }

    @MainActor private static func writeBitmap(_ host: NSView, name: String) throws {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "Could not render pane animation") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw TestFailure(description: "Could not encode pane animation") }
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }
}
