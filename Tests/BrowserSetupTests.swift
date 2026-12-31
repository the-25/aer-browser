import AppKit
import Foundation
import WebKit

@main struct BrowserSetupTests {
    @MainActor static func main() async {
        do { try await run() } catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-setup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("setup.sqlite3"))
        let fresh = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        try require(fresh.preparingWelcome, "First launch must wait for setup state without flashing Search")
        fresh.panel = .settings
        await fresh.restore()
        try require(fresh.welcomePresented && !fresh.preparingWelcome && !fresh.welcomeCanDismiss && fresh.panel == nil,
                    "No startup sheet may remain above first-run welcome")
        let firstID = fresh.activeID
        fresh.newPage(); fresh.openSearch(); fresh.toggleTabs(); fresh.closePage(firstID)
        try require(fresh.pages.count == 1 && fresh.activeID == firstID && !fresh.searchExpanded && !fresh.tabsPresented,
                    "Global browser actions must not steal focus or mutate tabs behind welcome")
        fresh.dismissWelcome()
        try require(fresh.welcomePresented, "First-run setup must not be dismissed without completion")
        fresh.navigationFailed(firstID, message: "This page took too long to respond. Try again.")
        fresh.updatePreferences(Preferences(theme: "dark", searchEngine: "yandex", palette: "graphite", language: "ru"))
        try require(AerL10n.language == "ru", "Changing preferences switches shared copy immediately")
        try require(fresh.pages[0].title == "Новая вкладка", "Generated blank-tab copy switches with the language")
        try require(fresh.pageError == "Страница слишком долго не отвечает. Попробуйте снова.", "Existing navigation errors switch with the language")
        var englishPreferences = fresh.preferences
        englishPreferences.language = "en"
        fresh.updatePreferences(englishPreferences)
        try require(fresh.pageError == "This page took too long to respond. Try again." && fresh.pages[0].title == "New Tab", "Existing app copy switches back to English from its original keys")
        englishPreferences.language = "ru"
        fresh.updatePreferences(englishPreferences)
        let importedBookmark = ImportedSite(title: "Imported bookmark", url: "https://bookmark.example/")
        try await fresh.importBrowserData(BrowserImportPayload(browser: .chrome, history: [], sites: [importedBookmark]))
        let welcomeFocus = fresh.searchFocusToken
        await fresh.completeSetup()
        try require(!fresh.welcomePresented && !fresh.setupSaving && fresh.setupError == nil)
        try require(fresh.isNewPage && !fresh.searchExpanded && fresh.panel == nil &&
                    fresh.searchFocusToken == welcomeFocus + 1,
                    "Completing Welcome must focus the new tab's search field immediately")
        try require(HomeBackground.selected(in: fresh.preferences) == .opal,
                    "First-run setup must select Opal")
        let complete = try await store.execute(["op": "snapshot"])
        try require(complete.setupCompleted == true && complete.preferences.palette == "graphite" && complete.preferences.searchEngine == "yandex" && complete.preferences.language == "ru")
        try require(HomeBackground.selected(in: complete.preferences) == .opal,
                    "The first-run wallpaper must persist")
        try require(complete.preferences.appearance.hiddenHomeItems == [.bookmarks] && !fresh.hasCustomSpaces,
                    "First-run completion must hide bookmarks and leave spaces unavailable until created")
        try require(complete.bookmarks.map(\.url) == [importedBookmark.url],
                    "The hidden bookmarks button must leave the imported bookmark intact")
        let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        await reopened.restore()
        try require(reopened.preferences.language == "ru" && AerL10n.language == "ru", "Restore synchronizes persisted language with shared copy")
        try require(!reopened.welcomePresented && reopened.panel == nil,
                    "Completed setup must not appear on later launches")
        reopened.showWelcome(); reopened.dismissWelcome()
        try require(!reopened.welcomePresented && reopened.welcomeCanDismiss && reopened.panel == nil,
                    "Closing a replay early must return to browsing")
        var restoredControls = reopened.preferences
        restoredControls.appearance.hiddenHomeItems = [.reload]
        HomeBackground.frost.select(in: &restoredControls)
        reopened.updatePreferences(restoredControls)
        reopened.showWelcome()
        let replayFocus = reopened.searchFocusToken
        await reopened.completeSetup()
        try require(!reopened.welcomePresented && reopened.panel == nil &&
                    reopened.searchFocusToken == replayFocus + 1 &&
                    reopened.preferences.appearance.hiddenHomeItems == [.reload] &&
                    HomeBackground.selected(in: reopened.preferences) == .frost,
                    "Completing a replay must refocus search and preserve home controls and wallpaper")
        reopened.openSearch()
        try require(reopened.searchExpanded, "Search must be available immediately after replay")

