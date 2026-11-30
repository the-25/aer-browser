import AppKit
import SwiftUI
import WebKit

@MainActor private final class SearchFixtureHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
@MainActor private final class SearchFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    var mouseEvents = 0
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseUp { mouseEvents += 1 }
        super.sendEvent(event)
    }
}
@MainActor private final class SearchRouteProbe: NSObject, WKNavigationDelegate {
    var requested: URL?
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, ["http", "https"].contains(url.scheme ?? "") { requested = url }
        decisionHandler(.cancel)
    }
}
@main struct WelcomeSearchIntegrationTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); exit(EXIT_SUCCESS) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }
    @MainActor private static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-welcome-search-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (width, height, language) in [(700.0, 500.0, "en"), (1160.0, 780.0, "ru")] {
            let store = CoreStore(databaseURL: folder.appendingPathComponent("\(language).sqlite3"))
            let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
            await model.restore()
            // Mount only about:blank; the current Google URL is fixture metadata.
            // A navigation delegate cancels the later real submit before any request.
            model.pages[0].url = "about:blank"
            guard let page = model.webView(for: model.activeID) else { throw TestFailure(description: "Fixture did not mount its local WebView") }
            let route = SearchRouteProbe()
            page.navigationDelegate = route
            let currentID = model.activeID
            let currentURL = "https://www.google.com/search?q=existing"
            model.pages[0].url = currentURL
            model.pages[0].title = "An existing Google result"
            model.searchText = currentURL
            var preferences = model.preferences
            preferences.language = language
            model.updatePreferences(preferences)
            model.showWelcome()
            let host = SearchFixtureHost(rootView: BrowserRootView(model: model))
            let window = SearchFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height),
                                             styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            await settle()
            try await advance(in: window)
            render(host)
            // These are the rendered search-card centers at the fixture's
            // minimum size, shifted with the centered viewport at larger size.
            // Offscreen SwiftUI keeps stale native focus views during transitions.
            let engineFrames = [NSRect(x: width / 2 - 280, y: height / 2 - 19.5, width: 560, height: 48),
                                NSRect(x: width / 2 - 280, y: height / 2 + 38, width: 560, height: 48)]
            try await click(NSPoint(x: engineFrames[1].midX, y: engineFrames[1].midY), in: host, window: window)
            try require(model.preferences.searchEngine == "yandex", "Native Yandex click must update the actual root/model Binding")
            try require(model.activeID == currentID && model.pages[0].url == currentURL && model.pages[0].title == "An existing Google result",
                        "Changing the engine must preserve the existing Google page")
            let saved = try await store.execute(["op": "snapshot"])
            await settle()
            try require(saved.preferences.searchEngine == "yandex" && model.preferences.searchEngine == "yandex",
                        "The storage callback must preserve the native Yandex choice")
            render(host)
            try await click(NSPoint(x: engineFrames[0].midX, y: engineFrames[0].midY), in: host, window: window)
            try require(model.preferences.searchEngine == "google", "Native Google click must remain selectable after Yandex")
            try await click(NSPoint(x: engineFrames[1].midX, y: engineFrames[1].midY), in: host, window: window)
            let latest = try await store.execute(["op": "snapshot"])
            await settle()
            try require(latest.preferences.searchEngine == "yandex" && model.preferences.searchEngine == "yandex",
                        "Alternating engine saves must retain the latest Yandex choice")
            try await click(footerPoint(in: host), in: host, window: window)
            try await click(footerPoint(in: host), in: host, window: window)
            try require(!model.welcomePresented, "The actual welcome footer must complete setup")
            let complete = try await store.execute(["op": "snapshot"])
            try require(complete.setupCompleted == true && complete.preferences.searchEngine == "yandex", "Setup completion must persist Yandex")
            // Reopen with local-only session metadata so restore never requests
            // the existing Google page represented by this fixture.
            let localPages = [PageRecord(id: currentID, title: "Local fixture", url: "about:blank")]
            let localJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(localPages))
            _ = try await store.execute(["op": "save_session", "pages": localJSON, "activeID": currentID])
            let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent())
            await reopened.restore()
            try require(reopened.preferences.searchEngine == "yandex", "Reopening must restore the selected engine")
            // Restore the fixture language after the additional model read.
            AerL10n.language = language
            model.searchText = "native fixture + search"
            model.searchEdited = true
            model.submitSearch()
            for _ in 0..<100 {
                if route.requested != nil { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let requested = route.requested
            print("ROUTE", language, requested?.absoluteString ?? "none")
            try require(requested?.host == "yandex.com" && URLComponents(url: requested!, resolvingAgainstBaseURL: false)?.queryItems?.first == URLQueryItem(name: "text", value: "native fixture + search"),
                        "The next native model submit must route to Yandex and preserve the query")
            page.stopLoading()
            reopened.closePage(reopened.activeID)
            model.closePage(currentID)
            try require(reopened.livePageCount == 0 && model.livePageCount == 0,
                        "Fixture cleanup must release both local WebViews")
            _ = try await store.execute(["op": "snapshot"])
            await settle()
            window.orderOut(nil)
            window.contentView = nil
        }
        AerL10n.language = "en"
        print("PASS: actual root welcome native Google/Yandex selection, current-page preservation, storage callbacks, setup completion/restore and cancelled Yandex query routing at 700×500 EN and 1160×780 RU")
    }
    @MainActor private static func frames(in view: NSView) -> [NSRect] {
        var values: [NSRect] = []
        func walk(_ child: NSView) {
            if child !== view { values.append(child.convert(child.bounds, to: view)) }
            for descendant in child.subviews { walk(descendant) }
        }
        walk(view)
        return values
    }
    @MainActor private static func footerPoint(in host: NSView) throws -> NSPoint {
        guard let frame = frames(in: host).filter({ abs($0.height - 38) < 0.5 && $0.width >= 120 && $0.midY > host.bounds.height - 70 }).max(by: { $0.midX < $1.midX }) else {
            throw TestFailure(description: "Welcome footer must expose native action bounds")
        }
        return NSPoint(x: frame.midX, y: frame.midY)
    }
    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: SearchFixtureWindow) async throws {
        let location = host.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: timestamp,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: timestamp + 0.001,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not construct native engine click")
        }
        let before = window.mouseEvents
        // Route the isolated mouse events directly to their window. Posting
        // through NSApp depends on desktop activation even for offscreen tests.
        window.sendEvent(down)
        window.sendEvent(up)
        await settle()
        try require(window.mouseEvents == before + 2, "The isolated window must receive both native click events")
    }
    @MainActor private static func advance(in window: NSWindow) async throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: "\r", charactersIgnoringModifiers: "\r",
                                          isARepeat: false, keyCode: 36) else {
            throw TestFailure(description: "Could not construct the native welcome advance key")
        }
        window.sendEvent(event)
        await settle()
    }
    @MainActor private static func render(_ host: NSView) {
        // Offscreen windows do not automatically redraw after SwiftUI transitions.
        // Render the current root before dispatching native search-card clicks.
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
    }
    @MainActor private static func settle() async {
        try? await Task.sleep(for: .milliseconds(320))
        await Task.yield()
    }
}
