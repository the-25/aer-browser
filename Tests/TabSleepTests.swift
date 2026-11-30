import AppKit
import Foundation
import WebKit

@main struct TabSleepTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
            throw TestFailure(description: "Local fixture port required")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-sleep-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var clock: TimeInterval = 0
        let base = "http://127.0.0.1:\(port)"
        let store = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let records = [PageRecord(id: "a", title: "A", url: base + "/post", pinned: true),
                       PageRecord(id: "b", title: "B", url: base + "/same-document"),
                       PageRecord(id: "lazy", title: "Unvisited", url: "https://never-loaded.invalid/")]
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), tabSleepClock: { clock })
        await model.restore()
        try await ready(model)
        try require(model.pageResourceState("a") == .loaded && model.pageResourceState("lazy") == .unloaded,
                    "Tab info distinguishes a retained renderer from a never-loaded restored page")
        let liveBeforeInfo = model.livePageCount
        for _ in 0..<20 {
            _ = model.pageResourceState("lazy")
            _ = model.pageResourceState("missing")
        }
        try require(model.livePageCount == liveBeforeInfo && model.activeID == "a" && model.pageResourceState("missing") == nil,
                    "Reading tab info must not load a lazy tab or activate anything")
        model.navigate(URL(string: base + "/same-document")!)
        try await ready(model)
        try require(model.canGoBack, "Sleep fixture must contain real back history")
        weak var original: WKWebView?
        autoreleasepool { original = model.webView(for: "a") }
        model.activatePage("b")
        try await ready(model)
        let before = model.pages
        let closedBefore = model.canReopenClosedPage
        clock = 899
        await model.sleepInactivePages()
        try require(model.livePageCount == 2 && !model.isPageSleeping("a"),
                    "An inactive page must remain alive before fifteen minutes")
        clock = 900
        await model.sleepInactivePages()
        try require(model.isPageSleeping("a") && model.livePageCount == 1,
                    "Fifteen minutes inactive must release the background page without closing its tab")
        try require(model.pageResourceState("a") == .sleeping && model.pageResourceState("b") == .loaded,
                    "Tab info reports deliberate memory release without mislabeling a retained background page")
        try require(model.pages == before && model.activeID == "b" && model.canReopenClosedPage == closedBefore,
                    "Sleep preserves tab identity/order/title/URL/pin and never adds a closed tab")
        try require(model.webView(for: "lazy") == nil && !model.isPageSleeping("lazy"),
                    "A never-opened restored page must stay lazy")
        for _ in 0..<50 where original != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(original == nil, "Discard must free the native WebView, not merely hide it")
        model.activatePage("a")
        try await ready(model)
        try require(!model.isPageSleeping("a") && model.livePageCount == 2 && model.canGoBack,
                    "Selecting a sleeping tab restores one native page with its Back/Forward list")
        try require(model.pageResourceState("a") == .loaded, "Waking a tab updates its resource information")
        model.goBack()
        try await wait("Restored native Back") { model.activePage?.url == base + "/post" && !model.loading }

        clock = 1799
        model.activatePage("b")
        try await ready(model)
        clock = 1800
        model.activatePage("a")
        clock = 2699
        await model.sleepInactivePages()
        try require(!model.isPageSleeping("b"), "Revisiting a page must reset its inactivity deadline")
        clock = 2700
        await model.sleepInactivePages()
        try require(model.isPageSleeping("b"), "A newly inactive page gets a full fifteen-minute interval")
        model.activatePage("b")
        try await ready(model)
        model.activatePage("a")
        try require(model.placePage("b", on: .right, fraction: 0.5))
        clock = 10000
        await model.sleepInactivePages()
        try require(model.livePageCount == 2 && !model.isPageSleeping("a") && !model.isPageSleeping("b"),
                    "Every visible split pane stays awake, including the unfocused one")
        model.exitSplit()
        clock = 10899
        await model.sleepInactivePages()
        try require(!model.isPageSleeping("b"), "Leaving a split starts the hidden pane's inactivity period")
        clock = 10900
        await model.sleepInactivePages()
        try require(model.isPageSleeping("b"))
        model.activatePage("b")
        try await ready(model)
        model.activatePage("a")
        clock = 12000
        let checking = Task { await model.sleepInactivePages() }
        await Task.yield()
        model.activatePage("b")
        await checking.value
        try require(!model.isPageSleeping("b") && model.webView(for: "b") != nil,
                    "An async safety check cannot discard a page selected while it was running")
        model.activatePage("a")
        var preferences = model.preferences
        preferences.appearance.tabSleepInterval = .never
        model.updatePreferences(preferences)
        clock = 13000
        await model.sleepInactivePages()
        try require(!model.isPageSleeping("b"), "Never must keep an otherwise eligible page awake")
        preferences = model.preferences
        preferences.appearance.tabSleepInterval = .fiveMinutes
        model.updatePreferences(preferences)
        try require(model.addTabSleepException("http://127.0.0.1:\(port)/path"))
        await model.sleepInactivePages()
        try require(!model.isPageSleeping("b"), "A website exception must protect its inactive pages")
        model.setTabSleepException("https://127.0.0.1", keepsAwake: false)
        await model.sleepInactivePages()
        try require(model.isPageSleeping("b"), "Removing a site exception must restore the configured deadline")
        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.preferences.appearance.tabSleepInterval == .fiveMinutes &&
                    saved.preferences.appearance.tabSleepExceptions.isEmpty)
        try require(saved.pages.map(\.id) == model.pages.map(\.id) && saved.pages.first?.pinned == true,
                    "Sleeping must not erase the durable session")
        try require(!saved.preferences.appearance.dimSleepingTabs && saved.preferences.appearance.tabAutoCloseInterval == .never,
                    "Existing profiles must default to no dimming or automatic closing")
        preferences = model.preferences
        preferences.appearance.dimSleepingTabs = true
        preferences.appearance.tabAutoCloseInterval = .twelveHours
        preferences.appearance.tabSleepInterval = .never
        model.updatePreferences(preferences)
        let configured = try await store.execute(["op": "snapshot"])
        try require(configured.preferences.appearance.dimSleepingTabs &&
                    configured.preferences.appearance.tabAutoCloseInterval == .twelveHours,
                    "Both settings must survive the Swift and Rust storage round trip")
        let start = clock
        try require(model.addTabSleepException("never-loaded.invalid"), "Keep the unrelated lazy fixture open")
        model.activatePage("b")
        try await ready(model)
        model.activatePage("a")
        // The earlier split inherited the pin of its anchor.
        try require(model.pages.first(where: { $0.id == "b" })?.pinned == true)
        model.togglePagePin("b")
        clock = start + 12 * 3600 - 1
        await model.sleepInactivePages()
        try require(model.pageResourceState("b") != nil, "Revisited tabs get the full automatic close interval")
        clock += 1
        model.togglePagePin("b")
        await model.sleepInactivePages()
        try require(model.pageResourceState("b") != nil, "Pinned tabs stay open even after the deadline")
        model.togglePagePin("b")
        try require(model.addTabSleepException(base), "The fixture site must be eligible for a keep-open exception")
        await model.sleepInactivePages()
        try require(model.pageResourceState("b") != nil, "Site exceptions also prevent automatic closing")
        model.setTabSleepException("https://127.0.0.1", keepsAwake: false)
        await model.sleepInactivePages()
        try require(model.pageResourceState("b") == nil && model.activeID == "a",
                    "At its deadline an eligible tab closes with sleep disabled and leaves the active tab alone")
        try require(model.reopenClosedPage(), "An automatically closed tab can be reopened")
        try require(model.pages.contains { $0.url == base + "/same-document" && !$0.pinned },
                    "Reopening an automatically closed tab restores its URL")
        model.closePage("lazy")
        try require(model.pageResourceState("lazy") == nil, "A closed tab has no stale resource information")
        model.newPage()
        try require(model.pageResourceState(model.activeID) == .empty, "A blank tab has no renderer to measure")
        model.shutdown()
        try await verifyFailedHTTPS(base: base)
        try await verifyAutomaticCloseRecovery(base: base)
        try await verifyAutomaticCloseAcrossWindows(base: base)
        print("PASS: automatic discard and closing, deadline after unpinning, same-launch window recovery, batch recovery with spaces, and failed HTTPS status")
    }

    @MainActor private static func verifyAutomaticCloseAcrossWindows(base: String) async throws {
        var clock: TimeInterval = 0
        let delay: TimeInterval = 12 * 3600
        let store = CoreStore(inMemory: ())
        let session = BrowserModel.AutomaticTabSession()
        let first = BrowserModel(store: store, websiteDataStore: .nonPersistent(), tabSleepClock: { clock },
                                 automaticTabSession: session)
        await first.restore()
        defer { first.shutdown() }
        let address = base + "/same-document"
        let pinned = PageRecord(id: "lazy-pin", title: "Pinned", url: address, pinned: true)
        first.pages.append(pinned)
        var preferences = first.preferences
        preferences.appearance.tabAutoCloseInterval = .twelveHours
        preferences.appearance.tabSleepInterval = .never
        first.updatePreferences(preferences)
        try require(first.pageResourceState(pinned.id) == .unloaded, "The pinned background page must be lazy")
        first.togglePagePin(pinned.id)
        clock = delay
        await first.sleepInactivePages()
        try require(first.pageResourceState(pinned.id) == nil,
                    "Unpinning a lazy tab must start its deadline immediately")

        let pending = PageRecord(id: "pending-window-close", title: "Pending", url: address)
        first.pages.append(pending)
        clock += 100
        first.shutdown()
        _ = try await store.execute(["op": "snapshot"])

        let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent(), tabSleepClock: { clock },
                                    automaticTabSession: session)
        reopened.newPage()
        let closedBeforeRestore = reopened.activeID
        reopened.closePage(closedBeforeRestore)
        await reopened.restore()
        defer { reopened.shutdown() }
        try require(reopened.canReopenClosedPage && reopened.pageResourceState(pending.id) == .unloaded,
                    "A replacement window in the same process must keep closed and pending tabs")
        clock = 2 * delay
        await reopened.sleepInactivePages()
        try require(reopened.pageResourceState(pending.id) == nil,
                    "Recreating a regular window must not reset a pending deadline")
        try require(reopened.reopenClosedPage() && reopened.activeID == pending.id)
        try require(reopened.reopenClosedPage() && reopened.activeID == closedBeforeRestore,
                    "Restoring the previous window must keep newer manual closures made at startup")
        try require(reopened.reopenClosedPage() && reopened.activeID == pinned.id,
                    "Automatically closed tabs must remain recoverable after reopening the window")
    }

    @MainActor private static func verifyFailedHTTPS(base: String) async throws {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent())
        await model.restore()
        defer { model.shutdown() }
        guard let http = URL(string: base + "/same-document"),
              let https = URL(string: "https" + base.dropFirst(4) + "/same-document") else {
            throw TestFailure(description: "Invalid loopback fixture address")
        }
        model.navigate(http)
        try await ready(model)
        try require(!model.isCurrentSiteConnectionSecure(for: http), "A committed HTTP page must not report a secure connection")
        model.navigate(https)
        try require(!model.isCurrentSiteConnectionSecure(for: https), "Pending HTTPS must not report an established connection")
        try await wait("HTTPS fails against the HTTP-only fixture") {
            model.currentPageLink == https.absoluteString && model.pageError != nil
        }
        try require(!model.isCurrentSiteConnectionSecure(for: https), "A failed HTTPS page must not report a secure connection")
    }

    @MainActor private static func verifyAutomaticCloseRecovery(base: String) async throws {
        var clock: TimeInterval = 0
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), tabSleepClock: { clock })
        await model.restore()
        defer { model.shutdown() }
        var preferences = model.preferences
        preferences.appearance.tabAutoCloseInterval = .twelveHours
        preferences.appearance.tabSleepInterval = .never
        model.updatePreferences(preferences)

        model.newPage()
        let manuallyClosed = model.activeID
        model.closeTab(manuallyClosed)
        let originalSpace = model.previewSpaceID
        model.previewCreateSpace(name: "Background", symbol: "square", color: 0)
        let backgroundSpace = model.previewSpaceID
        let records = (0..<41).map { PageRecord(id: "batch-\($0)", title: "Inactive", url: base + "/same-document") }
        model.pages.append(contentsOf: records)
        model.previewSwitchSpace(originalSpace)

        clock = 12 * 3600
        await model.sleepInactivePages()
        try require(records.allSatisfy { model.pageResourceState($0.id) == nil },
                    "A batch larger than the manual history limit must close every eligible tab")
        try require(model.reopenClosedPage() && model.activeID == records.last?.id && model.previewSpaceID == backgroundSpace,
                    "Reopening an automatically closed tab must switch back to its original space")
        for record in records.dropLast().reversed() {
            try require(model.reopenClosedPage() && model.activeID == record.id,
                        "Every tab in a large automatic batch must remain recoverable in order")
        }
        try require(model.reopenClosedPage() && model.activeID == manuallyClosed,
                    "An automatic batch must not evict an earlier manually closed tab")
    }

    @MainActor private static func ready(_ model: BrowserModel) async throws {
        try await wait("Local page ready") {
            guard let view = model.webView(for: model.activeID) else { return false }
            return !view.isLoading && !model.loading && view.title != nil
        }
    }
    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: description)
    }
    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