        let imports = CoreStore(databaseURL: folder.appendingPathComponent("imports.sqlite3"))
        let existing = [PageRecord(id: "home", title: "New Tab", url: ""),
                        PageRecord(id: "saved", title: "Existing title", url: "https://saved.example/")]
        _ = try await imports.execute(["op": "save_session", "pages": try json(existing), "activeID": "home"])
        let model = BrowserModel(store: imports, websiteDataStore: .nonPersistent())
        await model.restore()
        model.openSearch(); model.searchText = "unfinished draft"; model.searchEdited = true
        var russianPreferences = model.preferences
        russianPreferences.language = "ru"
        model.updatePreferences(russianPreferences)
        try require(model.pages[1].title == "Existing title" && model.pages[1].url == "https://saved.example/" && model.searchText == "unfinished draft", "Language changes preserve website titles, addresses, and search drafts")
        let token = model.searchFocusToken
        let payload = BrowserImportPayload(browser: .chrome,
            history: [ImportedVisit(title: "Old visit", url: "https://history.example/", visitedAt: 1_700_000_000)],
            sites: [ImportedSite(title: "Imported bookmark", url: "https://bookmark.example/")])
        let tabs = [ImportedTab(title: "Imported title", url: "https://saved.example/", pinned: true),
                    ImportedTab(title: "New pin", url: "https://new.example/", pinned: true)]
        let pending = Task { try await model.importBrowserData(payload, tabs: tabs) }
        while !model.dataImportBusy { await Task.yield() }
        model.newPage(); model.closePage("home")
        model.pages[0].title = "A title changed while importing"
        try await pending.value
        try require(model.activeID == "home" && model.pages.count == 3 && model.livePageCount == 0)
        try require(model.searchText == "unfinished draft" && model.searchEdited && model.searchExpanded && model.searchFocusToken == token,
                    "Import must preserve draft, focus, active tab and lazy WebViews")
        try require(model.pages[0].title == "A title changed while importing" && model.pages[1].id == "saved" && model.pages[1].title == "Existing title" && model.pages[1].pinned,
                    "Import must merge pins without replacing current records or existing titles")
        let saved = try await imports.execute(["op": "snapshot"])
        try require(saved.pages == model.pages && saved.activeID == "home" && saved.history.count == 1 && saved.history[0].visitedAt == 1_700_000_000)
        let stableIDs = model.pages.map(\.id)
        try await model.importBrowserData(payload, tabs: tabs)
        let repeated = try await imports.execute(["op": "snapshot"])
        try require(model.pages.map(\.id) == stableIDs && repeated.history.count == 1, "Repeated import must not duplicate data")
        let beforeInvalid = model.pages
        do {
            try await model.importBrowserData(BrowserImportPayload(browser: .safari, history: [], sites: [ImportedSite(title: "Invalid", url: "file:///private/data")]))
            throw TestFailure(description: "Invalid import unexpectedly succeeded")
        } catch is CoreStoreError { }
        try require(model.pages == beforeInvalid && !model.dataImportBusy, "Rejected import must leave UI state intact and unlock controls")
        let afterInvalid = try await imports.execute(["op": "snapshot"])
        try require(afterInvalid.pages == repeated.pages && afterInvalid.history == repeated.history)

        let bad = CoreStore(databaseURL: folder.appendingPathComponent("directory.sqlite3"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("directory.sqlite3"), withIntermediateDirectories: true)
        let failed = BrowserModel(store: bad, websiteDataStore: .nonPersistent())
        await failed.restore(); failed.showWelcome(); await failed.completeSetup()
        try require(failed.welcomePresented && failed.setupError != nil && !failed.setupSaving,
                    "Setup write failures must keep welcome open with retry state")
        AerL10n.language = "en"
        print("PASS: durable welcome/language, immediate copy, replay, guarded browser actions, import merge/draft/lazy views/idempotence and failure recovery")
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
