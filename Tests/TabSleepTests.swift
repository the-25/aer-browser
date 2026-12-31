import AppKit
import SwiftUI
import Foundation
import WebKit

@main struct TabSleepTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["AER_TEST_SLEEP_SITES"] == "1" {
            return try await verifyLiveSites()
        }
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
        try await wait("Both fixture titles propagated to the model") {
            model.pages.filter { $0.title == "Same document result" }.count == 2
        }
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
                    "Sleep preserves tab identity/order/title/URL/pin and never adds a closed tab. Before \(before), after \(model.pages)")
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
        try require(!model.hasLoadedBackgroundTabs, "Visible split panes and unloaded pages are not background renderers")
        await model.sleepInactivePages(manually: true)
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
        guard let background = model.webView(for: "b") else { throw TestFailure(description: "Missing live tab") }
        _ = try await background.evaluateJavaScript("sessionStorage.setItem('state','temporary')")
        let activeView = model.webView(for: "a")
        try require(model.hasLoadedBackgroundTabs, "A loaded hidden tab enables manual sleep")
        await model.sleepInactivePages(manually: true)
        guard let confirmation = model.sleepConfirmation, confirmation.count == 1 else {
            throw TestFailure(description: "Temporary tab data needs explicit consent")
        }
        try require(model.pageResourceState("b") == .loaded, "Temporary state must survive until confirmation")
        await model.sleepInactivePages(manually: true, confirming: confirmation)
        try require(model.sleepSummary?.slept == 1 && model.sleepSummary?.remaining == 0 &&
                    model.isPageSleeping("b") && !model.hasLoadedBackgroundTabs &&
                    model.activeID == "a" && activeView != nil && model.webView(for: "a") === activeView &&
                    model.pageResourceState("lazy") == .unloaded,
                    "Manual sleep works with timers off, keeps the current view and never closes overdue tabs")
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
        try await verifyWakeCover(base: base)
        try await verifyManualBatch(base: base)
        try await verifyFailedHTTPS(base: base)
        try await verifyAutomaticCloseRecovery(base: base)
        try await verifyAutomaticCloseAcrossWindows(base: base)
        print("PASS: automatic discard and closing, deadline after unpinning, same-launch window recovery, batch recovery with spaces, and failed HTTPS status")
    }

    @MainActor private static func verifyWakeCover(base: String) async throws {
        let store = CoreStore(inMemory: ())
        let records = ["wake-preview", "wake-no-store", "same-document"].map {
            PageRecord(id: $0, title: $0, url: base + "/" + $0, pinned: false)
        }
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": records[0].id])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        defer { model.shutdown() }
        await model.restore()
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 960, height: 620),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }

        func hasCover(_ id: String) -> Bool {
            model.webView(for: id)?.superview?.subviews.contains { $0.identifier?.rawValue == "aer-wake-cover" } == true
        }
        try await ready(model)
        model.activatePage("wake-no-store")
        try await ready(model)
        try await wait("Missing snapshot after leaving a cacheable page") {
            model.overviewSnapshots.image(for: records[0].id, url: URL(string: records[0].url)) != nil
        }
        model.activatePage("same-document")
        try await ready(model)
        await model.sleepInactivePages(manually: true)
        try require(model.isPageSleeping("wake-preview") && model.isPageSleeping("wake-no-store"),
                    "Both renderers should sleep regardless of preview permission")
        try require(model.overviewSnapshots.image(for: records[1].id, url: URL(string: records[1].url)) == nil,
                    "Cache-Control no-store content must stay out of the preview cache")
        model.activatePage("wake-preview")
        try await wait("Preview must appear before a slow response") { hasCover("wake-preview") }
        model.activatePage("same-document")
        try await wait("A rapid switch must remove the old cover") {
            model.webView(for: "same-document")?.window === window && !hasCover("same-document")
        }
        model.activatePage("wake-preview")
        try await ready(model)
        try require(!hasCover("wake-preview"), "An interrupted preview cannot be reattached")
        model.activatePage("same-document")
        try await wait("Recapture after wake") {
            model.overviewSnapshots.image(for: records[0].id, url: URL(string: records[0].url)) != nil
        }
        await model.sleepInactivePages(manually: true)
        model.activatePage("wake-preview")
        try await wait("A repeated wake must restore its own frame") { hasCover("wake-preview") }
        model.navigate(URL(string: base + "/same-document")!)
        try require(!hasCover("wake-preview"), "A replacement address must immediately remove stale content")
        try await ready(model)
        model.activatePage("wake-no-store")
        guard let protected = model.webView(for: "wake-no-store") else {
            throw TestFailure(description: "No-store page must wake")
        }
        try await wait("No-store page must reattach") { protected.window === window }
        try require(!hasCover("wake-no-store"), "Never show a screenshot for a no-store response")
        try await ready(model)
        try await wait("The fallback must leave the document interactive") {
            protected.superview?.subviews.contains { $0.identifier?.rawValue == "aer-wake-icon" } == false
        }
        print("PASS: native wake preview, no-store, rapid switch, repeated wake and replacement navigation")
    }

    // Opt in explicitly. The default test suite stays offline.
    @MainActor private static func verifyLiveSites() async throws {
        let sites = [("www.wikipedia.org", "Wikipedia"), ("www.python.org", "Python"),
                     ("www.swift.org", "Swift"), ("developer.mozilla.org", "MDN")]
        let records = sites.map { PageRecord(id: $0.0, title: $0.1, url: "https://" + $0.0 + "/", pinned: false) }
        let store = CoreStore(inMemory: ())
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": records[0].id])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        defer { model.shutdown() }
        await model.restore()

        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 120, y: 140, width: 1024, height: 650),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }

        var previews = 0
        @MainActor func visit(_ record: PageRecord) async throws {
            let waking = model.isPageSleeping(record.id)
            let wallStart = Date().timeIntervalSince1970 * 1000
            let start = ProcessInfo.processInfo.systemUptime
            model.activatePage(record.id)
            let selected = ProcessInfo.processInfo.systemUptime
            guard let view = model.webView(for: record.id) else {
                throw TestFailure(description: "Missing live page for \(record.id)")
            }
            func coverVisible() -> Bool {
                view.superview?.subviews.contains { $0.identifier?.rawValue == "aer-wake-cover" && $0.window === window } == true
            }
            if waking {
                while view.window !== window && ProcessInfo.processInfo.systemUptime - start < 1 {
                    try await Task.sleep(for: .milliseconds(2))
                }
                if coverVisible() {
                    previews += 1
                    print("Wake preview \(record.id) attached \(Int(1000 * (ProcessInfo.processInfo.systemUptime - start))) ms")
                }
            }
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if let error = model.pageError { throw TestFailure(description: "\(record.id): \(error)") }
                if !model.loading, !view.isLoading, view.url?.host == record.id,
                   view.title?.localizedCaseInsensitiveContains(record.title) == true,
                   try await view.evaluateJavaScript("document.readyState === 'complete' && document.body.innerText.length > 100") as? Bool == true {
                    let metrics = try await view.evaluateJavaScript("""
                        (() => {
                            const nav = performance.getEntriesByType('navigation')[0];
                            const paint = performance.getEntriesByName('first-contentful-paint')[0];
                            return [nav.responseStart, nav.domContentLoadedEventEnd, paint?.startTime ?? -1,
                                    nav.loadEventEnd, performance.timeOrigin - \(wallStart)].map(Math.round);
                        })()
                        """, in: nil, contentWorld: .defaultClient) as? [Int]
                    for _ in 0..<50 where coverVisible() { try await Task.sleep(for: .milliseconds(10)) }
                    try require(!coverVisible(), "A wake preview obscured a loaded document")
                    print("Loaded \(record.id) wake=\(waking) select=\(Int((selected-start)*1000)) ms, response/DOM/FCP/load/navigationStartOffset ms \(metrics ?? [])")
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw TestFailure(description: "Live load failed: \(record.id), title \(view.title ?? "-"), URL \(view.url?.absoluteString ?? "-")")
        }

        for record in records { try await visit(record) }
        // Time native attachment separately from network load. The isolated
        // marker must survive each change of tab, including rapid reversals.
        var times: [Int] = []
        for record in records {
            guard let web = model.webView(for: record.id) else { throw TestFailure(description: "Missing live tab") }
            _ = try await web.evaluateJavaScript("window.aerSwitchProbe = 42", in: nil, contentWorld: .defaultClient)
        }
        for record in records + records + records {
            let start = ProcessInfo.processInfo.systemUptime
            let original = model.webView(for: record.id)
            model.activateTab(record.id)
            guard let web = model.webView(for: record.id), web === original else {
                throw TestFailure(description: "Switching recreated \(record.id)")
            }
            while web.window !== window && ProcessInfo.processInfo.systemUptime - start < 2 {
                try await Task.sleep(for: .milliseconds(2))
            }
            times.append(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            try require(web.window === window && !web.isLoading && model.activeID == record.id,
                        "A warm tab must attach without loading: \(record.id)")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                try require(web.superview?.layer?.animation(forKey: PageReveal.transitionKey) is CATransition,
                            "Missing transition on \(record.id) at \(times) ms")
            }
            let marker = try await web.evaluateJavaScript("window.aerSwitchProbe", in: nil, contentWorld: .defaultClient)
            try require(marker as? Int == 42, "Lost live document for \(record.id)")
            try await Task.sleep(for: .milliseconds(times.count <= 4 ? 200 : 40))
        }
        print("PASS: live tab attachment times (ms) \(times)")
        for (index, active) in records.reversed().enumerated() {
            model.activatePage(active.id)
            let foreground = model.webView(for: active.id)
            let background = records.filter { $0.id != active.id }
            let before = model.pages.map(\.url)
            try require(model.livePageCount == records.count, "All sites must be awake before each command")
            await model.sleepInactivePages(manually: true)
            if let prompt = model.sleepConfirmation {
                print("Confirming sleep for \(prompt.count) isolated pages")
                await model.sleepInactivePages(manually: true, confirming: prompt)
            }
            let awake = background.filter { !model.isPageSleeping($0.id) }.map(\.id)
            let reasons = model.sleepSummary?.reasons ?? []
            print("Cycle \(index + 1), active \(active.id), slept \(model.sleepSummary?.slept ?? 0), awake in background \(awake), reasons \(reasons)")
            try require(model.activeID == active.id && foreground != nil && model.webView(for: active.id) === foreground,
                        "The active site must retain its renderer")
            try require(awake.isEmpty && model.livePageCount == 1 && model.sleepSummary?.slept == background.count,
                        "Background sites still awake: \(awake), reasons: \(reasons)")
            for record in background { try await visit(record) }
            try require(model.pages.map(\.url) == before && model.livePageCount == records.count,
                        "Wake must restore every site and preserve the URLs in order")
        }
        print("Attached \(previews) previews across \(records.count * (records.count - 1)) wakeups")
        try require(previews == records.count * (records.count - 1),
                    "Every clean test site should have its own wake preview")
        print("PASS: four live sites, each active once and slept and woken three times")
    }

    @MainActor private static func verifyManualBatch(base: String) async throws {
        let store = CoreStore(inMemory: ())
        let records = ["safe", "draft", "session", "current"].map {
            PageRecord(id: $0, title: $0, url: base + "/same-document?" + $0, pinned: $0 == "safe")
        }
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "safe"])
        var clock: TimeInterval = 0
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false,
                                 tabSleepClock: { clock })
        defer { model.shutdown() }
        await model.restore()
        try await ready(model)
        try require(model.addTabSleepException(base), "Automatic exception must be set")
        model.activatePage("draft")
        try await ready(model)
        guard let draft = model.webView(for: "draft") else { throw TestFailure(description: "Missing draft") }
        _ = try await draft.evaluateJavaScript("document.body.append(document.createElement('textarea')); document.querySelector('textarea').value='draft'; void 0")
        model.activatePage("session")
        try await ready(model)
        _ = try await model.webView(for: "session")?.evaluateJavaScript("sessionStorage.setItem('key','value')")
        model.activatePage("current")
        try await ready(model)
        let current = model.webView(for: "current")
        await model.sleepInactivePages(manually: true)
        try require(model.isPageSleeping("safe") && model.sleepConfirmation?.count == 2,
                    "One prompt covers both risks while even pinned exempt safe tabs sleep")
        model.sleepConfirmation = nil
        let text = try await draft.evaluateJavaScript("document.querySelector('textarea').value")
        try require(text as? String == "draft" && model.livePageCount == 3, "Cancel preserves both risky tabs")
        model.setTabSleepException("https://127.0.0.1", keepsAwake: false)
        clock = 3600
        let timer = Task { @MainActor in await model.sleepInactivePages() }
        await Task.yield()
        await model.sleepInactivePages(manually: true)
        await timer.value
        try require(model.sleepConfirmation?.count == 2 && !model.puttingTabsToSleep,
                    "A concurrent timer cannot swallow the manual command")
        let promptID = model.sleepConfirmation?.id
        await model.sleepInactivePages(manually: true)
        try require(model.sleepConfirmation?.id == promptID, "Repeated commands cannot replace a pending prompt")
        guard let pending = model.sleepConfirmation else { throw TestFailure(description: "Missing batch prompt") }
        model.activatePage("draft")
        await model.sleepInactivePages(manually: true, confirming: pending)
        try require(model.isPageSleeping("session") && model.webView(for: "draft") === draft &&
                    model.webView(for: "current") === current && model.sleepConfirmation == nil,
                    "Confirmation excludes newly active and unrelated tabs")
        model.activatePage("current")
        await model.sleepInactivePages(manually: true)
        guard let last = model.sleepConfirmation else { throw TestFailure(description: "Missing draft prompt") }
        await model.sleepInactivePages(manually: true, confirming: last)
        try require(model.livePageCount == 1 && model.webView(for: "current") === current &&
                    model.isPageSleeping("draft"), "Confirmed manual sleep keeps only the active renderer")
        for _ in 0..<5 {
            model.activatePage("safe")
            try await ready(model)
            model.activatePage("current")
            await model.sleepInactivePages(manually: true)
            try require(model.isPageSleeping("safe") && model.livePageCount == 1 &&
                        model.sleepSummary?.slept == 1 && model.sleepSummary?.remaining == 0,
                        "Repeated wake and manual sleep must release the renderer every time")
        }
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
