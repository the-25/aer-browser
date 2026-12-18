import AppKit
import Combine
import Foundation
import SQLite3
import WebKit

@main struct TabCommandsTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-commands-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await selectionFollowsVisibleOrder(in: folder)
        try await unchangedSelectionPreservesEditing(in: folder)
        try await newTabPlacement(in: folder)
        try await selectionAfterClosing(in: folder)
        try await duplicatePlacementAndLazySources(in: folder)
        try await duplicateUsesFreshDocument(in: folder)
        try await closeOtherPreservesPinsAndReopen(in: folder)
        try await closeRightUsesVisibleOrder(in: folder)
        try await bulkClosePreservesDocumentsAndMetadata(in: folder)
        try await commandsRespectBlockingStates(in: folder)
        try await privateCommandsStayEphemeral(in: folder)
        print("PASS: tab placement and close preferences, visible-order selection, unchanged drafts/splits, fresh unpinned duplicates, pin-safe bulk close, native release, ordered reopen, one session write, guards and private isolation")
    }

    @MainActor private static func fixture(_ folder: URL, _ name: String, pages: [PageRecord], activeID: String? = nil) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: folder.appendingPathComponent(name + ".sqlite3"))
        _ = try await store.execute(["op": "save_session", "pages": try json(pages), "activeID": activeID ?? pages[0].id])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        return (store, model)
    }

    @MainActor private static func selectionFollowsVisibleOrder(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "A", url: ""),
                       PageRecord(id: "p", title: "P", url: "", pinned: true),
                       PageRecord(id: "b", title: "B", url: ""),
                       PageRecord(id: "q", title: "Q", url: "", pinned: true)] +
            ["c", "d", "e", "f", "g", "h"].map { PageRecord(id: $0, title: $0.uppercased(), url: "") }
        let (store, model) = try await fixture(folder, "selection", pages: records)
        defer { model.shutdown() }
        try require(model.canSwitchPages)
        let numbers = model.tabShortcutNumbers
        try require(numbers["p"] == 1 && numbers["q"] == 2 && numbers["f"] == 8 &&
                    numbers["g"] == nil && numbers["h"] == 9,
                    "Number badges must use the same order as Command shortcuts")
        model.selectAdjacentPage(-1)
        try require(model.activeID == "q", "Previous tab must follow pins-first visual order rather than interleaved storage order")
        model.selectAdjacentPage(-1)
        try require(model.activeID == "p")
        model.selectAdjacentPage(-1)
        try require(model.activeID == "h", "Previous at the first visible tab must wrap to the last")
        model.selectAdjacentPage(1)
        try require(model.activeID == "p", "Next at the last visible tab must wrap to the first")
        for (number, expected) in [(1, "p"), (2, "q"), (3, "a"), (8, "f"), (9, "h")] {
            model.selectNumberedPage(number)
            try require(model.activeID == expected, "Numbered tab selection must use its visible position, with nine selecting the last tab")
        }
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == records && snapshot.activeID == "h" && model.livePageCount == 0,
                    "Selection must persist focus without reordering metadata or allocating blank documents")
    }

    @MainActor private static func unchangedSelectionPreservesEditing(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "A", url: "about:blank"),
                       PageRecord(id: "b", title: "B", url: "about:blank"),
                       PageRecord(id: "c", title: "C", url: "about:blank")]
        let (_, model) = try await fixture(folder, "no-op", pages: records)
        defer { model.shutdown() }
        try require(model.placePage("b", on: .right, fraction: 0.5))
        model.openSearch()
        model.searchText = "Keep this unfinished address"
        model.searchEdited = true
        model.addressError = "Keep address error"
        let layout = model.splitLayout
        let focus = model.searchFocusToken
        let first = model.webView(for: "a")
        for number in [-1, 0, 1, 10, Int.max] { model.selectNumberedPage(number) }
        for offset in [0, 2, -2] { model.selectAdjacentPage(offset) }
        try require(model.activeID == "a" && model.splitLayout == layout && model.searchExpanded && model.searchEdited &&
                    model.searchText == "Keep this unfinished address" && model.addressError == "Keep address error" &&
                    model.searchFocusToken == focus && model.livePageCount == 2 && model.webView(for: "a") === first,
                    "Invalid or unchanged selection must preserve the search draft, focus token, split and native documents")
        model.selectNumberedPage(2)
        try require(model.activeID == "c" && model.splitLayout == nil && model.livePageCount == 3,
                    "Numbered selection must count a saved arrangement once and switch to the next common tab")
        model.selectNumberedPage(1)
        try require(model.activeID == "a" && model.splitLayout == layout && !model.searchExpanded && !model.searchEdited,
                    "Returning by numbered selection must restore the saved arrangement")
        model.focusSplitPage("b")
        model.selectNumberedPage(1)
        try require(model.activeID == "b" && model.splitLayout == layout,
                    "Selecting the already-active common tab must preserve its focused physical pane")

        let (_, single) = try await fixture(folder, "single", pages: [PageRecord(id: "only", title: "New Tab", url: "")])
        defer { single.shutdown() }
        single.searchText = "Only draft"
        single.searchEdited = true
        let singleFocus = single.searchFocusToken
        single.selectAdjacentPage(1)
        single.selectAdjacentPage(-1)
        single.selectNumberedPage(1)
        single.selectNumberedPage(8)
        single.selectNumberedPage(9)
        try require(!single.canSwitchPages && single.activeID == "only" && single.searchText == "Only draft" &&
                    single.searchEdited && single.searchFocusToken == singleFocus,
                    "One-tab commands must be unavailable or harmless without clearing an address draft")
    }

    @MainActor private static func newTabPlacement(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "A", url: ""),
                       PageRecord(id: "pin", title: "Pin", url: "", pinned: true),
                       PageRecord(id: "b", title: "B", url: "")]
        let (store, model) = try await fixture(folder, "placement", pages: records)
        defer { model.shutdown() }
        try require(model.preferences.appearance.tabBehavior == TabBehavior(),
                    "Old preferences must keep the existing tab behavior")
        model.newPage()
        try require(model.topLevelPages.last?.id == model.activeID, "The default must append a new tab")
        model.closeTab(model.activeID)

        var preferences = model.preferences
        preferences.appearance.tabBehavior.newTabPosition = .beginning
        model.updatePreferences(preferences)
        model.newPage()
        try require(model.topLevelPages.filter { !$0.pinned }.first?.id == model.activeID &&
                    model.pinnedPages.map(\.id) == ["pin"], "Beginning must leave pinned tabs first")
        model.closeTab(model.activeID)

        preferences.appearance.tabBehavior.newTabPosition = .afterCurrent
        model.updatePreferences(preferences)
        model.activateTab("a")
        model.newPage()
        let manual = model.activeID
        try require(model.topLevelPages.filter { !$0.pinned }.map(\.id) == ["a", manual, "b"])
        model.closeTab(manual)

        guard let url = URL(string: "about:blank") else { throw TestFailure(description: "Expected a blank URL") }
        var links: [String] = []
        for _ in 0..<3 {
            model.activateTab("a")
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            try require(model.openFromWebsite(configuration: configuration, request: URLRequest(url: url),
                                              openerID: "a") != nil)
            links.append(model.activeID)
        }
        try require(model.topLevelPages.filter { !$0.pinned }.map(\.id) == ["a"] + links + ["b"],
                    "Links from the same opener must stay in opening order")
        model.activateTab("b")
        model.activateTab(links[2])
        model.closeTab(links[2])
        try require(model.activeID == "a", "A popup must return to its opener")
        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.preferences.appearance.tabBehavior.newTabPosition == .afterCurrent)
    }

    @MainActor private static func selectionAfterClosing(in folder: URL) async throws {
        let records = ["a", "b", "c", "pin"].map {
            PageRecord(id: $0, title: $0, url: "about:blank", pinned: $0 == "pin")
        }
        let (_, model) = try await fixture(folder, "close-selection", pages: records)
        defer { model.shutdown() }
        var preferences = model.preferences
        preferences.appearance.tabBehavior.closeSelection = .recent
        model.updatePreferences(preferences)

        model.previewCreateSpace(name: "Work", symbol: "briefcase", color: 1)
        let otherSpaceTab = model.activeID
        model.previewSwitchSpace("default")
        model.activateTab("b")
        model.activateTab("a")
        model.activateTab("b")
        model.closeTab("b")
        try require(model.activeID == "a", "Close must choose the last viewed tab in this space")
        try require(model.reopenClosedPage() && model.activeID == "b")
        try require(model.placePage("c", on: .right, fraction: 0.5), "The two loaded pages must form a split")
        model.focusSplitPage("b")
        model.closePage("b")
        try require(model.activeID == "c", "Closing a pane must keep focus in the split")
        model.closeTab("a")
        try require(model.activeID == "c", "Closing a background tab must keep focus")

        model.closeTab("c")
        try require(model.activeID == "pin", "The default must switch to a pin after the last regular tab")
        try require(model.reopenClosedPage() && model.activeID == "c")
        preferences.appearance.tabBehavior.newTabAfterLast = true
        model.updatePreferences(preferences)
        model.closeTab("c")
        let placeholder = model.activeID
        try require(model.isNewPage && placeholder != "pin" && placeholder != otherSpaceTab &&
                    model.topLevelPages.count == 2 && model.pinnedPages.map(\.id) == ["pin"],
                    "Closing the last active regular tab must leave a fresh tab in this space")
        try require(model.reopenClosedPage() && model.activeID == "c" &&
                    !model.pages.contains(where: { $0.id == placeholder }) &&
                    model.pages.contains(where: { $0.id == otherSpaceTab }),
                    "Reopening must replace the untouched placeholder and preserve other spaces")
    }

    @MainActor private static func duplicatePlacementAndLazySources(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "Blank A", url: ""),
                       PageRecord(id: "p", title: "Pinned source", url: "about:blank", pinned: true),
                       PageRecord(id: "b", title: "Ordinary source", url: "about:blank"),
                       PageRecord(id: "q", title: "Other pin", url: "about:blank", pinned: true),
                       PageRecord(id: "c", title: "Blank C", url: "")]
        let (store, model) = try await fixture(folder, "duplicates", pages: records)
        defer { model.shutdown() }
        try require(model.canDuplicatePage("p") && !model.canDuplicatePage("missing"))
        model.duplicatePage("p")
        let pinCopy = model.activeID
        try require(!records.map(\.id).contains(pinCopy) && model.activePage?.title == "Pinned source" &&
                    model.activePage?.url == "about:blank" && model.activePage?.pinned == false,
                    "Duplicating a pin must create and select a fresh ordinary record with its address and title")
        try require(model.pages.filter { !$0.pinned }.map(\.id) == [pinCopy, "a", "b", "c"] &&
                    model.pinnedPages.map(\.id) == ["p", "q"] && model.livePageCount == 1 && model.webView(for: "p") == nil,
                    "A pinned duplicate belongs at the first ordinary position without loading its original or reordering pins")
        model.duplicatePage("b")
        let normalCopy = model.activeID
        try require(model.pages.filter { !$0.pinned }.map(\.id) == [pinCopy, "a", "b", normalCopy, "c"] &&
                    model.activePage?.title == "Ordinary source" && model.livePageCount == 2 && model.webView(for: "b") == nil && model.webView(for: "q") == nil,
                    "A background ordinary duplicate belongs directly after its lazy source and loads only the new document")
        model.duplicatePage("a")
        let blankCopy = model.activeID
        try require(model.isNewPage && model.activePage?.title == "Blank A" && model.activePage?.pinned == false &&
                    model.pages.filter { !$0.pinned }.map(\.id) == [pinCopy, "a", blankCopy, "b", normalCopy, "c"] && model.livePageCount == 2,
                    "Duplicating a blank tab must select a fresh blank without creating a WebView")
        for original in records {
            try require(model.pages.first(where: { $0.id == original.id }) == original, "Duplication must preserve every original record")
        }
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == model.pages && snapshot.activeID == blankCopy && snapshot.history.isEmpty,
                    "Duplicate must persist the new session without adding artificial history entries")
    }

    @MainActor private static func duplicateUsesFreshDocument(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "fresh-document", pages: [PageRecord(id: "source", title: "Saved", url: "about:blank")])
        defer { model.shutdown() }
        let source = model.webView(for: "source")!
        try await ready(source)
        _ = try await source.evaluateJavaScript("document.body.innerHTML = '<input id=field>'; document.getElementById('field').value = 'unsent'; window.aerOriginal = 42; document.title = 'Live source title'; null")
        try await wait("The native source must publish its current title") {
            source.title == "Live source title"
        }
        let nativeURL = source.url?.absoluteString
        model.pages[0].title = "Stale saved title"
        model.pages[0].url = "about:blank#stale"
        model.duplicatePage("source")
        let copyID = model.activeID
        let copy = model.webView(for: copyID)!
        try require(copy !== source && model.activePage?.title == "Live source title" && model.activePage?.url == nativeURL,
                    "Duplicate must capture current native metadata even when a model observation is still queued")
        try await ready(copy)
        let copiedMarker = try await copy.evaluateJavaScript("typeof window.aerOriginal") as? String
        let copiedField = try await copy.evaluateJavaScript("document.getElementById('field') === null") as? Bool
        let originalField = try await source.evaluateJavaScript("document.getElementById('field').value") as? String
        try require(copiedMarker == "undefined" && copiedField == true && copy.backForwardList.backList.isEmpty && originalField == "unsent",
                    "A duplicate must have a fresh document and Back list while preserving the source's unsent form")
        model.activatePage("source")
        try require(model.webView(for: "source") === source, "Returning to the source must retain its original native view")
    }

    @MainActor private static func closeOtherPreservesPinsAndReopen(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "A", url: ""),
                       PageRecord(id: "p", title: "P", url: "", pinned: true),
                       PageRecord(id: "b", title: "B", url: ""),
                       PageRecord(id: "q", title: "Q", url: "", pinned: true),
                       PageRecord(id: "c", title: "C", url: ""), PageRecord(id: "d", title: "D", url: "")]
        let (store, model) = try await fixture(folder, "close-other", pages: records, activeID: "d")
        defer { model.shutdown() }
        _ = try await store.execute(["op": "snapshot"])
        try installSessionWriteCounter(at: folder.appendingPathComponent("close-other.sqlite3"))
        var selected: [String] = []
        let observation = model.$activeID.dropFirst().sink { selected.append($0) }
        defer { observation.cancel() }
        try require(model.canCloseOtherPages("b") && !model.canCloseOtherPages("missing"))
        model.closeOtherPages("b")
        try require(model.pages.map(\.id) == ["p", "b", "q"] && model.activeID == "b" && selected == ["b"],
                    "Close Other must preserve all pins and select its surviving target before closing the old active tab")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == model.pages && snapshot.activeID == "b" && (try sessionWriteCount(at: folder.appendingPathComponent("close-other.sqlite3"))) == 1,
                    "Bulk close must write the final durable session once, including when target activation changes focus")
        for expected in ["a", "c", "d"] {
            try require(model.reopenClosedPage() && model.activeID == expected, "Reverse visible closing order must produce predictable nearest-first reopen")
        }
        try require(model.pages == records && !model.canReopenClosedPage,
                    "Reopening all bulk-closed tabs must restore their original metadata and interleaved storage positions")
        model.closeOtherPages("p")
        try require(model.pages.map(\.id) == ["p", "q"] && model.activeID == "p" && !model.canCloseOtherPages("p") && !model.canClosePagesToRight(of: "p"),
                    "A pinned target must retain every pin while closing ordinary tabs only")
    }

    @MainActor private static func closeRightUsesVisibleOrder(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "A", url: ""),
                       PageRecord(id: "p", title: "P", url: "", pinned: true),
                       PageRecord(id: "b", title: "B", url: ""),
                       PageRecord(id: "q", title: "Q", url: "", pinned: true),
                       PageRecord(id: "c", title: "C", url: ""), PageRecord(id: "d", title: "D", url: "")]
        let (store, model) = try await fixture(folder, "close-right", pages: records, activeID: "a")
        defer { model.shutdown() }
        model.openSearch()
        model.searchText = "Keep active draft"
        model.searchEdited = true
        let focus = model.searchFocusToken
        try require(model.canClosePagesToRight(of: "b") && !model.canClosePagesToRight(of: "d") && !model.canClosePagesToRight(of: "missing"))
        model.closePagesToRight(of: "b")
        try require(model.pages.map(\.id) == ["a", "p", "b", "q"] && model.activeID == "a" && model.searchText == "Keep active draft" &&
                    model.searchEdited && model.searchExpanded && model.searchFocusToken == focus,
                    "Closing background tabs to the right must preserve all pins and the surviving active draft and focus")
        try require(model.reopenClosedPage() && model.activeID == "c")
        try require(model.reopenClosedPage() && model.activeID == "d" && model.pages == records,
                    "Close Right must reopen the nearest right-hand tab first and restore original positions")
        model.closePagesToRight(of: "q")
        try require(model.pages.map(\.id) == ["p", "q"] && model.activeID == "q",
                    "Every ordinary tab is visually right of a pin, including records preceding that pin in storage")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == model.pages && snapshot.activeID == "q")
    }

    @MainActor private static func bulkClosePreservesDocumentsAndMetadata(in folder: URL) async throws {
        let records = [PageRecord(id: "pin", title: "Pin", url: "about:blank", pinned: true),
                       PageRecord(id: "target", title: "Target", url: "about:blank"),
                       PageRecord(id: "closing", title: "Stale", url: "about:blank"),
                       PageRecord(id: "lazy", title: "Lazy", url: "about:blank")]
        let (_, model) = try await fixture(folder, "native-close", pages: records, activeID: "target")
        defer { model.shutdown() }
        let target = model.webView(for: "target")!
        try await ready(target)
        _ = try await target.evaluateJavaScript("window.aerSurvivor = 'retained'; null")
        try require(model.placePage("pin", on: .left, fraction: 0.5))
        let pin = model.webView(for: "pin")!
        model.togglePagePin("target")
        model.activatePage("closing")
        try require(model.placePage("lazy", on: .right, fraction: 0.5))
        weak var closingView: WKWebView?
        autoreleasepool { closingView = model.webView(for: "closing") }
        try await ready(closingView!)
        _ = try await closingView!.evaluateJavaScript("document.title = 'Latest closing title'; null")
        try await wait("Closing native metadata") {
            closingView?.title == "Latest closing title"
        }
        let closingURL = closingView?.url?.absoluteString
        model.pages[2].title = "Stale"
        model.pages[2].url = "about:blank#stale"
        model.focusSplitPage("closing")
        autoreleasepool { model.closeOtherPages("target") }
        for _ in 0..<30 where closingView != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(model.pages.map(\.id) == ["pin", "target"] && model.activeID == "target" && model.visiblePageIDs == ["pin", "target"] &&
                    model.livePageCount == 2 && closingView == nil && model.webView(for: "target") === target && model.webView(for: "pin") === pin,
                    "Bulk close must release every other group's native views and retain the complete pinned target group")
        let marker = try await target.evaluateJavaScript("window.aerSurvivor") as? String
        try require(marker == "retained")
        try require(model.reopenClosedPage() && model.activeID == "closing" && model.activePage?.title == "Latest closing title" && model.activePage?.url == closingURL,
                    "Bulk close must snapshot each group's current native titles and URLs")
        try require(model.visiblePageIDs == ["closing", "lazy"] && model.splitLayout != nil && !model.canReopenClosedPage,
                    "A bulk-closed common tab must reopen its complete arrangement in one undo step")
    }

    @MainActor private static func commandsRespectBlockingStates(in folder: URL) async throws {
        let records = [PageRecord(id: "a", title: "A", url: ""), PageRecord(id: "b", title: "B", url: "")]
        let (_, model) = try await fixture(folder, "guards", pages: records)
        defer { model.shutdown() }
        let blocked: [(String, Bool, Bool, BrowserPanel?)] = [
            ("welcome", true, false, nil), ("active import", false, true, nil),
            ("history", false, false, .history), ("settings", false, false, .settings),
            ("create space", false, false, .createSpace), ("downloads", false, false, .downloads)
        ]
        for (state, welcome, importing, panel) in blocked {
            model.welcomePresented = welcome
            model.dataImportBusy = importing
            model.panel = panel
            model.searchText = "Blocked draft"
            model.searchEdited = true
            try require(!model.canSwitchPages && !model.canDuplicatePage("a") && !model.canCloseOtherPages("a") && !model.canClosePagesToRight(of: "a"),
                        "All new tab commands must be unavailable during \(state)")
            invokeAllCommands(model, target: "a")
            try require(model.pages == records && model.activeID == "a" && model.searchText == "Blocked draft" && model.searchEdited && !model.canReopenClosedPage,
                        "Blocked tab commands must leave the session, draft and closed-tab stack intact")
        }
        model.welcomePresented = false
        model.dataImportBusy = false
        model.panel = nil
        invokeAllCommands(model, target: "missing", includeSelection: false)
        try require(model.pages == records && model.activeID == "a" && model.searchText == "Blocked draft" && !model.canReopenClosedPage,
                    "Stale context targets must leave every tab and draft intact")
        // Import setup is now an actual utility tab; browsing is blocked only once an import runs.
        model.showImport()
        try require(model.isImportTabSelected && model.canSwitchPages, "Idle Import must be a switchable tab, not a blocking modal")
        model.selectNumberedPage(2)
        try require(!model.isImportTabSelected && model.activeID == "b" && model.pages == records,
                    "Selecting an ordinary tab must leave idle Import without rewriting the session")
        let preparing = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("preparing.sqlite3")), websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        preparing.pages.append(PageRecord(id: "second", title: "Second", url: ""))
        let before = preparing.pages
        invokeAllCommands(preparing, target: preparing.activeID)
        try require(!preparing.canSwitchPages && preparing.pages == before, "Welcome preparation must block commands before restore")
        preparing.shutdown()
        model.shutdown()
        invokeAllCommands(model, target: "a")
        try require(!model.canSwitchPages && !model.canDuplicatePage("a") && !model.canCloseOtherPages("a") && !model.canClosePagesToRight(of: "a") && model.pages.isEmpty && model.livePageCount == 0,
                    "Shutdown must make every command harmless and unable to allocate another document")
    }

    @MainActor private static func invokeAllCommands(_ model: BrowserModel, target: String, includeSelection: Bool = true) {
        if includeSelection {
            model.selectAdjacentPage(1)
            model.selectNumberedPage(2)
        }
        model.duplicatePage(target)
        model.closeOtherPages(target)
        model.closePagesToRight(of: target)
    }

    @MainActor private static func privateCommandsStayEphemeral(in folder: URL) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("regular.sqlite3"))
        let saved = [PageRecord(id: "regular", title: "Regular pin", url: "", pinned: true)]
        _ = try await store.execute(["op": "save_session", "pages": try json(saved), "activeID": "regular"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: true)
        defer { model.shutdown() }
        await model.restore()
        model.pages = [PageRecord(id: "private-pin", title: "Private pin", url: "", pinned: true),
                       PageRecord(id: "private-tab", title: "Private tab", url: "")]
        model.activeID = "private-tab"
        model.duplicatePage("private-pin")
        let copied = model.activeID
        model.closeOtherPages(copied)
        try require(model.pages.map(\.id) == ["private-pin", copied] && model.activePage?.pinned == false && model.preferences.theme == "dark")
        try require(model.reopenClosedPage() && model.activeID == "private-tab")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == saved && snapshot.activeID == "regular" && snapshot.history.isEmpty,
                    "Private duplication, bulk close and reopen must never write into a regular profile")
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "Blank fixture did not finish loading")
    }

    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: description)
    }

    private static func installSessionWriteCounter(at url: URL) throws {
        try withDatabase(url) { database in
            try require(sqlite3_exec(database, "CREATE TABLE tab_command_writes(value INTEGER); CREATE TRIGGER count_tab_command_writes AFTER UPDATE OF active_id ON session_state BEGIN INSERT INTO tab_command_writes VALUES(1); END;", nil, nil, nil) == SQLITE_OK,
                        "Could not install the real SQLite session-write counter")
        }
    }

    private static func sessionWriteCount(at url: URL) throws -> Int {
        try withDatabase(url) { database in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            try require(sqlite3_prepare_v2(database, "SELECT count(*) FROM tab_command_writes", -1, &statement, nil) == SQLITE_OK)
            try require(sqlite3_step(statement) == SQLITE_ROW)
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    private static func withDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var database: OpaquePointer?
        try require(sqlite3_open(url.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        guard let database else { throw TestFailure(description: "Missing fixture database") }
        sqlite3_busy_timeout(database, 5000)
        return try body(database)
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
