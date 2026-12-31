import AppKit
import Foundation
import WebKit

@main struct PrivateBrowsingTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
            throw TestFailure(description: "Local fixture port required")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-private-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            AerL10n.language = "en"
            try? FileManager.default.removeItem(at: folder)
        }
        try await verifyMemoryStore(in: folder)
        try await verifyPrivateModel(in: folder, port: port)
        try await verifyPrivateTeardown()
        try await verifyRegularPersistence(in: folder, port: port)
        print("PASS: real memory SQLite stores create no database files, retain live state and start clean independently")
        print("PASS: private blank start/preferences, no local history/session/import/setup writes, separate cookies and native private popup store")
        print("PASS: private shutdown releases native pages/closed tabs/drafts and blocks late restore/actions; regular browsing still persists")
    }

    private static func verifyMemoryStore(in folder: URL) async throws {
        let memoryFolder = folder.appendingPathComponent("memory")
        try FileManager.default.createDirectory(at: memoryFolder, withIntermediateDirectories: true)
        let previousDirectory = FileManager.default.currentDirectoryPath
        try require(FileManager.default.changeCurrentDirectoryPath(memoryFolder.path), "Memory fixture directory must be active")
        defer { FileManager.default.changeCurrentDirectoryPath(previousDirectory) }
        let memory = CoreStore(inMemory: ())
        let record = PageRecord(id: "private-memory", title: "Private memory sentinel", url: "https://private.invalid/memory", pinned: true)
        _ = try await memory.execute(["op": "save_session", "pages": try json([record]), "activeID": record.id])
        _ = try await memory.execute(["op": "visit", "url": record.url, "title": record.title])
        let sameStore = try await memory.execute(["op": "snapshot"])
        // Normalizing a pinned HTTP(S) tab remembers its starting URL even
        // when SQLite is in memory; retain strict equality on every other field.
        var expected = record
        expected.setPinned(true)
        try require(expected.pinnedURL == record.url, "A real pin must retain its starting URL")
        try require(sameStore.pages == [expected] && sameStore.activeID == record.id &&
                    sameStore.pages.first?.pinnedURL == "https://private.invalid/memory" &&
                    sameStore.history.map(\.url) == [record.url],
                    "A memory database must preserve its live connection's state and normalize the pin")
        let independent = try await CoreStore(inMemory: ()).execute(["op": "snapshot"])
        try require(independent.pages.isEmpty && independent.history.isEmpty,
                    "A new memory database must not recover another private session")
        try require(try FileManager.default.contentsOfDirectory(atPath: memoryFolder.path).isEmpty,
                    "A memory database must not create a SQLite file, journal or named :memory: profile")
    }

    @MainActor private static func verifyPrivateModel(in folder: URL, port: Int) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("regular.sqlite3"))
        let regularPin = PageRecord(id: "regular-pin", title: "Regular pin sentinel", url: "", pinned: true)
        let inherited = Preferences(theme: "light", searchEngine: "yandex", motionDuration: 0.32, palette: "milk", language: "ru")
        var privatePreferences = inherited
        privatePreferences.theme = "dark"
        _ = try await store.execute(["op": "save_session", "pages": try json([regularPin]), "activeID": regularPin.id])
        _ = try await store.execute(["op": "visit", "url": "https://regular.invalid/history", "title": "Regular history sentinel"])
        _ = try await store.execute(["op": "complete_setup", "preferences": try json(inherited)])
        let regularBefore = try await store.execute(["op": "snapshot"])
        let regularData = WKWebsiteDataStore.nonPersistent()
        let privateData = WKWebsiteDataStore.nonPersistent()
        let cookie = HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "aer_private_test", .value: "regular-login", .expires: Date(timeIntervalSinceNow: 3600)])!
        await regularData.httpCookieStore.setCookie(cookie)

        AerL10n.language = "ru"
        let model = BrowserModel(store: store, websiteDataStore: privateData, automaticallyShowWelcome: true,
                                 isPrivate: true, initialPreferences: inherited)
        try require(AerL10n.language == "ru", "Creating a private window must not reset the regular window's global language")
        try require(!model.preparingWelcome && model.preferences == privatePreferences,
                    "A private window must normalize inherited light appearance to dark before presentation while retaining its search and language preferences")
        await model.restore()
        try require(model.isPrivate && model.pages.count == 1 && model.isNewPage && model.pinnedPages.isEmpty,
                    "A private window must start blank without restoring regular tabs or pins")
        try require(model.history.isEmpty && !model.welcomePresented && !model.needsStorageRecovery && model.storageError == nil,
                    "Private restore must not expose regular history or require welcome/storage setup")
        try require(model.preferences == privatePreferences, "Private restore must retain its fixed dark appearance and inherited search/language preferences")
        model.openSearch()
        try require(model.filteredPages.count == 1 && model.history.isEmpty,
                    "Private Search must not receive regular history or saved pages")
        model.showWelcome()
        try require(!model.welcomePresented, "Private windows must reject welcome even when called outside the UI")
        await model.completeSetup()
        var changed = inherited
        changed.theme = "system"
        changed.searchEngine = "google"
        changed.palette = "graphite"
        changed.language = "en"
        model.updatePreferences(changed)
        try require(model.preferences.theme == "dark" && model.preferences.searchEngine == "google" && model.preferences.palette == "milk",
                    "Private settings must retain fixed dark appearance and its original palette while allowing a session-only search choice")
        try require(model.preferences.language == "ru" && AerL10n.language == "ru",
                    "A private settings change cannot mutate the process-wide regular language")
        var importRejected = false
        do {
            try await model.importBrowserData(BrowserImportPayload(browser: .chrome,
                history: [ImportedVisit(title: "Imported private sentinel", url: "https://private.invalid/import", visitedAt: 1)],
                sites: [ImportedSite(title: "Imported pin sentinel", url: "https://private.invalid/pin")]))
        } catch { importRejected = true }
        try require(importRejected && model.history.isEmpty && model.pinnedPages.isEmpty,
                    "Private imports must be rejected without exposing history or pins")

        let url = URL(string: "http://127.0.0.1:\(port)/same-document")!
        model.navigate(url)
        try await wait("Private local page must load") { model.webView(for: model.activeID)?.title == "Same document result" && !model.loading }
        let firstID = model.activeID
        let firstView = model.webView(for: firstID)!
        try require(!firstView.configuration.websiteDataStore.isPersistent && firstView.configuration.websiteDataStore === privateData,
                    "Private pages must use the supplied shared nonpersistent cookie store")
        let privateCookies = await privateData.httpCookieStore.allCookies()
        try require(!privateCookies.contains(where: { $0.name == cookie.name }), "Private pages must not inherit regular login cookies")
        let privateCookie = HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "aer_private_test", .value: "private-login"])!
        await privateData.httpCookieStore.setCookie(privateCookie)
        let regularCookies = await regularData.httpCookieStore.allCookies()
        try require(regularCookies.first(where: { $0.name == cookie.name })?.value == "regular-login",
                    "Private cookie changes must not overwrite the regular login")
        model.navigationFinished(firstID)
        model.togglePagePin(firstID)
        model.newPage()
        model.closePage(firstID)
        try require(model.reopenClosedPage() && model.activeID == firstID,
                    "Private closed tabs may reopen within their current memory session")
        model.clearHistory()
        model.newPage()
        let popupConfiguration = WKWebViewConfiguration()
        let popup = model.openFromWebsite(configuration: popupConfiguration, request: URLRequest(url: URL(string: "about:blank")!))
        try require(popup?.configuration.websiteDataStore === privateData,
                    "Website-created private tabs must not accept a configuration that escapes the private cookie store")
        _ = try await store.execute(["op": "snapshot"])
        await Task.yield()
        try require(model.history.isEmpty, "Completed private navigation must never enter the history list")
        let regularAfter = try await store.execute(["op": "snapshot"])
        try require(regularAfter.pages == regularBefore.pages && regularAfter.activeID == regularBefore.activeID &&
                    regularAfter.history == regularBefore.history && regularAfter.preferences == regularBefore.preferences &&
                    regularAfter.setupCompleted == regularBefore.setupCompleted && regularAfter.siteZoom == regularBefore.siteZoom,
                    "Private navigation, tabs, settings, imports and setup cannot mutate a supplied regular profile")
        let secondMemory = CoreStore(inMemory: ())
        let second = BrowserModel(store: secondMemory, websiteDataStore: privateData,
                                  isPrivate: true, initialPreferences: inherited)
        await second.restore()
        second.pages[0].url = "about:blank"
        let secondStore = second.webView(for: second.activeID)!.configuration.websiteDataStore
        let sharedCookies = await secondStore.httpCookieStore.allCookies()
        try require(sharedCookies.first(where: { $0.name == cookie.name })?.value == "private-login" && second.history.isEmpty,
                    "Private windows may share the current ephemeral login without sharing navigation history")
        second.navigate(url)
        try await wait("The second private page must finish local navigation") { second.canZoomPage && !second.loading }
        second.zoomIn()
        try require(second.pageZoom == 1.1, "Private zoom must remain usable within its current window")
        second.updatePreferences(changed)
        second.newPage()
        let unusedMemory = try await secondMemory.execute(["op": "snapshot"])
        try require(unusedMemory.pages.isEmpty && unusedMemory.history.isEmpty && unusedMemory.preferences == Preferences() && unusedMemory.siteZoom.isEmpty,
                    "Private tabs, visits, settings and zoom must not enter the storage queue even when its database is memory-only")
        second.shutdown()
        model.shutdown()
    }

    @MainActor private static func verifyPrivateTeardown() async throws {
        let memory = CoreStore(inMemory: ())
        let otherDownloads = DownloadManager()
        let inherited = Preferences(theme: "dark", searchEngine: "yandex", language: "ru")
        let model = BrowserModel(store: memory, downloadManager: otherDownloads,
                                 isPrivate: true, initialPreferences: inherited)
        var windowRequests = 0
        model.onNewPrivateWindow = { windowRequests += 1 }
        model.newPrivateWindow()
        try require(windowRequests == 1, "The private-window command must reach the app callback")
        await model.restore()
        try require(model.downloads !== otherDownloads, "Private download metadata must never reuse a regular manager")
        model.pages[0].url = "about:blank"
        let originalID = model.activeID
        weak var releasedView: WKWebView?
        autoreleasepool { releasedView = model.webView(for: originalID) }
        try require(releasedView != nil && releasedView?.configuration.websiteDataStore.isPersistent == false,
                    "Omitting a private data store must create a native page with ephemeral storage")
        let freshCookies = await releasedView!.configuration.websiteDataStore.httpCookieStore.allCookies()
        try require(freshCookies.isEmpty, "A fresh private cookie store cannot recover a previous private login")
        model.newPage()
        model.closePage(originalID)
        try require(model.canReopenClosedPage, "The teardown fixture must contain a closed private tab")
        model.pages[0].url = "about:blank"
        autoreleasepool { releasedView = model.webView(for: model.activeID) }
        model.searchText = "private draft sentinel"
        model.searchEdited = true
        model.shutdown()
        model.shutdown()
        await model.restore()
        model.newPage()
        model.openExternalURLs([URL(string: "https://private.invalid/late")!])
        model.navigationFailed(originalID, message: "Late private failure")
        model.newPrivateWindow()
        try require(model.pages.isEmpty && model.history.isEmpty && model.livePageCount == 0 && !model.canReopenClosedPage &&
                    model.searchText.isEmpty && model.pageError == nil && model.webView(for: originalID) == nil && windowRequests == 1,
                    "Closing a private model must discard its tabs, history, draft and closed stack and reject late callbacks/actions")
        try await wait("Private shutdown must release the native document") { releasedView == nil }
        let snapshot = try await memory.execute(["op": "snapshot"])
        try require(snapshot.pages.isEmpty && snapshot.history.isEmpty && snapshot.preferences == Preferences(),
                    "Private session changes must not enqueue session, history or preference commands even to its memory database")
    }

    @MainActor private static func verifyRegularPersistence(in folder: URL, port: Int) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("regular-regression.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        let url = URL(string: "http://127.0.0.1:\(port)/same-document?regular=1")!
        model.navigate(url)
        try await wait("The regular page must finish its local navigation") { model.webView(for: model.activeID)?.title == "GET result" && !model.loading }
        model.navigationFinished(model.activeID)
        model.togglePagePin(model.activeID)
        let changed = Preferences(theme: "dark", searchEngine: "yandex", palette: "milk", language: "ru")
        model.updatePreferences(changed)
        try await wait("The regular comparison session must finish saving") { !model.hasUnsavedSession && model.sessionSaveError == nil }
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(!model.isPrivate && snapshot.pages.first?.url == url.absoluteString && snapshot.pages.first?.pinned == true &&
                    snapshot.history.contains(where: { $0.url == url.absoluteString }) && snapshot.preferences == changed,
                    "Regular browsing must continue persisting its session, pins, visits and preferences")
        model.shutdown()
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    @MainActor private static func wait(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(predicate(), message)
    }
}
