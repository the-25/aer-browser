import AppKit
import Foundation
import SQLite3
import WebKit

@main struct BrowserImportSessionTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-import-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try writeBookmarks(folder.appendingPathComponent("First.html"), site: "https://first.test/", title: "First site")
        let second = try writeBookmarks(folder.appendingPathComponent("Second.html"), site: "https://second.test/", title: "Second site")
        let slow = try writeBookmarks(folder.appendingPathComponent("Slow.html"), site: "https://stale.test/", title: "Stale site", padding: 14 * 1024 * 1024)
        let export = try writeSafariExport(folder.appendingPathComponent("SafariExport"), visitedAt: 1_700_000_000.25)
        try await previewAndSelection(folder, first: first, second: second)
        try await cancellationAndReplacement(first: first, second: second, slow: slow)
        try await selectedDataOnly(folder, export: export)
        try await explicitImportAndRepeatGuard(folder, first: first)
        try await readerAndImportRecovery(folder, first: first)
        try await directBrowserImport(folder)
        try await directSafariNativeImport(folder)
        try await directPermissionRecovery(folder)
        try await unsupportedChromeRecovery(folder)
        try await cancelledAutomaticImport(folder, slow: slow)
        print("PASS: direct/profile-choice no-write previews, explicit selected-data import, stale-read cancellation, independent category toggles, repeat guard and error recovery")
        print("PASS: canonical Safari history/bookmark import, permission retry, encrypted/oversized Chrome recovery and cancelled direct-preview isolation")
    }

    @MainActor static func fixture(_ folder: URL, name: String) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: folder.appendingPathComponent(name + ".sqlite3"))
        _ = try await store.execute(["op": "save_session", "pages": [["id": "home", "title": "New Tab", "url": "", "pinned": false]], "activeID": "home"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        return (store, model)
    }

    @MainActor static func previewAndSelection(_ folder: URL, first: URL, second: URL) async throws {
        let (store, model) = try await fixture(folder, name: "preview")
        let before = try await snapshotBytes(store)
        let firstBytes = try Data(contentsOf: first)
        let session = BrowserImportSession()
        session.read(first)
        try require(session.reading && session.payload == nil && !session.imported, "Choosing data starts a preview, not an import")
        session.select(.chrome)
        try require(session.browser == .safari, "The browser picker cannot change an in-flight source")
        await session.performImport(using: model)
        try await settle(session)
        try require(session.payload?.sites.first?.url == "https://first.test/" && session.error == nil)
        try require(!session.includeHistory && session.includeSites, "Preview toggles reflect available source data")
        try require(try await snapshotBytes(store) == before && model.pages.count == 1 && model.livePageCount == 0,
                    "Reading a preview must not write the local store or allocate imported WebViews")
        try require(try Data(contentsOf: first) == firstBytes, "Preview must leave the selected source unchanged")
        session.select(.safari)
        try require(session.payload != nil, "Selecting the current browser keeps its preview")
        session.select(.chrome)
        try require(session.browser == .chrome && session.payload == nil && session.error == nil && !session.imported && !session.busy,
                    "Changing the browser resets preview and completion state")
        session.read(second)
        try await settle(session)
        try require(session.payload?.browser == .chrome && session.payload?.sites.first?.title == "Second site")
        try require(try await snapshotBytes(store) == before, "Changing sources must still require explicit import")
    }

    @MainActor static func cancellationAndReplacement(first: URL, second: URL, slow: URL) async throws {
        let cancelled = BrowserImportSession()
        cancelled.read(slow)
        await Task.yield()
        cancelled.cancelReading()
        try require(!cancelled.busy && cancelled.payload == nil && cancelled.error == nil)
        try await Task.sleep(for: .milliseconds(350))
        try require(cancelled.payload == nil && cancelled.error == nil && !cancelled.busy,
                    "A cancelled detached reader must not later publish its stale preview")
        cancelled.read(first)
        try await settle(cancelled)
        try require(cancelled.payload?.sites.first?.title == "First site", "A cancelled session must allow another source")

        let replaced = BrowserImportSession()
        replaced.read(slow)
        await Task.yield()
        replaced.read(second)
        try await settle(replaced)
        try require(replaced.payload?.sites.first?.title == "Second site")
        try await Task.sleep(for: .milliseconds(350))
        try require(replaced.payload?.sites.first?.url == "https://second.test/" && replaced.error == nil && !replaced.busy,
                    "The earlier slow source must not replace the newer source after it finishes")
    }

    @MainActor static func selectedDataOnly(_ folder: URL, export: URL) async throws {
        let (sitesStore, sitesModel) = try await fixture(folder, name: "sites-only")
        let sitesSession = BrowserImportSession()
        sitesSession.read(export)
        try await settle(sitesSession)
        try require(sitesSession.includeHistory && sitesSession.includeSites && sitesSession.payload?.history.count == 1 && sitesSession.payload?.sites.count == 1)
        let before = try await snapshotBytes(sitesStore)
        sitesSession.includeHistory = false
        sitesSession.includeSites = false
        await sitesSession.performImport(using: sitesModel)
        let afterEmptySelection = try await snapshotBytes(sitesStore)
        try require(!sitesSession.imported && !sitesSession.busy && sitesSession.error == nil && afterEmptySelection == before,
                    "An empty selection must not submit an import")
        sitesSession.includeSites = true
        await sitesSession.performImport(using: sitesModel)
        let sitesSaved = try await sitesStore.execute(["op": "snapshot"])
        try require(sitesSession.imported && sitesSession.error == nil && sitesSaved.history.isEmpty && sitesSaved.pages.count == 1 && sitesSaved.bookmarks.count == 1,
                    "Bookmarks-only selection must not import history or create open tabs")
        try require(sitesSaved.bookmarks.first?.url == "https://export.test/saved" && sitesSaved.activeID == "home" && sitesModel.pinnedPages.isEmpty)
        try require(sitesModel.bookmarks == sitesSaved.bookmarks && sitesModel.livePageCount == 0,
                    "Saved bookmarks must enter model state without allocating websites")

        let (historyStore, historyModel) = try await fixture(folder, name: "history-only")
        let historySession = BrowserImportSession()
        historySession.read(export)
        try await settle(historySession)
        historySession.includeSites = false
        await historySession.performImport(using: historyModel)
        let historySaved = try await historyStore.execute(["op": "snapshot"])
        try require(historySession.imported && historySession.error == nil && historySaved.pages.count == 1 && historySaved.history.count == 1 && historySaved.bookmarks.isEmpty,
                    "History-only selection must not import the preview's bookmarks")
        try require(historySaved.history[0].url == "https://export.test/visited" && historySaved.history[0].visitedAt == 1_700_000_000.25)
    }

    @MainActor static func explicitImportAndRepeatGuard(_ folder: URL, first: URL) async throws {
        let (store, model) = try await fixture(folder, name: "explicit")
        let session = BrowserImportSession()
        session.read(first)
        try await settle(session)
        await session.performImport(using: model)
        let imported = try await snapshotBytes(store)
        try require(session.imported && session.error == nil && !session.busy && model.bookmarks.count == 1 && model.pinnedPages.isEmpty)
        try require(model.activeID == "home" && model.livePageCount == 0)
        // An idempotent second transaction would hide a missing completion guard.
        // Temporarily make the isolated bookmark table unavailable so resubmission
        // must fail, then restore the same table and compare its complete snapshot.
        let database = folder.appendingPathComponent("explicit.sqlite3")
        try executeSQL(database, "ALTER TABLE bookmarks RENAME TO completed_import_bookmarks;")
        await session.performImport(using: model)
        try executeSQL(database, "ALTER TABLE completed_import_bookmarks RENAME TO bookmarks;")
        let afterRepeat = try await snapshotBytes(store)
        try require(session.imported && session.error == nil && !session.busy && afterRepeat == imported,
                    "A completed Import data action must not submit a second transaction")
        session.select(.chrome)
        try require(!session.imported && session.payload == nil, "Changing browsers clears the previous completion state")
    }

    @MainActor static func readerAndImportRecovery(_ folder: URL, first: URL) async throws {
        let (store, model) = try await fixture(folder, name: "recovery")
        let session = BrowserImportSession()
        let original = try await snapshotBytes(store)
        let broken = folder.appendingPathComponent("Broken.html")
        try Data("<html>not a browser export</html>".utf8).write(to: broken)
        session.read(broken)
        try await settle(session)
        try require(session.error?.contains("damaged") == true && session.payload == nil && !session.imported && !session.busy,
                    "Reader errors must finish loading and offer another source")
        try require(try await snapshotBytes(store) == original)
        session.select(.chrome)
        try require(session.error == nil && session.payload == nil && !session.imported)
        session.select(.safari)
        let futureExport = try writeSafariExport(folder.appendingPathComponent("FutureExport"), visitedAt: 4_000_000_000)
        session.read(futureExport)
        try await settle(session)
        try require(session.payload?.history.count == 1 && session.payload?.sites.count == 1 && session.error == nil)
        await session.performImport(using: model)
        try require(session.error != nil && session.payload != nil && !session.imported && !session.busy && !model.dataImportBusy,
                    "A rejected store import must clear busy state and retain a retryable preview with a safe error")
        try require(try await snapshotBytes(store) == original && model.bookmarks.isEmpty && model.pinnedPages.isEmpty,
                    "A rejected import must not save otherwise valid bookmarks from the same batch")
        session.read(first)
        try require(session.error == nil && !session.imported, "Choosing replacement data clears the previous error immediately")
        try await settle(session)
        await session.performImport(using: model)
        try require(session.imported && session.error == nil && !session.busy && model.bookmarks.count == 1 && model.pinnedPages.isEmpty,
                    "The session must recover and import a valid replacement after a failure")
    }

    @MainActor static func directBrowserImport(_ folder: URL) async throws {
        let home = folder.appendingPathComponent("direct-home")
        let root = BrowserImportSources.accessFolder(for: .chrome, homeURL: home)
        let profile = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let history = profile.appendingPathComponent("History")
        try executeSQL(history, "CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://direct.test/visit','Direct visit'); INSERT INTO visits VALUES(1,1,13344473600000000);")
        let bookmarks = profile.appendingPathComponent("Bookmarks")
        try JSONSerialization.data(withJSONObject: ["version": 1, "roots": ["bookmark_bar": ["type": "folder", "children": [["type": "url", "url": "https://direct.test/saved", "name": "Direct site"]]]]]).write(to: bookmarks)
        let historyBefore = try Data(contentsOf: history)
        let bookmarksBefore = try Data(contentsOf: bookmarks)
        let (store, model) = try await fixture(folder, name: "direct-one")
        model.searchText = "Keep my draft"
        let session = BrowserImportSession(homeURL: home)
        session.select(.chrome)
        try require(session.sources.isEmpty && session.payload == nil, "Constructing and selecting an import must not discover or read browser stores")
        let beforeReview = try await snapshotBytes(store)
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(session.manualPreview && session.payload?.history.count == 1 && session.payload?.sites.count == 1 && !session.imported && session.error == nil,
                    "Review data from Chrome must prepare a sole profile for explicit category selection")
        try require(try await snapshotBytes(store) == beforeReview && model.bookmarks.isEmpty && model.livePageCount == 0,
                    "Direct profile review must not write aer data or load websites")
        await session.performImport(using: model)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(session.imported && session.error == nil && snapshot.history.count == 1 && snapshot.pages.count == 1 && snapshot.bookmarks.count == 1,
                    "Import selected data must apply the reviewed profile's history and bookmarks")
        try require(model.activeID == "home" && model.searchText == "Keep my draft" && model.livePageCount == 0,
                    "Direct import preserves the current tab/draft without opening imported bookmarks")
        try require(try Data(contentsOf: history) == historyBefore && Data(contentsOf: bookmarks) == bookmarksBefore,
                    "Direct import must leave source stores byte-identical")
        let importedBytes = try await snapshotBytes(store)
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(try await snapshotBytes(store) == importedBytes, "Completed direct import cannot resubmit")

        let second = root.appendingPathComponent("Profile 2")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["version": 1, "roots": ["bookmark_bar": ["type": "folder", "children": [["type": "url", "url": "https://other-profile.test/", "name": "Other profile"]]]]]).write(to: second.appendingPathComponent("Bookmarks"))
        let (multipleStore, multipleModel) = try await fixture(folder, name: "direct-multiple")
        let beforeChoice = try await snapshotBytes(multipleStore)
        let multiple = BrowserImportSession(homeURL: home)
        multiple.select(.chrome)
        multiple.importFromBrowser(using: multipleModel)
        try await settle(multiple)
        try require(multiple.sources.count == 2 && multiple.payload == nil && !multiple.imported && multiple.error == nil,
                    "Multiple profiles expose a choice without reading history or bookmark contents")
        try require(try await snapshotBytes(multipleStore) == beforeChoice, "Discovery alone must not write aer data")
        multiple.selectedSourceID = multiple.sources.first(where: { $0.url.lastPathComponent == "Profile 2" })?.id
        multiple.importFromBrowser(using: multipleModel)
        try await settle(multiple)
        try require(multiple.manualPreview && !multiple.imported && multiple.payload?.sites.first?.url == "https://other-profile.test/" && multiple.payload?.history.isEmpty == true,
                    "The selected profile must prepare only its own review data")
        try require(try await snapshotBytes(multipleStore) == beforeChoice,
                    "Choosing a profile still requires explicit import before any aer write")
        await multiple.performImport(using: multipleModel)
        let chosen = try await multipleStore.execute(["op": "snapshot"])
        try require(multiple.imported && chosen.history.isEmpty && chosen.pages.count == 1 && chosen.bookmarks.count == 1 && chosen.bookmarks.first?.url == "https://other-profile.test/",
                    "Import uses only the explicitly selected profile")

        let absent = BrowserImportSession(homeURL: folder)
        absent.importFromBrowser(using: multipleModel)
        try await settle(absent)
        try require(absent.error == "No browser data found on this Mac." && !absent.imported && !absent.needsAccess,
                    "Absent standard stores produce a recoverable missing-data result")
        let cancelled = BrowserImportSession(homeURL: home)
        cancelled.select(.chrome)
        cancelled.importFromBrowser(using: multipleModel)
        cancelled.cancelReading()
        try await Task.sleep(for: .milliseconds(150))
        try require(cancelled.sources.isEmpty && cancelled.payload == nil && !cancelled.busy,
                    "Cancelled discovery cannot publish a stale profile choice")

        let safariFolder = folder.appendingPathComponent("selected-safari")
        try FileManager.default.createDirectory(at: safariFolder, withIntermediateDirectories: true)
        let plist: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://granted.test/", "URIDictionary": ["title": "Granted site"]]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: safariFolder.appendingPathComponent("Bookmarks.plist"))
        let (grantedStore, grantedModel) = try await fixture(folder, name: "direct-granted")
        let beforeGrantedReview = try await snapshotBytes(grantedStore)
        let granted = BrowserImportSession(homeURL: folder)
        granted.read(safariFolder, autoImportUsing: grantedModel)
        try await settle(granted)
        try require(granted.manualPreview && !granted.imported && granted.payload?.sites.first?.url == "https://granted.test/" && granted.error == nil,
                    "An explicitly selected Safari source must first prepare a review")
        try require(try await snapshotBytes(grantedStore) == beforeGrantedReview,
                    "Granting a source does not authorize writing its preview")
        await granted.performImport(using: grantedModel)
        let grantedSnapshot = try await grantedStore.execute(["op": "snapshot"])
        try require(granted.imported && granted.error == nil && grantedSnapshot.pages.count == 1 && grantedSnapshot.bookmarks.first?.url == "https://granted.test/",
                    "An explicitly selected Safari source can import without requiring an export")
    }

    @MainActor static func directSafariNativeImport(_ folder: URL) async throws {
        let home = folder.appendingPathComponent("native-safari-home")
        let source = BrowserImportSources.accessFolder(for: .safari, homeURL: home)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try executeSQL(source.appendingPathComponent("History.db"), "CREATE TABLE history_items(id INTEGER PRIMARY KEY,url TEXT); CREATE TABLE history_visits(id INTEGER PRIMARY KEY,history_item INTEGER,title TEXT,visit_time REAL); INSERT INTO history_items VALUES(1,'https://native-safari.test/visited'); INSERT INTO history_visits VALUES(1,1,'Safari visit',721692800.25);")
        let plist: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://native-safari.test/saved", "URIDictionary": ["title": "Safari saved site"]]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: source.appendingPathComponent("Bookmarks.plist"))
        let sourceBefore = try sourceBytes(source)
        let (store, model) = try await fixture(folder, name: "native-safari")
        model.openSearch(); model.searchText = "Keep Safari draft"; model.searchEdited = true
        let focus = model.searchFocusToken
        let session = BrowserImportSession(homeURL: home)
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(!session.imported && session.payload?.history.count == 1 && session.payload?.sites.count == 1,
                    "Safari data must be reviewed before importing")
        let previewNotes = session.preview?.secrets.notes ?? []
        try require(!previewNotes.isEmpty, "Safari's unavailable password and sign-in support must be explained in review")
        await session.performImport(using: model)
        try require(previewNotes.allSatisfy { session.result?.notes.contains($0) == true },
                    "The final result must retain the preview's unsupported-data warnings")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(session.imported && session.error == nil && snapshot.history.count == 1 && snapshot.pages.count == 1 && snapshot.bookmarks.count == 1,
                    "A canonical Safari profile imports reviewed history and bookmarks separately")
        try require(snapshot.history[0].visitedAt == 1_700_000_000.25 && snapshot.bookmarks.last?.url == "https://native-safari.test/saved")
        try require(model.activeID == "home" && model.searchText == "Keep Safari draft" && model.searchEdited && model.searchExpanded && model.searchFocusToken == focus && model.livePageCount == 0,
                    "Safari direct import preserves active tab, edited draft and focus without allocating imported WebViews")
        try require(try sourceBytes(source) == sourceBefore, "Safari direct import leaves every native source file unchanged")
    }

    @MainActor static func directPermissionRecovery(_ folder: URL) async throws {
        try require(geteuid() != 0, "Permission fixtures run without root privileges")
        for deniedFolder in [true, false] {
            let name = deniedFolder ? "denied-discovery" : "denied-read"
            let home = folder.appendingPathComponent(name + "-home")
            let source = BrowserImportSources.accessFolder(for: .safari, homeURL: home)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let bookmarks = source.appendingPathComponent("Bookmarks.plist")
            let plist: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://permission-retry.test/", "URIDictionary": ["title": "Retry site"]]]]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: bookmarks)
            let sourceBefore = try sourceBytes(source)
            let (store, model) = try await fixture(folder, name: name)
            let original = try await snapshotBytes(store)
            let session = BrowserImportSession(homeURL: home)
            let denied = deniedFolder ? source : bookmarks
            let attributes = try FileManager.default.attributesOfItem(atPath: denied.path)
            let mode = attributes[.posixPermissions] ?? 0o600
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: denied.path) }
                session.importFromBrowser(using: model)
                try await settle(session)
                try require(session.needsAccess && session.accessRequest != nil && session.payload == nil && !session.imported,
                            "Discovery and reader permission failures both offer access recovery and publish no partial payload")
                try require(try await snapshotBytes(store) == original, "A denied direct import cannot write any aer data")
            }
            // Restoring a synthetic POSIX mode exercises retry without an OS grant/UI.
            session.allowAccess(to: source, using: model)
            try await settle(session)
            try require(!session.imported && session.payload?.sites.first?.url == "https://permission-retry.test/", "access retry must return to review")
            await session.performImport(using: model)
            let imported = try await store.execute(["op": "snapshot"])
            try require(session.imported && session.error == nil && !session.needsAccess && imported.bookmarks.last?.url == "https://permission-retry.test/",
                        "A session retries its narrow canonical folder after access becomes available")
            try require(try sourceBytes(source) == sourceBefore, "Permission recovery does not modify browser source data")
        }
    }

    @MainActor static func unsupportedChromeRecovery(_ folder: URL) async throws {
        for encrypted in [true, false] {
            let name = encrypted ? "encrypted-chrome" : "oversized-chrome"
            let home = folder.appendingPathComponent(name + "-home")
            let source = BrowserImportSources.accessFolder(for: .chrome, homeURL: home).appendingPathComponent("Default")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let history = source.appendingPathComponent("History")
            try executeSQL(history, "CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://recovery.test/visited','Recovered visit'); INSERT INTO visits VALUES(1,1,13344473600000000);")
            if encrypted { try Data("encrypted fixture".utf8).write(to: source.appendingPathComponent("EncryptedBookmarks2")) }
            else {
                let sites = (0..<257).map { ["type": "url", "url": "https://oversized.test/\($0)", "name": "Site \($0)"] }
                let bookmarks: [String: Any] = ["version": 1, "roots": ["bookmark_bar": ["type": "folder", "children": sites]]]
                try JSONSerialization.data(withJSONObject: bookmarks).write(to: source.appendingPathComponent("Bookmarks"))
            }
            let sourceBefore = try sourceBytes(source)
            let (store, model) = try await fixture(folder, name: name)
            let original = try await snapshotBytes(store)
            let session = BrowserImportSession(homeURL: home)
            session.select(.chrome)
            session.importFromBrowser(using: model)
            try await settle(session)
            let failure: BrowserImportError = encrypted ? .encryptedBookmarks : .tooManySites
            try require(session.error == nil && !session.needsAccess && !session.imported && session.payload?.history.count == 1 && session.preview?.notes.contains(failure.errorDescription ?? "") == true,
                        "Encrypted or oversized bookmarks must be explained while readable history remains available for review")
            try require(try await snapshotBytes(store) == original && !model.dataImportBusy, "Unsupported profile data leaves the store unchanged and unlocks the session")
            session.read(history)
            try await settle(session)
            await session.performImport(using: model)
            let historyOnly = try await store.execute(["op": "snapshot"])
            try require(session.imported && session.error == nil && historyOnly.history.count == 1 && historyOnly.pages.count == 1,
                        "The same session can recover by explicitly importing its readable history file")
            let readable = try writeBookmarks(folder.appendingPathComponent(name + "-export.html"), site: "https://recovery.test/saved", title: "Recovered saved site")
            session.read(readable)
            try await settle(session)
            await session.performImport(using: model)
            let recovered = try await store.execute(["op": "snapshot"])
            try require(session.imported && session.error == nil && recovered.history.count == 1 && recovered.pages.count == 1 && recovered.bookmarks.count == 1 && recovered.activeID == "home",
                        "A readable or smaller bookmarks export completes recovery without replacing existing history or active tab")
            try require(try sourceBytes(source) == sourceBefore, "Recovery never alters encrypted, oversized or history source files")
        }
    }

    @MainActor static func cancelledAutomaticImport(_ folder: URL, slow: URL) async throws {
        let (store, model) = try await fixture(folder, name: "cancelled-auto")
        let original = try await snapshotBytes(store)
        let session = BrowserImportSession(homeURL: folder)
        session.read(slow, autoImportUsing: model)
        session.cancelReading()
        try await Task.sleep(for: .milliseconds(350))
        try require(session.payload == nil && !session.imported && session.error == nil && !session.busy,
                    "A cancelled automatic reader cannot later publish data or completion")
        try require(try await snapshotBytes(store) == original && !model.dataImportBusy,
                    "A cancelled automatic read cannot commit its detached result")
    }

    static func sourceBytes(_ folder: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            result[file.lastPathComponent] = try Data(contentsOf: file)
        }
        return result
    }

    @MainActor static func settle(_ session: BrowserImportSession) async throws {
        for _ in 0..<500 {
            if !session.busy { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: "Import preview exceeded the five-second fixture deadline")
    }

    static func snapshotBytes(_ store: CoreStore) async throws -> Data {
        let snapshot = try await store.execute(["op": "snapshot"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(snapshot)
    }

    @discardableResult static func writeBookmarks(_ path: URL, site: String, title: String, padding: Int = 0) throws -> URL {
        let html = "<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<!--" + String(repeating: "x", count: padding) + "-->\n<DL><DT><A HREF=\"\(site)\">\(title)</A></DL>"
        try Data(html.utf8).write(to: path)
        return path
    }

    static func writeSafariExport(_ folder: URL, visitedAt: Double) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeBookmarks(folder.appendingPathComponent("Bookmarks.html"), site: "https://export.test/saved", title: "Saved export site")
        let object: [String: Any] = ["metadata": ["browser_name": "Safari", "schema_version": 1, "data_type": "history"],
                                   "history": [["url": "https://export.test/visited", "title": "Historical export visit", "time_usec": visitedAt * 1_000_000]]]
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: folder.appendingPathComponent("History.json"))
        return folder
    }

    static func executeSQL(_ path: URL, _ sql: String) throws {
        var database: OpaquePointer?
        try require(sqlite3_open(path.path, &database) == SQLITE_OK, "Temporary fixture database must open")
        defer { sqlite3_close(database) }
        try require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK,
                    "Temporary fixture trigger must be created")
    }
}
