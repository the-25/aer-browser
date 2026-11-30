import AppKit
import Foundation
import WebKit

@main struct PageZoomTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
            throw TestFailure(description: "A local navigation fixture port is required")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-zoom-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3"))
        _ = try await store.execute(["op": "site_zoom_set", "host": "127.0.0.1", "factor": 1.25])
        let records = [
            PageRecord(id: "one", title: "First", url: "http://127.0.0.1:\(port)/same-document"),
            PageRecord(id: "two", title: "Same site", url: "http://127.0.0.1:\(port)/post"),
            PageRecord(id: "other", title: "Other site", url: "http://localhost:\(port)/same-document"),
            PageRecord(id: "lazy", title: "Dormant", url: "https://never-loaded.example/")
        ]
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "one"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        guard let view = model.webView(for: "one") else { throw TestFailure(description: "Restored view missing") }
        try require(abs(view.pageZoom - 1.25) < 0.001,
                    "Restored site zoom must reach the actual WebKit view before its first document loads")
        try require(model.livePageCount == 1 && model.webView(for: "two") == nil,
                    "Restoring site zoom must leave inactive tabs lazy")
        try require(!model.canZoomPage("two") && !model.canZoomPage("missing"),
                    "Pointer zoom eligibility must not load a dormant or missing tab")
        try await wait("First local document ready") { !model.loading && view.title == "Same document result" }
        try require(model.canZoomPage && abs(model.pageZoom - 1.25) < 0.001)
        _ = try await view.evaluateJavaScript("window.zoomSentinel = 'form-value'; document.body.insertAdjacentHTML('beforeend', '<input id=zoom-draft value=unsent>')")
        model.activatePage("two")
        guard let sibling = model.webView(for: "two") else { throw TestFailure(description: "Sibling missing") }
        try await wait("Sibling ready") { !model.loading && sibling.title == "GET result" }
        try require(abs(sibling.pageZoom - 1.25) < 0.001, "A newly visited page on the same host inherits its zoom")
        model.activatePage("one")
        try require(model.placePage("two", on: .right, fraction: 0.5))
        let split = model.splitLayout
        model.navigationFailed("one", message: "Fixture navigation failure")
        try require(!model.canZoomPage("one") && model.canZoomPage("two"),
                    "Pointer zoom must check the targeted pane, independently of the active pane's error")
        model.navigationStarted("one")
        model.openSearch()
        model.searchText = "unfinished address"
        model.searchEdited = true
        let focus = model.searchFocusToken
        model.zoomIn()
        try require(abs(model.pageZoom - 1.5) < 0.001 && abs(view.pageZoom - 1.5) < 0.001 && abs(sibling.pageZoom - 1.5) < 0.001,
                    "Zoom must update all already-loaded panes on the same site")
        try require(model.livePageCount == 2 && model.webView(for: "lazy") == nil && model.splitLayout == split && model.activeID == "one",
                    "Zoom must preserve split, selection and dormant tabs")
        try require(model.searchExpanded && model.searchText == "unfinished address" && model.searchEdited && model.searchFocusToken == focus,
                    "Zoom shortcuts must preserve an address draft and focus")
        let sentinel = try await view.evaluateJavaScript("window.zoomSentinel + ':' + document.getElementById('zoom-draft').value") as? String
        try require(sentinel == "form-value:unsent" && model.webView(for: "one") === view,
                    "Changing zoom must preserve the actual document, form and native view")
        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.siteZoom["127.0.0.1"] == 1.5)

        model.newPage()
        let blank = model.activeID
        try require(!model.canZoomPage && !model.canZoomIn && !model.canZoomOut && model.pageZoom == 1,
                    "A blank tab must have no zoom control or active zoom commands")
        model.zoomIn(); model.zoomOut(); model.resetZoom()
        try require(model.livePageCount == 2 && model.isNewPage)
        model.closePage(blank)
        model.activatePage("other")
        guard let other = model.webView(for: "other") else { throw TestFailure(description: "Other site missing") }
        try await wait("Other host ready") { !model.loading && other.title == "Same document result" }
        try require(model.pageZoom == 1 && other.pageZoom == 1, "A different host must start at its own default")
        _ = try await other.evaluateJavaScript("window.defaultZoomSentinel = 'still here'")
        var preferences = model.preferences
        preferences.appearance.defaultPageZoom = 1.1
        model.updatePreferences(preferences)
        try require(model.pageZoom == 1.1 && other.pageZoom == 1.1 && view.pageZoom == 1.5 && sibling.pageZoom == 1.5,
                    "A live change to default zoom must update only pages without site overrides")
        let defaultZoomSentinel = try await other.evaluateJavaScript("window.defaultZoomSentinel") as? String
        try require(defaultZoomSentinel == "still here" && model.webView(for: "other") === other && model.webView(for: "lazy") == nil,
                    "Changing the default must preserve the current document and leave inactive tabs dormant")
        model.zoomOut()
        let actualSizeOverride = try await store.execute(["op": "snapshot"])
        try require(model.pageZoom == 1 && model.hasPageZoomOverride && actualSizeOverride.siteZoom["localhost"] == 1,
                    "100% must remain an explicit site override when the default is 110%")
        model.zoomOut()
        try require(abs(other.pageZoom - 0.9) < 0.001 && abs(view.pageZoom - 1.5) < 0.001)
        model.activatePage("one")
        model.navigate(URL(string: "http://localhost:\(port)/slow-document")!)
        try await wait("Slow provisional navigation starts") { model.loading && view.isLoading }
        model.reloadOrStop()
        try require(abs(view.pageZoom - 1.5) < 0.001 && abs(model.pageZoom - 1.5) < 0.001,
                    "Stopping before commit must retain the visible document's own site zoom")
        model.navigate(URL(string: "http://127.0.0.1:\(port)/zoom-redirect")!)
        try await wait("Redirect destination ready") { !model.loading && view.url?.host == "localhost" }
        try require(abs(view.pageZoom - 0.9) < 0.001 && abs(model.pageZoom - 0.9) < 0.001,
                    "A redirect must use the committed destination host's saved zoom")
        model.goBack()
        try await wait("Back to original host applies its own zoom") {
            !model.loading && !view.isLoading && view.url?.host == "127.0.0.1" && abs(model.pageZoom - 1.5) < 0.001
        }
        try require(abs(view.pageZoom - 1.5) < 0.001 && abs(model.pageZoom - 1.5) < 0.001,
                    "Back navigation must restore the destination site's zoom")
        model.goForward()
        try await wait("Forward to other host applies its own zoom") {
            !model.loading && !view.isLoading && view.url?.host == "localhost" && abs(model.pageZoom - 0.9) < 0.001
        }
        try require(abs(view.pageZoom - 0.9) < 0.001)
        model.reloadOrStop()
        try await wait("Reload ready") { !model.loading }
        try require(abs(view.pageZoom - 0.9) < 0.001 && model.webView(for: "one") === view)

        for _ in 0..<30 { model.zoomIn() }
        try require(model.pageZoom == 5 && view.pageZoom == 5 && other.pageZoom == 5 && !model.canZoomIn,
                    "Zoom In must stop at 500% and keep same-site views in sync")
        for _ in 0..<30 { model.zoomOut() }
        try require(model.pageZoom == 0.25 && view.pageZoom == 0.25 && !model.canZoomOut,
                    "Zoom Out must stop at 25%")
        model.welcomePresented = true
        model.zoomIn(); model.resetZoom()
        try require(model.pageZoom == 0.25 && !model.canZoomPage)
        model.welcomePresented = false
        model.panel = .settings
        model.zoomIn(); model.resetZoom()
        try require(model.pageZoom == 0.25 && !model.canZoomPage, "Settings must block page commands")
        model.panel = nil
        model.resetZoom()
        try require(view.pageZoom == 1.1 && other.pageZoom == 1.1 && model.pageZoom == 1.1,
                    "Reset must apply the global default to every loaded view on the current host")
        let reset = try await store.execute(["op": "snapshot"])
        try require(reset.siteZoom["localhost"] == nil && reset.siteZoom["127.0.0.1"] == 1.5,
                    "Reset must delete only this host's stored override")
        model.zoomIn()
        preferences = model.preferences
        preferences.appearance.defaultPageZoom = 1.25
        model.updatePreferences(preferences)
        try require(model.pageZoom == 1.25 && model.hasPageZoomOverride,
                    "A site override equal to the new default must still be explicit")
        model.resetZoom()
        let equalReset = try await store.execute(["op": "snapshot"])
        try require(!model.hasPageZoomOverride && equalReset.siteZoom["localhost"] == nil,
                    "Reset must remove a site override even at the same effective zoom")
        model.activatePage("two")
        let restored = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3")), websiteDataStore: .nonPersistent())
        // Read the queue after activation to finish the session write before opening another handle.
        _ = try await store.execute(["op": "snapshot"])
        await restored.restore()
        try require(restored.activeID == "two" && restored.splitLayout == split && restored.livePageCount == 2 &&
                    restored.webView(for: "one")?.pageZoom == 1.25 &&
                    restored.webView(for: "two")?.pageZoom == 1.5 &&
                    restored.webView(for: "lazy") == nil && restored.webView(for: "other") == nil,
                    "Reopening must restore the split panes at their respective zooms and leave hidden tabs dormant")
        try require(restored.defaultPageZoom == 1.25, "Reopening must restore the global default alongside the site overrides")
        restored.activatePage("other")
        try require(restored.webView(for: "other")?.pageZoom == 1.25,
                    "A newly loaded site without an override must get the saved default before its first document loads")
        let ipv6Store = CoreStore(databaseURL: folder.appendingPathComponent("ipv6.sqlite3"))
        _ = try await ipv6Store.execute(["op": "site_zoom_set", "host": "::192.0.2.1", "factor": 1.75])
        let ipv6Record = PageRecord(id: "ipv6", title: "IPv6", url: "http://[::192.0.2.1]:\(port)/")
        _ = try await ipv6Store.execute(["op": "save_session", "pages": try json([ipv6Record]), "activeID": "ipv6"])
        let ipv6Model = BrowserModel(store: ipv6Store, websiteDataStore: .nonPersistent())
        await ipv6Model.restore()
        try require(ipv6Model.webView(for: "ipv6")!.pageZoom == 1.75,
                    "Rust and Foundation IPv4-compatible IPv6 spellings must resolve to the same saved site")
        ipv6Model.closePage("ipv6")
        print("PASS: real WebKit zoom, per-host persistence, lazy tabs and synchronized split panes without losing forms/drafts")
        print("PASS: redirect, back/forward, reload, blank/settings/welcome guards, boundaries and per-host reset")
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    @MainActor private static func wait(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(predicate(), message)
    }
}
