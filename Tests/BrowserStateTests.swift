import AppKit
import Foundation
import SQLite3
import WebKit

@main struct BrowserStateTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-state-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await verifyPageReordering(in: folder)
        let store = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let first = PageRecord(id: "one", title: "One", url: "https://example.net")
        let second = PageRecord(id: "two", title: "Two", url: "https://example.org")
        _ = try await store.execute(["op": "save_session", "pages": try jsonValue([first, second]), "activeID": "one"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        try require(model.pages.map(\.id) == ["one", "two"], "restore must preserve order")
        try require(model.livePageCount == 1, "only restored active page creates a WebView")
        let linkPasteboard = NSPasteboard.withUniqueName()
        defer { linkPasteboard.releaseGlobally() }
        model.openSearch()
        try require(model.searchText.isEmpty && !model.searchEdited && model.currentPageLink == first.url,
                    "Opening Search on a website must start empty while retaining its copyable address")
        let emptySearchPages = model.pages
        let emptySearchViews = model.livePageCount
        for emptyQuery in ["", " \n\t "] {
            model.searchText = emptyQuery
            model.addressError = "stale error"
            model.submitSearch()
            try require(model.addressError == nil && model.pages == emptySearchPages && model.livePageCount == emptySearchViews && model.searchExpanded,
                        "Submitting an empty search must clear a stale error without navigating or hiding the field")
        }
        model.searchText = "a new query, not the page URL"
        model.searchEdited = true
        let copyFocusToken = model.searchFocusToken
        try require(model.copyCurrentPageLink(to: linkPasteboard), "The current website link must be copyable")
        try require(linkPasteboard.string(forType: .string) == first.url && linkPasteboard.string(forType: .URL) == first.url,
                    "Copy link must write the active website URL, never the edited search query")
        try require(model.searchText == "a new query, not the page URL" && model.searchEdited && model.searchExpanded && model.searchFocusToken == copyFocusToken,
                    "Copying the link must preserve the search draft, presentation and focus request")
        model.openSearch()
        model.searchText = "pin draft"
        model.searchEdited = true
        let pinFocusToken = model.searchFocusToken
        model.togglePagePin("two")
        try require(model.pinnedPages.map(\.id) == ["two"], "Pinning must expose the chosen page in the visible set")
        try require(model.activeID == "one" && model.livePageCount == 1,
                    "Pinning an inactive page must not activate it or allocate its WebView")
        try require(model.searchText == "pin draft" && model.searchExpanded && model.searchEdited && model.searchFocusToken == pinFocusToken,
                    "Pinning must preserve the current input and focus")
        let pinnedSnapshot = try await store.execute(["op": "snapshot"])
        try require(pinnedSnapshot.pages.map(\.id) == ["one", "two"] && pinnedSnapshot.pages[1].pinned,
                    "Pin state must persist without changing page order")
        let restoredPins = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await restoredPins.restore()
        try require(restoredPins.pinnedPages.map(\.id) == ["two"] && restoredPins.livePageCount == 1,
                    "Restoring pins must keep inactive pinned pages lazy")
        model.togglePagePin("two")
        model.togglePagePin("missing")
        try require(model.pinnedPages.isEmpty && model.pages.count == 2, "Unpinning and an invalid ID must preserve the session")
        model.openSearch()
        try require(model.filteredPages.count == 2, "empty initial Search must show all open pages")
        model.searchText = "Two"; model.searchEdited = true
        try require(model.filteredPages.map(\.id) == ["two"], "edited search filters pages")
        model.activatePage("two")
        try require(model.livePageCount == 2 && model.activeID == "two")
        try require(model.copyCurrentPageLink(to: linkPasteboard) && linkPasteboard.string(forType: .string) == second.url,
                    "Copy link must follow the selected page")
        let originalView = model.webView(for: "two")
        try require(originalView === model.webView(for: "two"), "render must preserve WebView identity")
        model.closePage("two")
        try require(model.activeID == "one" && model.livePageCount == 1)
        model.closePage("one")
        try require(model.pages.count == 1 && model.isNewPage && model.livePageCount == 0)
        try require(!model.copyCurrentPageLink(to: linkPasteboard) && linkPasteboard.string(forType: .string) == second.url,
                    "A blank page must not clear the clipboard or copy its search draft")
        model.searchText = ""; model.addressError = "stale error"
        model.submitSearch()
        try require(model.addressError == nil && model.isNewPage && model.livePageCount == 0,
                    "Blank home submission must not overlay an error on the English instruction")
        model.searchText = "draft"; model.openSearch(); model.searchText = "draft"; model.dismissSearch()
        try require(model.searchText == "draft", "Escape preserves new-page text")
        // The barrier enters the same serial queue after all synchronous model submissions.
        let persisted = try await store.execute(["op": "snapshot"])
        try require(persisted.pages.count == 1 && persisted.pages.first?.url == "")
        let earlyStore = CoreStore(databaseURL: folder.appendingPathComponent("early.sqlite3"))
        _ = try await earlyStore.execute(["op": "save_session", "pages": try jsonValue([first, second]), "activeID": "two"])
        let earlyModel = BrowserModel(store: earlyStore, websiteDataStore: .nonPersistent())
        earlyModel.newPage()
        let earlyID = earlyModel.activeID
        earlyModel.searchText = "early draft"
        earlyModel.searchEdited = true
        await earlyModel.restore()
        let earlySaved = try await earlyStore.execute(["op": "snapshot"])
        try require(earlySaved.pages.prefix(2).map(\.id) == ["one", "two"], "early Cmd+T must not erase saved session")
        try require(earlyModel.activeID == earlyID && earlyModel.searchText == "early draft", "early page and typed draft must survive restore")
        let draftModel = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("draft.sqlite3")), websiteDataStore: .nonPersistent())
        await draftModel.restore()
        let backgroundID = draftModel.activeID
        draftModel.newPage()
        let draftID = draftModel.activeID
        draftModel.searchText = "unfinished query"
        draftModel.searchEdited = true
        draftModel.searchExpanded = true
        let focusToken = draftModel.searchFocusToken
        draftModel.closePage(backgroundID)
        try require(draftModel.activeID == draftID && draftModel.searchText == "unfinished query" && draftModel.searchEdited,
                     "Closing a background tab must preserve the address draft")
        try require(draftModel.searchExpanded && draftModel.searchFocusToken == focusToken,
                     "Closing a background tab must preserve search focus and expansion")
        let drawerPages = draftModel.pages
        let drawerViews = draftModel.livePageCount
        draftModel.hoverTabsIcon(true)
        draftModel.hoverTabsIcon(false)
        try? await Task.sleep(for: .milliseconds(220))
        try require(!draftModel.tabsPresented, "Leaving before the dwell must cancel a pending hover open")
        draftModel.hoverTabsIcon(true)
        try await waitUntil("Hover should reveal tabs after its dwell") { draftModel.tabsPresented }
        try require(!draftModel.tabsPinned && draftModel.searchExpanded && draftModel.searchText == "unfinished query" && draftModel.searchEdited,
                    "Hover preview must preserve the search and address draft")
        try require(draftModel.searchFocusToken == focusToken && draftModel.pages == drawerPages && draftModel.livePageCount == drawerViews,
                    "Hover must not request focus, mutate the session or load pages")
        draftModel.hoverTabsIcon(false)
        try? await Task.sleep(for: .milliseconds(40))
        draftModel.hoverTabsPopup(true)
        try? await Task.sleep(for: .milliseconds(220))
        try require(draftModel.tabsPresented && !draftModel.tabsPinned, "Entering the popup must cancel its close grace")
        let hoverExitStarted = ProcessInfo.processInfo.systemUptime
        draftModel.hoverTabsPopup(false)
        try await waitUntil("Leaving the icon and popup must close the hover preview") { !draftModel.tabsPresented }
        let hoverExitElapsed = ProcessInfo.processInfo.systemUptime - hoverExitStarted
        try require(hoverExitElapsed < 0.145, "Hover preview must begin dismissal promptly, actual \(hoverExitElapsed) seconds")
        try require(draftModel.searchExpanded && draftModel.searchText == "unfinished query",
                    "Quick hover dismissal must preserve the current search draft")
        draftModel.hoverTabsIcon(true)
        try await waitUntil("Hover must reopen after quick dismissal") { draftModel.tabsPresented }
        draftModel.toggleTabs()
        try require(draftModel.tabsPresented && draftModel.tabsPinned && !draftModel.searchExpanded,
                     "Tabs and expanded search must not compete for focus")
        draftModel.hoverTabsPopup(false)
        try? await Task.sleep(for: .milliseconds(220))
        try require(draftModel.tabsPresented && draftModel.tabsPinned, "Pointer exit must not close a pinned popup")
        try require(draftModel.searchText == "unfinished query" && draftModel.searchEdited,
                     "Opening tabs must retain the address draft")
        try require(draftModel.pages == drawerPages && draftModel.livePageCount == drawerViews,
                     "Opening tabs must not change the session or load inactive pages")
        draftModel.dismissTabs()
        try require(!draftModel.tabsPresented && draftModel.searchExpanded && draftModel.searchText == "unfinished query",
                     "Dismissing tabs restores the interrupted search")
        draftModel.toggleTabs()
        draftModel.newPage()
        try require(!draftModel.tabsPresented && !draftModel.searchExpanded,
                     "A new page dismisses tabs without restoring an old search")
        draftModel.toggleTabs()
        draftModel.openSearch()
        try require(!draftModel.tabsPresented && draftModel.searchExpanded,
                     "Cmd+L closes tabs and opens search")
        draftModel.toggleTabs()
        draftModel.closePage(draftID)
        try require(draftModel.tabsPresented, "Closing a row must leave the tabs list available")
        draftModel.activatePage(draftModel.activeID)
        try require(!draftModel.tabsPresented, "Selecting a page dismisses the tabs list")
        draftModel.hoverTabsIcon(true)
        draftModel.dismissTabs()
        try? await Task.sleep(for: .milliseconds(220))
        try require(!draftModel.tabsPresented, "Explicit dismissal must also cancel a hover that has not opened")
        draftModel.hoverTabsIcon(true)
        draftModel.newPage()
        try? await Task.sleep(for: .milliseconds(220))
        try require(!draftModel.tabsPresented, "New-page navigation must cancel a pending hover open")
        print("PASS: persistent lazy pins, filtering, stable WebViews, close state, serial persistence, early-action restore, background-close draft")
        print("PASS: tabs hover cancellation/bridge/pinning, search focus isolation, draft restoration and lazy page management")
        print("PASS: current-page link copying preserves drafts and writes URL/text types without clearing the clipboard on blank pages")
        print("PASS: Search starts empty on a website and empty submission preserves the page without an error")
    }

    @MainActor private static func verifyPageReordering(in folder: URL) async throws {
        let databaseURL = folder.appendingPathComponent("reorder.sqlite3")
        let store = CoreStore(databaseURL: databaseURL)
        let u1 = PageRecord(id: "u1", title: "First tab", url: "about:blank")
        let u2 = PageRecord(id: "u2", title: "Active tab", url: "about:blank")
        let u3 = PageRecord(id: "u3", title: "Last tab", url: "about:blank")
        let p1 = PageRecord(id: "p1", title: "First pin", url: "about:blank", pinned: true)
        let p2 = PageRecord(id: "p2", title: "Middle pin", url: "about:blank", pinned: true)
        let p3 = PageRecord(id: "p3", title: "Last pin", url: "about:blank", pinned: true)
        let original = [u1, p1, u2, p2, u3, p3]
        _ = try await store.execute(["op": "save_session", "pages": try jsonValue(original), "activeID": "u2"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        let activeView = model.webView(for: "u2")
        model.activatePage("p1")
        let pinnedView = model.webView(for: "p1")
        model.activatePage("u2")
        try await waitUntil("The local blank fixtures must finish loading") {
            activeView?.isLoading == false && pinnedView?.isLoading == false
        }
        _ = try await store.execute(["op": "snapshot"])

        var audit: OpaquePointer?
        try require(sqlite3_open(databaseURL.path, &audit) == SQLITE_OK, "The session-write audit must open")
        defer { sqlite3_close(audit) }
        try require(sqlite3_exec(audit, "CREATE TABLE reorder_writes (count INTEGER); INSERT INTO reorder_writes VALUES (0); CREATE TRIGGER count_reorder_writes AFTER UPDATE ON session_state BEGIN UPDATE reorder_writes SET count=count+1; END;", nil, nil, nil) == SQLITE_OK,
                    "The audit must count actual durable session writes")

        model.searchExpanded = true
        model.searchText = "unfinished reorder draft"
        model.searchEdited = true
        let focusToken = model.searchFocusToken
        model.tabsPresented = true
        model.tabsPinned = true
        model.loading = true
        model.progress = 0.42
        model.canGoBack = true
        model.canGoForward = true
        model.pageError = "existing page error"
        model.addressError = "existing address error"

        try require(model.movePage("u1", relativeTo: "u3", after: true), "A tab must move after a later tab")
        try require(model.pages == [u2, p1, u3, p2, u1, p3], "Moving ordinary tabs must leave every pinned record in its original slot")
        try require(model.movePage("u1", relativeTo: "u2", after: false), "A tab must move before an earlier tab")
        try require(model.pages == original, "Backward ordinary moves must preserve their records and pin slots")
        try require(model.movePage("p3", relativeTo: "p1", after: false), "A pin must move before an earlier pin")
        try require(model.pages == [u1, p3, u2, p1, u3, p2], "Moving pins must leave every ordinary record in its original slot")
        try require(model.movePage("p3", relativeTo: "p2", after: true), "A pin must move after a later pin")
        try require(model.pages == original, "Forward pinned moves must preserve their records and ordinary slots")
        try require(model.movePage("u3", relativeTo: "u1", after: false), "The last tab must be movable to the beginning")
        try require(model.movePage("p1", relativeTo: "p3", after: true), "The first pin must be movable to the end")
        let reordered = [u3, p2, u1, p3, u2, p1]
        try require(model.pages == reordered, "Both groups must retain the requested independent visible order")

        for (id, target, after) in [("u1", "u3", true), ("u1", "u2", false), ("p3", "p2", true), ("p3", "p1", false),
                                    ("u1", "u1", false), ("u1", "u1", true), ("missing", "u2", false), ("u2", "missing", true),
                                    ("u1", "p2", false), ("p2", "u1", true)] {
            try require(!model.movePage(id, relativeTo: target, after: after), "No-op, invalid and cross-group moves must report no change")
        }
        model.welcomePresented = true
        try require(!model.movePage("u3", relativeTo: "u2", after: true), "Welcome must block tab moves")
        model.welcomePresented = false
        model.dataImportBusy = true
        try require(!model.movePage("p2", relativeTo: "p1", after: true), "An import must block tab moves")
        model.dataImportBusy = false
        try require(model.pages == reordered && model.activeID == "u2" && model.livePageCount == 2,
                    "Reordering must preserve page count, active identity, pins and lazy inactive WebViews")
        try require(model.webView(for: "u2") === activeView && model.webView(for: "p1") === pinnedView && model.webView(for: "u1") == nil,
                    "Reordering must retain existing native views without creating an inactive view")
        try require(model.searchText == "unfinished reorder draft" && model.searchEdited && model.searchExpanded && model.searchFocusToken == focusToken,
                    "Reordering must preserve the search draft, presentation and editor focus token")
        try require(model.tabsPresented && model.tabsPinned && model.loading && model.progress == 0.42 && model.canGoBack && model.canGoForward && model.pageError == "existing page error" && model.addressError == "existing address error",
                    "Reordering must leave tab presentation and loading/navigation/error state intact")

        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.pages == reordered && saved.activeID == "u2", "The durable snapshot must contain the reordered session")
        var statement: OpaquePointer?
        try require(sqlite3_prepare_v2(audit, "SELECT count FROM reorder_writes", -1, &statement, nil) == SQLITE_OK,
                    "The durable session-write count must be readable")
        defer { sqlite3_finalize(statement) }
        try require(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 6,
                    "Each real reorder must save once; rejected and no-op moves must not save")
        let reopened = BrowserModel(store: CoreStore(databaseURL: databaseURL), websiteDataStore: .nonPersistent())
        await reopened.restore()
        try require(reopened.pages == reordered && reopened.pinnedPages.map(\.id) == ["p2", "p3", "p1"] && reopened.activeID == "u2" && reopened.livePageCount == 1,
                    "Reopening storage must restore both orders and keep inactive pages lazy")
        reopened.togglePagePin("p3")
        try require(reopened.pages.map(\.id) == ["u3", "p2", "u1", "p3", "u2", "p1"],
                    "Unpinning after a reorder must keep the existing array position")

        let pending = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        pending.pages = original
        pending.activeID = "u2"
        try require(!pending.movePage("u1", relativeTo: "u3", after: true) && pending.pages == original && pending.livePageCount == 0,
                    "Preparing welcome must block moves without loading any page")
        let earlyStore = CoreStore(databaseURL: folder.appendingPathComponent("early-reorder.sqlite3"))
        let durable = PageRecord(id: "durable", title: "Saved tab", url: "")
        _ = try await earlyStore.execute(["op": "save_session", "pages": try jsonValue([durable]), "activeID": "durable"])
        let early = BrowserModel(store: earlyStore, websiteDataStore: .nonPersistent())
        let earlyFirst = early.pages[0]
        let earlySecond = PageRecord(id: "early-second", title: "Early second tab", url: "")
        early.pages.append(earlySecond)
        try require(early.movePage(earlyFirst.id, relativeTo: earlySecond.id, after: true), "A move before storage restore must count as an interaction")
        await early.restore()
        try require(early.pages == [durable, earlySecond, earlyFirst] && early.activeID == earlyFirst.id,
                    "Restore must merge the durable session without discarding an early reorder or changing its active tab")
        print("PASS: independent tab/pin reorder, before/after boundaries, preserved drafts/native views/navigation, no-op guards, single writes and reopened/early restore order")
    }

    static func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    @MainActor private static func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        try require(predicate(), message)
    }
}
