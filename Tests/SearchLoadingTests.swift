import AppKit
import SwiftUI
import WebKit

@MainActor private final class SearchLoadingHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class SearchLoadingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    var mouseEvents = 0
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseUp { mouseEvents += 1 }
        super.sendEvent(event)
    }
}

/// Removing BrowserRootView's loading binding, replacing the persistent address
/// field, or covering the contracted Search target must fail this native test.
@main enum SearchLoadingTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count > 1, let port = Int(CommandLine.arguments[1]),
                          let base = URL(string: "http://127.0.0.1:\(port)") else {
                        throw TestFailure(description: "Expected isolated loopback fixture port")
                    }
                    try await verify(base: base)
                    print("PASS: Search owns loading feedback; contraction, immediate native input, persistent field, stop, completion, failure and tab switching")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func verify(base: URL) async throws {
        try require(SearchSiteLabel.host(for: "https://docs.example.net:8443/a?q=b") == "docs.example.net",
                    "The collapsed search label must show the current host without paths or queries")
        try require(SearchSiteLabel.host(for: "file:///tmp/example") == nil && SearchSiteLabel.host(for: "") == nil,
                    "A blank or non-web page must not show a misleading website label")
        let fixture = try await Fixture()
        defer { fixture.close() }
        let model = fixture.model
        guard let original = field(in: fixture.host) else {
            throw TestFailure(description: "The native address field must be mounted before loading")
        }
        let originalWidth = original.bounds.width
        let originalFont = original.font?.pointSize
        try require(originalWidth > 350 && original.currentEditor() == nil,
                    "Collapsed Search must retain its real expanded native field width without taking focus")

        model.navigate(base.appendingPathComponent("slow-document").appending(queryItems: [.init(name: "case", value: "stop")]))
        try await wait("The real main-document navigation must report loading") { model.loading }
        await settle(350)
        guard let cue = probe("search-loading-cue", in: fixture.host) else {
            throw TestFailure(description: "Loading feedback must appear at Search rather than only at the content edge")
        }
        guard let shell = probe("search-shell", in: fixture.host) else {
            throw TestFailure(description: "The actual Search shell must expose its native layout")
        }
        let cueFrame = frame(cue, in: fixture.host)
        let shellFrame = frame(shell, in: fixture.host)
        try require(abs(shellFrame.width - 44) < 1 && abs(shellFrame.height - 36) < 1,
                    "Loading must contract the collapsed Search shell to its small clickable capsule: \(shellFrame)")
        try require(abs(cueFrame.midX - shellFrame.midX) < 1 && abs(cueFrame.midY - shellFrame.midY) < 1 && cueFrame.width <= 22,
                    "The small loading cue must sit inside Search at the toolbar location")
        try require(field(in: fixture.host) === original && abs(original.bounds.width - originalWidth) < 1 && original.font?.pointSize == originalFont,
                    "Loading contraction must retain the full-size native address field and typography")

        let started = ProcessInfo.processInfo.systemUptime
        try await click(at: NSPoint(x: shellFrame.midX, y: shellFrame.midY), fixture: fixture)
        try await wait("Search must open and focus its native field during loading", timeout: 0.15) {
            model.searchExpanded && original.currentEditor() != nil
        }
        try require(ProcessInfo.processInfo.systemUptime - started < 0.25,
                    "Opening and native focus must not wait for the Search movement to finish")
        guard let editor = original.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Expected the native Search editor during expansion")
        }
        editor.insertText("draft during loading", replacementRange: NSRange(location: NSNotFound, length: 0))
        model.progress = 0.65
        await settle(350)
        try require(model.searchText == "draft during loading" && field(in: fixture.host) === original && original.currentEditor() === editor,
                    "Progress changes must preserve the user's draft and native focus")
        guard let expandedShell = probe("search-shell", in: fixture.host),
              let expandedCue = probe("search-loading-cue", in: fixture.host) else {
            throw TestFailure(description: "Expanded Search must retain its small loading cue")
        }
        let expandedFrame = frame(expandedShell, in: fixture.host)
        let expandedCueFrame = frame(expandedCue, in: fixture.host)
        try require(abs(expandedFrame.width - 560) < 1 && abs(expandedFrame.height - 64) < 1 &&
                    abs(expandedCueFrame.midX - expandedFrame.minX - 29.5) < 2,
                    "Expanded Search must keep its real width and use the existing search-icon position")

        model.reloadOrStop()
        try await wait("Stop must clear model loading") { !model.loading }
        await settle(100)
        try require(probe("search-loading-cue", in: fixture.host) == nil && field(in: fixture.host) === original &&
                    original.currentEditor() === editor && model.searchText == "draft during loading",
                    "Stopping must clear the cue without rebuilding, blurring or replacing the draft")
        model.dismissSearch()
        _ = fixture.window.makeFirstResponder(nil)
        await settle(350)
        try require(abs(frame(shell, in: fixture.host).width - 154) < 1,
                    "Stopped collapsed Search must return to its normal usable width")

        model.navigate(base.appendingPathComponent("slow-document").appending(queryItems: [.init(name: "case", value: "complete")]))
        try await wait("Completion fixture must start loading") { model.loading }
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) != nil, "Every loading document must show the Search cue")
        try await wait("Finished document must clear loading", timeout: 5) { !model.loading }
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) == nil && field(in: fixture.host) === original,
                    "Completion must clear loading feedback and retain Search's native field")

        model.navigate(base.appendingPathComponent("slow-document").appending(queryItems: [.init(name: "case", value: "switch")]))
        try await wait("Switch fixture must start loading") { model.loading }
        await settle(350)
        model.activatePage("B")
        try await wait("A settled tab must not inherit the other tab's loading state") { !model.loading }
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) == nil && field(in: fixture.host) === original,
                    "Switching to an idle page must clear the cue while retaining the shared native field")
        model.navigate(base.appendingPathComponent("disconnect"))
        try await wait("A failed document must clear loading and report its page error", timeout: 5) { !model.loading && model.pageError != nil }
        await settle(100)
        try require(probe("search-loading-cue", in: fixture.host) == nil,
                    "A failed document must not leave a stale Search loading cue")

        // Published progress is untrusted presentation input. Neither layout
        // nor accessibility percentage conversion may trap on a nonfinite value.
        for progress in [Double.nan, .infinity, -.infinity, -0.5, 1.5] {
            model.progress = progress
            model.loading = true
            await settle(35)
            try require(probe("search-loading-cue", in: fixture.host) != nil && field(in: fixture.host) === original,
                        "Invalid or out-of-range progress must still produce a safe Search loading state")
        }
        model.loading = false
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) == nil,
                    "An idle model must remove the cue even when its last progress value was invalid")

        var preferences = model.preferences
        preferences.theme = "light"
        preferences.appearance.animateSearchField = false
        model.updatePreferences(preferences)
        guard let page = model.webView(for: model.activeID) else {
            throw TestFailure(description: "Expected a live WebKit page to check search appearance")
        }
        fixture.window.center()
        fixture.window.orderFrontRegardless()
        // A site's viewport and advertised toolbar color can differ. Expanding
        // Search must keep the same contrast as the collapsed field.
        page.loadHTMLString("""
            <meta name="theme-color" content="#eeeeee">
            <style>html, body { background: #080808; color: #fff; }</style>
            <body>Dark viewport with a light toolbar</body>
            """, baseURL: base)
        try await wait("WebKit must publish the document's light toolbar color") {
            model.pageThemeColor?.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.9 && !model.loading
        }
        _ = try await page.evaluateJavaScript("document.readyState")
        await settle(250)
        let lightText = NSColor(AerPalette(.light, neutral: true).ink)
        try await wait("The collapsed field must be ready") {
            abs(frame(shell, in: fixture.host).width - 154) < 1
        }
        model.openSearch()
        try await wait("Search must immediately focus the same native field on the themed page", timeout: 0.2) {
            original.currentEditor() != nil && abs(frame(shell, in: fixture.host).width - 560) < 1
        }
        try require(original.textColor == lightText, "Search must open using the current site's light toolbar palette")
        await settle(450)
        try require(original.textColor == lightText && field(in: fixture.host) === original && original.currentEditor() != nil,
                    "The site's palette and native focus must stay stable after Search opens")
    }

    @MainActor private static func probe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }

    @MainActor private static func field(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    @MainActor private static func frame(_ view: NSView, in host: NSView) -> NSRect {
        host.layoutSubtreeIfNeeded()
        return view.convert(view.bounds, to: host)
    }

    @MainActor private static func click(at point: NSPoint, fixture: Fixture) async throws {
        let location = fixture.host.convert(point, to: nil)
        let ticket = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
        var delivered = false
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                                           context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime + 0.001, windowNumber: fixture.window.windowNumber,
                                         context: nil, eventNumber: 2, clickCount: 1, pressure: 0),
              let barrier = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                                               context: nil, subtype: 0, data1: ticket, data2: 0),
              let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined, handler: { event in
                  if event.data1 == ticket { delivered = true; return nil }
                  return event
              }) else { throw TestFailure(description: "Cannot construct native Search click and queue barrier") }
        defer { NSEvent.removeMonitor(monitor) }
        let before = fixture.window.mouseEvents
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        NSApp.postEvent(barrier, atStart: false)
        try await wait("Native queued Search input must be delivered before inspection", timeout: 1) { delivered }
        try require(fixture.window.mouseEvents == before + 2, "The isolated window must receive both native click events")
    }

    @MainActor private static func wait(_ message: String, timeout: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return }
            await settle(5)
        }
        throw TestFailure(description: message)
    }

    @MainActor private static func settle(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }

    @MainActor private final class Fixture {
        let folder: URL
        let model: BrowserModel
        let host: SearchLoadingHost
        let window: SearchLoadingWindow

        init() async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-search-loading-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")), websiteDataStore: .nonPersistent())
            await model.restore()
            model.pages = [PageRecord(id: "A", title: "First local page", url: "about:blank"),
                           PageRecord(id: "B", title: "Second local page", url: "about:blank")]
            let fixtureModel = model
            model.activatePage("B")
            try await SearchLoadingTests.wait("Second local page must settle") { !fixtureModel.loading }
            model.activatePage("A")
            try await SearchLoadingTests.wait("First local page must settle") { !fixtureModel.loading }
            host = SearchLoadingHost(rootView: BrowserRootView(model: model))
            window = SearchLoadingWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 720),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            await SearchLoadingTests.settle(350)
            host.layoutSubtreeIfNeeded()
        }

        func close() {
            model.shutdown()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
