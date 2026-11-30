import AppKit
import Foundation
import WebKit
import Darwin

/// Losing the opener ID on tab close must fail the first check. Rejecting
/// top-level blob URLs must fail either generated-document preview check.
/// Replacing WebKit's related configuration must fail the local auth callback.
@main struct WebsitePopupTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard (3...4).contains(CommandLine.arguments.count),
                          let appPort = Int(CommandLine.arguments[1]), (1...65535).contains(appPort),
                          let providerPort = Int(CommandLine.arguments[2]), (1...65535).contains(providerPort),
                          appPort != providerPort else {
                        throw TestFailure(description: "Two distinct loopback fixture ports required")
                    }
                    let selection = CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : "--all"
                    try require(["--all", "--focus", "--blob-popup", "--blob-same", "--auth"].contains(selection),
                                "Unknown website popup regression selection")
                    for privateMode in [false, true] {
                        try await run(appPort: appPort, providerPort: providerPort,
                                      privateMode: privateMode, selection: selection)
                    }
                    print("PASS: selected ordinary/private website popup compatibility checks")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run(appPort: Int, providerPort: Int, privateMode: Bool,
                                        selection: String) async throws {
        let store = CoreStore(inMemory: ())
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(),
                                 isPrivate: privateMode)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 560),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "aer isolated website popup checks"
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            model.shutdown()
        }
        await model.restore()
        let mode = privateMode ? "private" : "regular"
        if selection == "--all" || selection == "--focus" {
            try await focusReturn(model, window: window, port: appPort)
            print("PASS: \(mode) popup window.close returns to its non-last opener")
        }
        if selection == "--all" || selection == "--blob-popup" {
            try await blobPopup(model, store: store, window: window, port: appPort)
            print("PASS: \(mode) native click window.open(blob) displays generated HTML")
        }
        if selection == "--all" || selection == "--blob-same" {
            try await samePageBlob(model, window: window, port: appPort)
            print("PASS: \(mode) native blob link displays generated HTML in its existing tab")
        }
        if selection == "--all" || selection == "--auth" {
            try await authCallback(model, window: window, appPort: appPort, providerPort: providerPort)
            print("PASS: \(mode) two-origin auth redirect retains cookies, opener messaging and return focus")
        }
    }

    @MainActor private static func openFixture(_ model: BrowserModel, window: NSWindow, port: Int) async throws -> WKWebView {
        model.navigate(try fixtureURL(port, path: "/app/opener"))
        guard let view = model.webView(for: model.activeID) else {
            throw TestFailure(description: "The loopback opener must create a native view")
        }
        mount(view, in: window)
        try await ready(view, title: "Website popup opener")
        try require(!view.configuration.websiteDataStore.isPersistent,
                    "Every website compatibility fixture must use nonpersistent storage")
        return view
    }

    @MainActor private static func makeNonLastOpener(_ model: BrowserModel, view: WKWebView,
                                                     window: NSWindow) throws -> String {
        let openerID = model.activeID
        model.newPage()
        let unrelatedID = model.activeID
        model.activatePage(openerID)
        mount(view, in: window)
        try require(model.pages.last?.id == unrelatedID && model.activeID == openerID,
                    "The opener must precede an unrelated tab so adjacent-tab fallback cannot pass")
        return openerID
    }

    @MainActor private static func focusReturn(_ model: BrowserModel, window: NSWindow, port: Int) async throws {
        let opener = try await openFixture(model, window: window, port: port)
        let openerID = try makeNonLastOpener(model, view: opener, window: window)
        let count = model.pages.count
        try await click("focus-open", in: opener)
        let popup = try await openedPopup(model, openerID: openerID, previousCount: count)
        mount(popup, in: window)
        try await ready(popup, title: "Closable popup")
        try await click("close-popup", in: popup)
        try await wait("The popup's native close click must remove only its own tab") { model.pages.count == count }
        try require(model.activeID == openerID,
                    "Closing a website popup must return to its opener, even when an unrelated tab follows the opener")
        try require(model.webView(for: openerID) === opener,
                    "Returning from a popup must retain the opener's native document")
        mount(opener, in: window)
    }

    @MainActor private static func blobPopup(_ model: BrowserModel, store: CoreStore,
                                            window: NSWindow, port: Int) async throws {
        let opener = try await openFixture(model, window: window, port: port)
        let openerID = model.activeID
        let count = model.pages.count
        try await click("blob-open", in: opener)
        let popup = try await openedPopup(model, openerID: openerID, previousCount: count)
        let popupID = model.activeID
        mount(popup, in: window)
        try await ready(popup, title: "Blob popup preview")
        let text = try await popup.evaluateJavaScript("document.getElementById('blob-sentinel')?.textContent") as? String
        try require(popup.url?.scheme == "blob" && text == "popup-preview-sentinel" && !model.isNewPage,
                    "A generated blob preview must display its real HTML document in a usable tab")
        try require(model.webView(for: openerID) === opener &&
                    popup.configuration.websiteDataStore === opener.configuration.websiteDataStore,
                    "A blob popup must preserve its opener and related website store")
        try require(model.currentPageLink == nil && model.activePage?.url == "about:blank",
                    "A temporary blob document must not expose a stale share link or persist its session-only token")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(!snapshot.pages.contains { $0.url.hasPrefix("blob:") } &&
                    !snapshot.history.contains { $0.url.hasPrefix("blob:") },
                    "Generated-document tokens must not enter durable session metadata or browsing history")
        model.closePage(popupID)
        model.activatePage(openerID)
        mount(opener, in: window)
    }

    @MainActor private static func samePageBlob(_ model: BrowserModel, window: NSWindow, port: Int) async throws {
        let view = try await openFixture(model, window: window, port: port)
        let id = model.activeID
        let count = model.pages.count
        try await click("blob-same", in: view)
        try await ready(view, title: "Blob same-tab preview")
        let text = try await view.evaluateJavaScript("document.getElementById('blob-sentinel')?.textContent") as? String
        try require(view.url?.scheme == "blob" && text == "same-tab-preview-sentinel" &&
                    model.pages.count == count && model.activeID == id && model.webView(for: id) === view,
                    "An ordinary link to generated blob HTML must display in the existing native tab")
        try require(model.currentPageLink == nil,
                    "Copy link must not silently share the previous HTTP page for a generated preview")
    }

    @MainActor private static func authCallback(_ model: BrowserModel, window: NSWindow,
                                                appPort: Int, providerPort: Int) async throws {
        let opener = try await openFixture(model, window: window, port: appPort)
        let openerID = try makeNonLastOpener(model, view: opener, window: window)
        let count = model.pages.count
        try await click("auth-open", in: opener)
        let popup = try await openedPopup(model, openerID: openerID, previousCount: count)
        mount(popup, in: window)
        try await ready(popup, title: "Provider sign-in fixture")
        try require(popup.url?.port == providerPort && opener.url?.port == appPort,
                    "The simulated provider must use a distinct origin from its application")
        let hasOpener = try await popup.evaluateJavaScript("window.opener !== null") as? Bool
        try require(hasOpener == true && popup.configuration.websiteDataStore === opener.configuration.websiteDataStore,
                    "The cross-origin sign-in popup must retain WebKit's opener relationship and session store")
        try await click("auth-complete", in: popup)
        try await wait("The auth callback's window.close must remove its popup tab") { model.pages.count == count }
        try await ready(opener, title: "Signed in fixture")
        let received = try await opener.evaluateJavaScript("window.authResult") as? String
        try require(received == "local-fixture-code",
                    "The callback must deliver its validated postMessage to the original opener")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(from: fixtureURL(appPort, path: "/requests"))
        let records = try JSONDecoder().decode(AuthRequests.self, from: data)
        try require(records.providerCompletions.last?.cookie.contains("aer_provider_session=provider-session-sentinel") == true,
                    "The provider redirect must keep its HTTP-only sign-in cookie")
        try require(records.appCallbacks.last?.cookie.contains("aer_app_session=app-session-sentinel") == true &&
                    records.appCallbacks.last?.cookie.contains("aer_provider_session=") == false,
                    "The application callback must retain its own HTTP-only session with cookie path boundaries intact")
        try require(model.activeID == openerID && model.webView(for: openerID) === opener,
                    "Finishing popup sign-in must return to the original non-last opener without recreating its document")
        mount(opener, in: window)
    }

    @MainActor private static func openedPopup(_ model: BrowserModel, openerID: String,
                                               previousCount: Int) async throws -> WKWebView {
        try await wait("A native website click must create exactly one active popup tab") {
            model.pages.count == previousCount + 1 && model.activeID != openerID
        }
        guard let popup = model.webView(for: model.activeID) else {
            throw TestFailure(description: "The new popup tab must own a native WebView")
        }
        return popup
    }

    @MainActor private static func mount(_ view: WKWebView, in window: NSWindow) {
        window.contentView = view
        view.autoresizingMask = [.width, .height]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(view)
        view.layoutSubtreeIfNeeded()
    }

    @MainActor private static func click(_ id: String, in view: WKWebView) async throws {
        guard let window = view.window,
              let rect = try await view.evaluateJavaScript("(()=>{const element=document.getElementById('\(id)'); element.scrollIntoView(); const r=element.getBoundingClientRect(); return {x:r.x+r.width/2,y:r.y+r.height/2};})()") as? [String: Double],
              let x = rect["x"], let y = rect["y"] else {
            throw TestFailure(description: "Native click requires a mounted loopback fixture element: \(id)")
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(view)
        try await wait("The fixture window must receive the next trusted native click") { window.isKeyWindow }
        let point = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
        let location = view.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                            timestamp: timestamp, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                          timestamp: timestamp + 0.001, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not create isolated native mouse events")
        }
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
    }

    @MainActor private static func ready(_ view: WKWebView, title: String) async throws {
        try await wait("Expected document '\(title)' to load; last observed title '\(view.title ?? "<none>")'") {
            view.title == title && !view.isLoading
        }
    }

    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: description)
    }

    private static func fixtureURL(_ port: Int, path: String) throws -> URL {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw TestFailure(description: "Invalid loopback fixture URL")
        }
        return url
    }
}

private struct AuthRequests: Decodable {
    let providerCompletions: [CookieRequest]
    let appCallbacks: [CookieRequest]
}

private struct CookieRequest: Decodable {
    let cookie: String
}
