import AppKit
import Foundation
import SQLite3
import WebKit

@main struct ClosedTabsTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-closed-tabs-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await lifoAndPersistence(in: folder)
        try await pinPositionsAndCollisions(in: folder)
        try await finalBlankAndDraft(in: folder)
        try await guardsAndInvalidClose(in: folder)
        try await splitAndNativeViewRelease(in: folder)
        try await liveMetadataSnapshot(in: folder)
        try await earlyRestoreAndRecovery(in: folder)
        try await failedStorageRecovery(in: folder)
        try await boundedRecentTabs(in: folder)
        print("PASS: closed tabs restore LIFO, URL/title/pins/order, fresh native views, final-tab placeholders, guards, startup recovery and durable sessions without artificial visits")
    }

    @MainActor private static func fixture(_ folder: URL, _ name: String, pages: [PageRecord], activeID: String? = nil) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: folder.appendingPathComponent(name + ".sqlite3"))
        _ = try await store.execute(["op": "save_session", "pages": try jsonValue(pages), "activeID": activeID ?? pages[0].id])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        return (store, model)
    }

    @MainActor private static func lifoAndPersistence(in folder: URL) async throws {
        let original = [PageRecord(id: "a", title: "A", url: "about:blank"),
                        PageRecord(id: "b", title: "B", url: "about:blank"),
                        PageRecord(id: "c", title: "C", url: "about:blank")]
        let (store, model) = try await fixture(folder, "lifo", pages: original)
        _ = try await store.execute(["op": "visit", "url": "https://history.invalid/", "title": "Keep visit"])
        model.updatePreferences(Preferences(theme: "dark", palette: "graphite"))
        try require(!model.canReopenClosedPage && !model.reopenClosedPage(), "An empty closed-tab stack must be unavailable and leave the session intact")
        model.openSearch()
        model.searchText = "Active draft"
        model.searchEdited = true
        model.closePage("b")
        try require(model.searchText == "Active draft" && model.searchEdited && model.searchExpanded,
                    "Closing a background page must preserve the active search draft")
        model.closePage("c")
        try require(model.pages.map(\.id) == ["a"] && model.canReopenClosedPage)
        try require(model.reopenClosedPage() && model.pages.map(\.id) == ["a", "c"] && model.activeID == "c",
                    "Reopen must select the most recently closed page at its clamped original position")
        try require(model.reopenClosedPage() && model.pages == original && model.activeID == "b" && !model.canReopenClosedPage,
                    "Repeated reopen must recover earlier tabs in their original order and consume the stack")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == original && snapshot.activeID == "b" && snapshot.history.count == 1 && snapshot.preferences.theme == "dark" && snapshot.preferences.palette == "graphite",
                    "Reopen must persist the complete session while preserving history and preferences")
        let nextLaunch = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await nextLaunch.restore()
        try require(nextLaunch.pages == original && !nextLaunch.canReopenClosedPage && nextLaunch.livePageCount == 1,
                    "The restored session must remain lazy and closed-tab metadata must stay memory-only")
    }

    @MainActor private static func pinPositionsAndCollisions(in folder: URL) async throws {
        let original = [PageRecord(id: "a", title: "A", url: ""),
                        PageRecord(id: "p", title: "Pinned", url: "about:blank", pinned: true),
                        PageRecord(id: "b", title: "B", url: ""),
                        PageRecord(id: "q", title: "Second pin", url: "about:blank", pinned: true),
                        PageRecord(id: "c", title: "C", url: "")]
        let (_, model) = try await fixture(folder, "pins", pages: original)
        model.closePage("q")
        try require(model.reopenClosedPage() && model.pages == original && model.pinnedPages.map(\.id) == ["p", "q"],
                    "Reopening a pin must retain both pin-group and ordinary session order")
        model.closePage("p")
        model.pages.append(PageRecord(id: "p", title: "New same ID", url: ""))
        try require(model.reopenClosedPage(), "A stale ID collision must not prevent recovery")
        try require(Set(model.pages.map(\.id)).count == model.pages.count && model.activeID != "p" && model.activePage?.title == "Pinned" && model.activePage?.pinned == true,
                    "Reopen must assign a fresh identity on collision and preserve both records")
        try require(model.pages.first(where: { $0.id == "p" })?.title == "New same ID")
        model.closePage("q")
        model.pages.removeAll { $0.id == "a" || $0.id == "b" || $0.id == "c" }
        model.pages.append(PageRecord(id: "new-pin", title: "Later pin", url: "", pinned: true))
        try require(model.reopenClosedPage() && model.pinnedPages.map(\.title) == ["Pinned", "Second pin", "Later pin"],
                    "When other tabs change, the original pin-group index must clamp naturally without reordering survivors")
    }

    @MainActor private static func finalBlankAndDraft(in folder: URL) async throws {
        let only = PageRecord(id: "only", title: "Only tab", url: "about:blank", pinned: true)
        let (_, model) = try await fixture(folder, "last", pages: [only])
        model.closePage("only")
        let automaticID = model.activeID
        try require(model.isNewPage && model.livePageCount == 0)
        try require(model.reopenClosedPage() && model.pages == [only] && model.activeID == "only" && !model.pages.contains(where: { $0.id == automaticID }),
                    "Reopening the last closed tab must replace its untouched automatic blank")
        model.closePage("only")
        let draftID = model.activeID
        model.searchText = "A draft that must survive"
        model.searchEdited = true
        try require(model.reopenClosedPage() && model.pages.contains(where: { $0.id == draftID }) && model.pages.count == 2,
                    "An automatic blank with user input must become a real tab rather than be removed")
        let (_, intentional) = try await fixture(folder, "intentional-blank", pages: [PageRecord(id: "empty", title: "New Tab", url: "")])
        intentional.closePage("empty")
        try require(intentional.reopenClosedPage() && intentional.pages.map(\.id) == ["empty"] && intentional.livePageCount == 0,
                    "An intentionally closed blank must reopen without accumulating replacement blanks or native views")
        intentional.closePage("empty")
        intentional.newPage()
        let newID = intentional.activeID
        try require(intentional.reopenClosedPage() && intentional.pages.contains(where: { $0.id == newID }),
                    "An explicitly created blank must never be mistaken for a replacement placeholder")
        let (_, backgroundDraft) = try await fixture(folder, "background-draft", pages: [only])
        backgroundDraft.closePage("only")
        let editedBlankID = backgroundDraft.activeID
        backgroundDraft.searchText = "A draft was entered here"
        backgroundDraft.searchEdited = true
        backgroundDraft.newPage()
        try require(backgroundDraft.reopenClosedPage() && backgroundDraft.pages.contains(where: { $0.id == editedBlankID }),
                    "An edited replacement blank must remain a real tab after the user switches away")
    }

    @MainActor private static func guardsAndInvalidClose(in folder: URL) async throws {
        let pages = [PageRecord(id: "a", title: "A", url: ""), PageRecord(id: "b", title: "B", url: "")]
        let (_, model) = try await fixture(folder, "guards", pages: pages)
        model.closePage("missing")
        try require(!model.canReopenClosedPage, "An invalid close must not create a reopen entry")
        model.closePage("b")
        let current = model.pages
        for blockingState in ["welcome", "import"] {
            model.welcomePresented = blockingState == "welcome"
            model.dataImportBusy = blockingState == "import"
            try require(!model.canReopenClosedPage && !model.reopenClosedPage(), "Welcome and import must disable reopen")
            model.closePage("a")
            try require(model.pages == current, "Blocked close must not mutate pages or closed-tab history")
        }
        model.welcomePresented = false
        model.dataImportBusy = false
        try require(model.reopenClosedPage() && model.activeID == "b" && !model.canReopenClosedPage,
                    "Blocking must preserve the stack for a later valid reopen")
        let preparing = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("preparing.sqlite3")), websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        let startup = preparing.pages
        preparing.closePage(preparing.activeID)
        try require(!preparing.canReopenClosedPage && !preparing.reopenClosedPage() && preparing.pages == startup,
                    "Preparing welcome must reject close and reopen")
    }

    @MainActor private static func splitAndNativeViewRelease(in folder: URL) async throws {
        let original = [PageRecord(id: "a", title: "A", url: "about:blank"), PageRecord(id: "b", title: "B", url: "about:blank"), PageRecord(id: "c", title: "C", url: "about:blank")]
        let (_, model) = try await fixture(folder, "split", pages: original)
        try require(model.placePage("b", on: .right, fraction: 0.5))
        let partner = model.webView(for: "a")!
        weak var closedView: WKWebView?
        autoreleasepool {
            closedView = model.webView(for: "b")
            model.closePage("b")
        }
        for _ in 0..<20 where closedView != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(model.splitLayout == nil && model.activeID == "a" && model.livePageCount == 1 && closedView == nil,
                    "Close must collapse the split and release its native view instead of keeping it in the reopen stack")
        try require(model.placePage("c", on: .bottom, fraction: 0.5))
        let retainedLayout = model.splitLayout
        try require(model.reopenClosedPage() && model.activeID == "b" && model.splitLayout == nil && model.livePageCount == 3,
                    "Reopening a physically closed leaf must select a fresh ordinary page while leaving saved groups intact")
        try require(model.visiblePageIDs == ["b"], "Reopen must present only the selected recovered page")
        model.activatePage("a")
        try require(model.webView(for: "a") === partner && model.splitLayout == retainedLayout && model.visiblePageIDs == ["a", "c"],
                    "Reopening a physical leaf must preserve the surviving native documents and saved arrangement")
    }

    @MainActor private static func earlyRestoreAndRecovery(in folder: URL) async throws {
        let url = folder.appendingPathComponent("early.sqlite3")
        let saved = [PageRecord(id: "saved", title: "Saved", url: "", pinned: true)]
        let store = CoreStore(databaseURL: url)
        _ = try await store.execute(["op": "save_session", "pages": try jsonValue(saved), "activeID": "saved"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        model.newPage()
        let earlyID = model.activeID
        model.closePage(earlyID)
        try require(model.reopenClosedPage() && model.activeID == earlyID)
        model.searchText = "Keep early draft"
        model.searchEdited = true
        let beforeRestore = try await store.execute(["op": "snapshot"])
        try require(beforeRestore.pages == saved, "Early close and reopen must never write over an unrestored durable session")
        await model.restore()
        try require(model.pages.contains(where: { $0.id == "saved" }) && model.pages.contains(where: { $0.id == earlyID }) && model.activeID == earlyID && model.searchText == "Keep early draft" && model.searchEdited,
                    "Restore must merge saved tabs and early reopened tabs while preserving the current draft")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages == model.pages && Set(snapshot.pages.map(\.id)).count == snapshot.pages.count)
        model.closePage("saved")
        model.closePage(earlyID)
        for page in model.pages where page.url.isEmpty { model.closePage(page.id) }
        while model.canReopenClosedPage { try require(model.reopenClosedPage()) }
        try require(model.pages.contains(where: { $0.id == "saved" }) && model.pages.contains(where: { $0.id == earlyID }),
                    "Closing the entire visible session must permit recovery of all real tabs")
    }

    @MainActor private static func liveMetadataSnapshot(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "metadata", pages: [PageRecord(id: "live", title: "Saved title", url: "about:blank")])
        let view = model.webView(for: "live")!
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await view.evaluateJavaScript("document.title = 'Latest document title'; location.hash = 'current'; null")
        // Script completion can arrive before WKWebView publishes its title
        // and same-document URL. Wait for the native metadata being tested.
        let metadataDeadline = Date().addingTimeInterval(4)
        while Date() < metadataDeadline,
              view.title != "Latest document title" || view.url?.absoluteString.contains("current") != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(view.title == "Latest document title", "The native title must reflect the fixture before testing the close snapshot")
        let nativeURL = view.url?.absoluteString
        try require(nativeURL?.contains("current") == true, "The native document must have a new address before testing the close snapshot")
        // A WebKit observation may still be queued when a user closes the tab.
        // Make that stale metadata explicit while keeping the real document.
        model.pages[0].title = "Stale title"
        model.pages[0].url = "about:blank#stale"
        model.closePage("live")
        try require(model.reopenClosedPage() && model.activePage?.title == "Latest document title" && model.activePage?.url == nativeURL,
                    "Close must snapshot current native URL/title before stop clears navigation metadata: \(String(describing: model.activePage))")
    }

    @MainActor private static func failedStorageRecovery(in folder: URL) async throws {
        let url = folder.appendingPathComponent("failed-restore.sqlite3")
        let saved = [PageRecord(id: "durable", title: "Durable pin", url: "", pinned: true)]
        let initialStore = CoreStore(databaseURL: url)
        _ = try await initialStore.execute(["op": "save_session", "pages": try jsonValue(saved), "activeID": "durable"])
        _ = try await initialStore.execute(["op": "complete_setup", "preferences": try jsonValue(Preferences(palette: "graphite"))])
        var blocker: OpaquePointer?
        try require(sqlite3_open(url.path, &blocker) == SQLITE_OK)
        defer { sqlite3_close(blocker) }
        try require(sqlite3_exec(blocker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        let store = CoreStore(databaseURL: url)
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        await model.restore()
        try require(model.storageError != nil && !model.preparingWelcome)
        model.newPage()
        let earlyID = model.activeID
        model.closePage(earlyID)
        try require(model.reopenClosedPage())
        model.searchText = "Recovery draft"
        model.searchEdited = true
        try require(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        let untouched = try await initialStore.execute(["op": "snapshot"])
        try require(untouched.pages == saved, "Reopen after storage failure must not replace the durable session")
        await model.restore()
        let recovered = try await store.execute(["op": "snapshot"])
        try require(model.storageError == nil && model.activeID == earlyID && model.searchText == "Recovery draft" && model.searchEdited && model.pages.contains(where: { $0.id == "durable" }) && recovered.pages == model.pages && recovered.preferences.palette == "graphite",
                    "Storage retry must preserve durable pins/settings and the early reopened page with its current draft")
    }

    private static func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    @MainActor private static func boundedRecentTabs(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "bounded", pages: [PageRecord(id: "anchor", title: "Anchor", url: "")])
        for index in 0..<60 {
            model.newPage()
            model.pages[model.pages.count - 1].title = "Closed \(index)"
            model.closePage(model.activeID)
        }
        var reopened = 0
        while model.reopenClosedPage() { reopened += 1 }
        try require((25...50).contains(reopened) && model.pages.last?.title == "Closed 59",
                    "Closed-tab metadata must have a bounded capacity while retaining the most recent entries")
    }
}
