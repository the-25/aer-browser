import AppKit
import SwiftUI
import WebKit

@MainActor private final class SplitDragFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@main struct SplitDragIntegrationTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = SplitDragTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try await run()
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-split-drag-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = [PageRecord(id: "A", title: "Site A", url: "about:blank"),
                       PageRecord(id: "B", title: "Site B", url: "about:blank")]
        model.activeID = "A"
        let withoutAnimation = ProcessInfo.processInfo.arguments.contains("--without-animation")
        let host = NSHostingView(rootView: BrowserRootView(model: model)
            .transaction { if withoutAnimation { $0.disablesAnimations = true; $0.animation = nil } })
        let window = SplitDragFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let inputDeadline = ContinuousClock.now + .seconds(3)
        while (!NSApp.isActive || !window.isKeyWindow), ContinuousClock.now < inputDeadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        try require(NSApp.isActive && window.isKeyWindow,
                    "The native split fixture must own keyboard input before sending events")
        await settle(host)
        await settle(host)
        try require(mountedViews(in: host).count == 1, "Root starts with only its selected site mounted")

        // The straight downward gesture crosses the actual native WKWebView.
        // SwiftUI alone previously lost this sequence at the web-content edge.
        try await drag(from: tabPoint("B", in: host), to: NSPoint(x: 500, y: 260), host: host, window: window,
                       capturePreview: "split-drag-preview")
        await settle(host)
        try require(model.visiblePageIDs == ["A", "B"] && model.splitLayout?.rootFraction == 0.5 && model.activeID == "A",
                    "A real row-to-WebKit drag must place B beside A without selecting B: \(model.visiblePageIDs), \(String(describing: model.splitLayout)), active=\(model.activeID)")
        try writeBitmap(host, named: "split-groups-preview")
        let views = mountedViews(in: host)
        try require(views.count == 2 && Set(views.map(ObjectIdentifier.init)).count == 2,
                    "The complete root must mount exactly two distinct live native sites")
        guard let first = model.webView(for: "A") else { throw TestFailure(description: "Placed A must retain a live native site") }
        for id in ["B", "A"] {
            guard let label = layoutProbe(NSUserInterfaceItemIdentifier("aer-layout-tab-pane-" + id), in: host) else {
                throw TestFailure(description: "Missing half of split tab: " + id)
            }
            let frame = label.convert(label.bounds, to: host)
            let point = CGPoint(x: frame.midX, y: frame.midY)
            try send(.leftMouseDown, at: point, host: host, window: window)
            try send(.leftMouseUp, at: point, host: host, window: window)
            await settle(host)
            try require(model.activeID == id && model.visiblePageIDs == ["A", "B"] &&
                        Set(mountedViews(in: host).map(ObjectIdentifier.init)) == Set(views.map(ObjectIdentifier.init)),
                        "Selecting either half must focus its page and preserve both live web views")
        }
        try require(window.makeFirstResponder(first), "The offscreen fixture must start with a native page responder")
        guard let second = model.webView(for: "B") else { throw TestFailure(description: "Placed B must retain a live native site") }
        let deadline = ContinuousClock.now + .seconds(3)
        while second.isLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(15)) }
        _ = try await second.evaluateJavaScript("""
            document.body.innerHTML = '<input id="editor" style="position:fixed;left:20px;top:80px;width:220px;height:40px;font-size:20px">';
            document.body.style.margin = '0';
            """ )
        let inputPoint = NSPoint(x: 100, y: second.isFlipped ? 100 : second.bounds.height - 100)
        let rootPoint = second.convert(inputPoint, to: host)
        let hit = host.hitTest(host.superview.map { host.convert(rootPoint, to: $0) } ?? rootPoint)
        try require(hit === second || hit?.isDescendant(of: second) == true, "The input click must hit B's native content")
        try send(.leftMouseDown, at: rootPoint, host: host, window: window)
        try send(.leftMouseUp, at: rootPoint, host: host, window: window)
        await settle(host)
        try require(model.activeID == "B", "Clicking the newly placed native pane must focus its chrome state")
        let focused = try await second.evaluateJavaScript("document.activeElement && document.activeElement.id") as? String
        try require(focused == "editor", "Root's active-page update must preserve the clicked DOM input focus: \(focused ?? "nil"), key=\(window.isKeyWindow), responder=\(String(describing: window.firstResponder))")
        guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) else {
            throw TestFailure(description: "Could not construct the isolated native typing event")
        }
        window.sendEvent(key)
        await settle(host)
        let typed = try await second.evaluateJavaScript("document.getElementById('editor').value") as? String
        try require(typed == "x", "The clicked DOM caret must still accept native typing after root focus updates: \(typed ?? "nil")")

        let beforeOwnDrop = model.splitLayout
        try await drag(from: tabPoint("A", in: host), to: NSPoint(x: 620, y: 260), host: host, window: window)
        await settle(host)
        try require(model.splitLayout == beforeOwnDrop && model.visiblePageIDs == ["A", "B"] && model.activeID == "B",
                    "Dragging a common header onto its own pane must preserve the complete arrangement and focus")

        model.pages += [PageRecord(id: "C", title: "Site C", url: "about:blank"),
                        PageRecord(id: "D", title: "Site D", url: "about:blank")]
        await settle(host)
        try await drag(from: tabPoint("C", in: host), to: NSPoint(x: 525, y: 120), host: host, window: window)
        await settle(host)
        try require(model.visiblePageIDs == ["A", "C", "B"] && mountedViews(in: host).count == 3,
                    "Dropping C at the top of B must retain A and mount a third page")
        try await drag(from: tabPoint("D", in: host), to: NSPoint(x: 170, y: 470), host: host, window: window)
        await settle(host)
        try require(model.visiblePageIDs == ["A", "D", "C", "B"] && mountedViews(in: host).count == 4,
                    "Dropping D below inactive A must target that pane without replacing the others")
        let content = CGRect(x: 0, y: 96, width: 700, height: 404)
        for axis in [SplitAxis.horizontal, .vertical] {
            guard let divider = model.splitGeometry(in: content).dividers.first(where: { $0.axis == axis }) else {
                throw TestFailure(description: "The four-pane fixture must have both divider directions")
            }
            let start = CGPoint(x: divider.frame.midX, y: divider.frame.midY)
            let end = CGPoint(x: start.x + (axis == .horizontal ? 30 : 0), y: start.y + (axis == .vertical ? 30 : 0))
            let startHit = host.hitTest(host.superview.map { host.convert(start, to: $0) } ?? start)
            try await drag(from: start, to: end, host: host, window: window)
            await settle(host)
            let changed = model.splitGeometry(in: content).dividers.first(where: { $0.id == divider.id })
            try require(changed != nil && abs(changed!.fraction - divider.fraction) > 0.01,
                        "A native divider drag must resize along its own axis: axis=\(axis), id=\(divider.id), old=\(divider.fraction), new=\(String(describing: changed?.fraction)), key=\(window.isKeyWindow), hit=\(startHit.map { String(reflecting: type(of: $0)) } ?? "nil")")
        }
        let keptInput = try await second.evaluateJavaScript("document.getElementById('editor').value") as? String
        try require(keptInput == "x", "Adding and resizing panes must preserve B's live DOM input")
        guard let topView = model.webView(for: "C"),
              let topFrame = model.splitGeometry(in: content).pages.first(where: { $0.id == "C" })?.frame else {
            throw TestFailure(description: "The top pane must remain visible")
        }
        _ = try await topView.evaluateJavaScript("document.body.innerHTML = '<input id=topeditor style=position:fixed;left:10px;top:10px;width:120px;height:40px>'; ")
        await settle(host)
        let topInput = CGPoint(x: topFrame.minX + 40, y: topFrame.minY + 35)
        try send(.leftMouseDown, at: topInput, host: host, window: window)
        try send(.leftMouseUp, at: topInput, host: host, window: window)
        await settle(host)
        try require(model.activeID == "C", "A native click in a top pane must focus that exact page")
        window.sendEvent(key)
        await settle(host)
        let topTyped = try await topView.evaluateJavaScript("document.getElementById('topeditor').value") as? String
        let topFocused = try await topView.evaluateJavaScript("document.activeElement && document.activeElement.id") as? String
        try require(topTyped == "x", "The top pane's DOM input must accept typing after focusing its chrome: value=\(topTyped ?? "nil"), DOM focus=\(topFocused ?? "nil"), responder=\(String(describing: window.firstResponder))")

        let returningInputPoint = NSPoint(x: 100, y: second.isFlipped ? 100 : second.bounds.height - 100)
        let returningRootPoint = second.convert(returningInputPoint, to: host)
        try send(.leftMouseDown, at: returningRootPoint, host: host, window: window)
        try send(.leftMouseUp, at: returningRootPoint, host: host, window: window)
        await settle(host)
        try require(model.activeID == "B", "Clicking B's physical pane must select it inside the common tab")
        let headerPoint = try tabPoint("A", in: host)
        try send(.leftMouseDown, at: headerPoint, host: host, window: window)
        try send(.leftMouseUp, at: headerPoint, host: host, window: window)
        await settle(host)
        try require(model.activeID == "B", "Clicking the common header must preserve its remembered physical pane focus")
        window.sendEvent(key)
        await settle(host)
        let switchedInput = try await second.evaluateJavaScript("document.getElementById('editor').value") as? String
        let untouchedTop = try await topView.evaluateJavaScript("document.getElementById('topeditor').value") as? String
        try require(switchedInput == "xx" && untouchedTop == "x",
                    "The common tab must retain native typing in its focused pane")

        let focusedBeforeExit = model.activeID
        try send(.leftMouseDown, at: NSPoint(x: 19, y: 115), host: host, window: window)
        try send(.leftMouseUp, at: NSPoint(x: 19, y: 115), host: host, window: window)
        await settle(host)
        try require(model.splitLayout == nil && model.activeID == focusedBeforeExit,
                    "The visible Exit control must leave split without focusing the page beneath it")
        model.activatePage("A")
        await settle(host)
        try await drag(from: tabPoint("B", in: host), to: tabPoint("A", in: host, leading: true), host: host, window: window,
                       capturePreview: "tab-drag-preview")
        await settle(host)
        try require(model.pages.map(\.id) == ["B", "A", "C", "D"] && model.activeID == "A" && model.splitLayout == nil,
                    "The native fallback and SwiftUI end callback must produce one ordinary row reorder without switching pages")
        print("PASS: native tab drags create four targeted panes, both divider axes resize, DOM input survives, ordinary row reorder commits once")

        guard let live = model.webView(for: "A") else { throw TestFailure(description: "Active native page required before changing tab layout") }
        for layout in [TabLayout.right, .icons, .left] {
            var preferences = model.preferences
            preferences.appearance.tabLayout = layout
            model.updatePreferences(preferences)
            await settle(host)
            try require(model.activeID == "A" && mountedViews(in: host).contains(where: { $0 === live }),
                        "Switching tab layout must keep the active WebKit page mounted")
        }
        // The outgoing icon rail can still have probes while the left sidebar settles.
        let sidebarDeadline = ContinuousClock.now + .seconds(2)
        var previous: [NSPoint] = []
        var stable = 0
        repeat {
            await settle(host)
            let points = try ["B", "D"].map { try tabPoint($0, in: host) }
            stable = points == previous && points.allSatisfy { host.bounds.contains($0) && $0.x < host.bounds.midX }
                ? stable + 1 : 0
            previous = points
        } while stable < 2 && ContinuousClock.now < sidebarDeadline
        try require(stable == 2, "Left sidebar tab positions must settle before dragging: \(previous)")
        let firstTab = try tabPoint("B", in: host)
        let beforeFirst = NSPoint(x: firstTab.x, y: firstTab.y + (host.isFlipped ? -9 : 9))
        try await drag(from: tabPoint("D", in: host), to: beforeFirst, host: host, window: window)
        await settle(host)
        try require(model.pages.map(\.id) == ["D", "B", "A", "C"] && model.activeID == "A",
                    "A native sidebar drag must reorder along the vertical axis without selecting the dragged tab: \(model.pages.map(\.id)), active=\(String(describing: model.activeID)), key=\(window.isKeyWindow), points=\(previous)")
        print("PASS: all sidebar layouts retain the active native page, and a native vertical drag reorders tabs")
    }

    @MainActor private static func tabPoint(_ id: String, in host: NSView, leading: Bool = false) throws -> NSPoint {
        let name = NSUserInterfaceItemIdentifier("aer-layout-tab-select-" + id)
        guard let probe = layoutProbe(name, in: host) else {
            throw TestFailure(description: "Missing common-tab layout probe for \(id); compile the fixture with AER_LAYOUT_TESTING")
        }
        let frame = probe.convert(probe.bounds, to: host)
        try require(frame.width > 0 && frame.height > 0, "A native tab gesture must start inside its current visible header")
        return NSPoint(x: leading ? frame.minX + 4 : frame.midX, y: frame.midY)
    }

    @MainActor private static func layoutProbe(_ name: NSUserInterfaceItemIdentifier, in view: NSView) -> NSView? {
        if view.identifier == name { return view }
        for child in view.subviews {
            if let probe = layoutProbe(name, in: child) { return probe }
        }
        return nil
    }

    @MainActor private static func drag(from start: NSPoint, to end: NSPoint, host: NSView, window: NSWindow,
                                       capturePreview: String? = nil) async throws {
        try send(.leftMouseDown, at: start, host: host, window: window)
        for index in 1...6 {
            let fraction = Double(index) / 6
            try send(.leftMouseDragged, at: NSPoint(x: start.x + (end.x - start.x) * fraction,
                                                 y: start.y + (end.y - start.y) * fraction), host: host, window: window)
            try? await Task.sleep(for: .milliseconds(12))
            if let capturePreview, index == 6 {
                await settle(host)
                let glyph = layoutProbe(NSUserInterfaceItemIdentifier("aer-layout-split-drag-glyph"), in: host)
                try require((glyph != nil) == (capturePreview == "split-drag-preview"),
                            "Only a split drop should show a layout glyph on the lifted tab")
                try writeBitmap(host, named: capturePreview)
            }
        }
        try send(.leftMouseUp, at: end, host: host, window: window)
    }

    @MainActor private static func writeBitmap(_ host: NSView, named name: String) throws {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw TestFailure(description: "Could not render the mounted tab drag preview")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Could not encode the mounted tab drag preview")
        }
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/tests", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = name + (ProcessInfo.processInfo.arguments.contains("--without-animation") ? "-without-animation.png" : ".png")
        try png.write(to: directory.appendingPathComponent(filename))
    }

    @MainActor private static func send(_ type: NSEvent.EventType, at point: NSPoint, host: NSView, window: NSWindow) throws {
        guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            throw TestFailure(description: "Could not construct native root drag event")
        }
        NSApplication.shared.sendEvent(event)
    }

    @MainActor private static func mountedViews(in view: NSView) -> [WKWebView] {
        if let webView = view as? WKWebView { return [webView] }
        return view.subviews.flatMap { mountedViews(in: $0) }
    }

    @MainActor private static func settle(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: bitmap) }
    }
}

@MainActor private final class SplitDragTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await SplitDragIntegrationTests.runChecks() }
    }
}
