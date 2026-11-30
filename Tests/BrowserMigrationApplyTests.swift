import AppKit
import Foundation
import WebKit

@main struct BrowserMigrationApplyTests {
    @MainActor static func main() async {
        do {
            _ = NSApplication.shared
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-migration-apply-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            var failures: [String] = []
            func runCase(_ name: String, _ operation: @MainActor () async throws -> Void) async {
                do { try await operation() }
                catch { failures.append("\(name): \(error)") }
            }
            await runCase("Password identity and overwrite protection") {
                try await passwordsKeepExistingSecretsAndExactIdentities()
            }
            await runCase("Password failures and private isolation") {
                try await passwordFailuresRemainPartialAndPrivateManagersDoNotTouchStorage()
            }
            await runCase("Concurrent local password insertion") {
                try await passwordCreatedDuringImportIsNeverOverwritten()
            }
            await runCase("Cookie identity and store isolation") {
                try await cookiesKeepExistingValuesAndStayInsideTheInjectedStore(folder)
            }
            await runCase("Private cookie isolation") {
                try await privateCookieImportDoesNotWrite(folder)
            }
            await runCase("Tab and bookmark model apply") {
                try await browserDataAppliesNormalTabsPinsAndBookmarksWithoutLoadingPages(folder)
            }
            try require(failures.isEmpty, failures.joined(separator: "\n"))
            print("PASS: migration preserves existing credentials and cookies, counts partial failures without exposing secrets, rejects private writes, and applies real tabs separately from bookmarks without loading websites")
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func passwordCreatedDuringImportIsNeverOverwritten() async throws {
        let id = try passwordID("https://concurrent.test", "account")
        let store = MigrationConcurrentPasswordStore(id: id)
        let manager = PasswordManager(store: store, isPrivate: false)
        defer { manager.shutdown() }
        let count = await manager.importPasswords([ImportedPassword(id: id, password: "source-secret")])
        try expect(count, imported: 0, existing: 1, skipped: 0, failed: 0,
                   "An account created after the initial list must be treated as existing")
        try require(try await store.password(for: id) == "new-local-secret",
                    "Migration must never overwrite an account created concurrently")
    }

    // Catches overwriting existing credentials, URL-only dedupe, or normalizing distinct account bytes.
    @MainActor private static func passwordsKeepExistingSecretsAndExactIdentities() async throws {
        let store = InMemoryPasswordStore()
        let manager = PasswordManager(store: store, isPrivate: false)
        defer { manager.shutdown() }
        let existingID = try passwordID("https://accounts.test", "Existing")
        let lowerCaseID = try passwordID("https://accounts.test", "existing")
        let otherOriginID = try passwordID("https://other.test", "Existing")
        let composedID = try passwordID("https://accounts.test", "caf\u{00e9}")
        let decomposedID = try passwordID("https://accounts.test", "cafe\u{0301}")
        try await store.save("local-existing-secret", for: existingID)
        let items = [
            ImportedPassword(id: existingID, password: "source-must-not-overwrite"),
            ImportedPassword(id: lowerCaseID, password: "lowercase-account-secret"),
            ImportedPassword(id: lowerCaseID, password: "duplicate-must-not-overwrite"),
            ImportedPassword(id: otherOriginID, password: "other-origin-secret"),
            ImportedPassword(id: composedID, password: "composed-account-secret"),
            ImportedPassword(id: decomposedID, password: "decomposed-account-secret")
        ]
        let count = await manager.importPasswords(items)
        try expect(count, imported: 4, existing: 2, skipped: 0, failed: 0,
                   "Password imports must skip existing exact identities and retain distinct origin/account pairs")
        let localSecret = try await store.password(for: existingID)
        let lowerCaseSecret = try await store.password(for: lowerCaseID)
        let otherSecret = try await store.password(for: otherOriginID)
        let composedSecret = try await store.password(for: composedID)
        let decomposedSecret = try await store.password(for: decomposedID)
        try require(localSecret == "local-existing-secret" && lowerCaseSecret == "lowercase-account-secret" &&
                    otherSecret == "other-origin-secret" && composedSecret == "composed-account-secret" &&
                    decomposedSecret == "decomposed-account-secret",
                    "Migration must preserve local and first-imported secrets without merging byte-distinct account names")
        let repeated = await manager.importPasswords(items)
        try expect(repeated, imported: 0, existing: 6, skipped: 0, failed: 0,
                   "A repeated password import must not replace secrets or create new accounts")
        try require(manager.savePrompt == nil && manager.fillOffer == nil && !manager.busy,
                    "Bulk import must not create autofill or captured-password presentations")
    }

    // Catches aborting after one rejected save, retrieving stored secrets to dedupe, or leaking errors into UI.
    @MainActor private static func passwordFailuresRemainPartialAndPrivateManagersDoNotTouchStorage() async throws {
        let failedID = try passwordID("https://partial.test", "rejected")
        let goodID = try passwordID("https://partial.test", "accepted")
        let store = MigrationRecordingPasswordStore(rejectedID: failedID)
        let manager = PasswordManager(store: store, isPrivate: false)
        defer { manager.shutdown() }
        let count = await manager.importPasswords([
            ImportedPassword(id: failedID, password: migrationSecretSentinel),
            ImportedPassword(id: goodID, password: "accepted-import-secret")
        ])
        try expect(count, imported: 1, existing: 0, skipped: 0, failed: 1,
                   "A failed credential save must be counted while later credentials still import")
        let recorded = await store.counts()
        try require(recorded.saves == 2 && recorded.reads == 0 && recorded.deletes == 0,
                    "Import must dedupe with metadata and never retrieve or remove existing credential values")
        let stored = try await store.stored(goodID)
        let rejected = try await store.stored(failedID)
        try require(stored == "accepted-import-secret" && rejected == nil,
                    "Only successfully imported credentials must reach the injected store")
        let publishedErrors = [manager.error, manager.accountsError].compactMap { $0 }.joined(separator: " ")
        try require(!publishedErrors.contains(migrationSecretSentinel) &&
                    manager.savePrompt == nil && manager.fillOffer == nil && !manager.busy,
                    "Import errors and presentations must never publish credential payloads or storage error secrets")

        let privateStore = MigrationRecordingPasswordStore()
        let privateManager = PasswordManager(store: privateStore, isPrivate: true)
        defer { privateManager.shutdown() }
        let item = ImportedPassword(id: goodID, password: "private-must-not-save")
        let privateCount = await privateManager.importPasswords([item])
        try expect(privateCount, imported: 0, existing: 0, skipped: 1, failed: 0,
                   "Private password imports must be skipped")
        let privateCalls = await privateStore.counts()
        try require(privateCalls.total == 0 && !privateManager.enabled && privateManager.accounts.isEmpty,
                    "Private password imports must not query or write an injected store")

        let disabled = PasswordManager(store: nil, isPrivate: false)
        defer { disabled.shutdown() }
        try expect(await disabled.importPasswords([item]), imported: 0, existing: 0, skipped: 1, failed: 0,
                   "Password imports must skip cleanly when no password store is enabled")
    }

    // Catches overwriting live sessions, weak cookie identity matching, expired writes, or escaping the fixture store.
    @MainActor private static func cookiesKeepExistingValuesAndStayInsideTheInjectedStore(_ folder: URL) async throws {
        let websiteStore = WKWebsiteDataStore.nonPersistent()
        let separateStore = WKWebsiteDataStore.nonPersistent()
        let core = CoreStore(databaseURL: folder.appendingPathComponent("cookies.sqlite3"))
        let model = BrowserModel(store: core, websiteDataStore: websiteStore, passwordStore: InMemoryPasswordStore())
        defer { model.shutdown() }
        await model.restore()
        let local = try cookie(domain: "migration.test", path: "/", name: "session", value: "keep-local-session")
        await websiteStore.httpCookieStore.setCookie(local)
        let importedSession = try cookie(domain: "migration.test", path: "/", name: "session", value: "source-must-not-overwrite")
        let fresh = try cookie(domain: "migration.test", path: "/", name: "new-session", value: "first-source-value")
        let duplicate = try cookie(domain: "migration.test", path: "/", name: "new-session", value: "duplicate-must-not-overwrite")
        let differentPath = try cookie(domain: "migration.test", path: "/account", name: "session", value: "path-session")
        let differentDomain = try cookie(domain: "other-migration.test", path: "/", name: "session", value: "domain-session")
        let expired = try cookie(domain: "migration.test", path: "/", name: "expired", value: "must-not-store", expires: Date(timeIntervalSinceNow: -60))
        let source = [importedSession, fresh, duplicate, differentPath, differentDomain, expired]
        let count = await model.importWebsiteCookies(source)
        try expect(count, imported: 3, existing: 2, skipped: 1, failed: 0,
                   "Cookie import must count exact existing identities and skip expired records")
        let cookies = await websiteStore.httpCookieStore.allCookies()
        try require(!websiteStore.isPersistent && cookies.count == 4,
                    "All imported cookie values must stay inside the explicitly injected nonpersistent WebKit store")
        try require(cookieValue(cookies, matching: local) == "keep-local-session" &&
                    cookieValue(cookies, matching: fresh) == "first-source-value" &&
                    cookieValue(cookies, matching: differentPath) == "path-session" &&
                    cookieValue(cookies, matching: differentDomain) == "domain-session" &&
                    cookieValue(cookies, matching: expired) == nil,
                    "Existing session values and first source values must survive while distinct paths and domains import")
        let independent = await separateStore.httpCookieStore.allCookies()
        try require(independent.isEmpty && model.livePageCount == 0,
                    "Import must not share cookies with another store or create and navigate WebViews")
        try expect(await model.importWebsiteCookies(source), imported: 0, existing: 5, skipped: 1, failed: 0,
                   "Repeating a cookie import must preserve existing sessions")
    }

    // Catches routing an ordinary import into a private window's temporary login state.
    @MainActor private static func privateCookieImportDoesNotWrite(_ folder: URL) async throws {
        let websiteStore = WKWebsiteDataStore.nonPersistent()
        let local = try cookie(domain: "private-migration.test", path: "/", name: "session", value: "private-existing")
        await websiteStore.httpCookieStore.setCookie(local)
        let suppliedStore = CoreStore(databaseURL: folder.appendingPathComponent("private-supplied.sqlite3"))
        let model = BrowserModel(store: suppliedStore, websiteDataStore: websiteStore, isPrivate: true,
                                 passwordStore: InMemoryPasswordStore())
        defer { model.shutdown() }
        let replacement = try cookie(domain: "private-migration.test", path: "/", name: "session", value: "must-not-replace")
        let new = try cookie(domain: "private-migration.test", path: "/", name: "new", value: "must-not-add")
        try expect(await model.importWebsiteCookies([replacement, new]), imported: 0, existing: 0, skipped: 2, failed: 0,
                   "A private window must skip cookie migration")
        let cookies = await websiteStore.httpCookieStore.allCookies()
        try require(cookies.count == 1 && cookieValue(cookies, matching: local) == "private-existing" && model.livePageCount == 0,
                    "Private cookie import must leave the supplied store untouched and allocate no native pages")
        try require(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("private-supplied.sqlite3").path),
                    "Private migration must not initialize a supplied regular browser profile")
    }

    // Catches dropping imported unpinned tabs, turning bookmarks into pins, or loading imported websites.
    @MainActor private static func browserDataAppliesNormalTabsPinsAndBookmarksWithoutLoadingPages(_ folder: URL) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("tabs-and-bookmarks.sqlite3"))
        var records = [
            PageRecord(id: "home", title: "Local blank", url: ""),
            PageRecord(id: "local-normal", title: "Local regular title", url: "https://local-normal.test", pinned: false),
            PageRecord(id: "local-pin", title: "Local pinned title", url: "https://local-pin.test")
        ]
        records[2].setPinned(true)
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "home"])
        _ = try await store.execute(["op": "bookmark_toggle", "title": "Local bookmark", "url": "https://local-bookmark.test"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), passwordStore: InMemoryPasswordStore())
        defer { model.shutdown() }
        await model.restore()
        try require(!model.needsStorageRecovery && model.pages == records && model.livePageCount == 0,
                    "The migration fixture must restore local metadata without loading hidden websites")
        try require(model.bookmarks.count == 1 && model.bookmarks[0].title == "Local bookmark",
                    "Restore must expose existing bookmarks separately from tabs")
        model.searchText = "Keep local search draft"
        model.searchEdited = true
        model.searchExpanded = true
        let focus = model.searchFocusToken
        let payload = BrowserImportPayload(browser: .chrome,
            history: [ImportedVisit(title: "Source history", url: "https://source-history.test", visitedAt: 1_700_000_000)],
            sites: [ImportedSite(title: "Imported bookmark", url: "https://source-bookmark.test")])
        let tabs = [
            ImportedTab(title: "Source local normal", url: "https://local-normal.test", pinned: false),
            ImportedTab(title: "Source local pin", url: "https://local-pin.test", pinned: false),
            ImportedTab(title: "Imported regular", url: "https://source-normal.test", pinned: false),
            ImportedTab(title: "Imported pinned", url: "https://source-pin.test", pinned: true)
        ]
        try await model.importBrowserData(payload, tabs: tabs)
        try require(Array(model.pages.prefix(3)) == records && model.pages.count == 5 && model.activeID == "home",
                    "Apply must preserve local page order, identities, titles, pin flags, and active selection")
        try require(model.pages[3].title == "Imported regular" && !model.pages[3].pinned &&
                    model.pages[4].title == "Imported pinned" && model.pages[4].pinned,
                    "Both normal and pinned source tabs must append in source order")
        try require(model.bookmarks.count == 2 && model.bookmarks.contains(where: { $0.url == "https://source-bookmark.test" }) &&
                    !model.pages.contains(where: { $0.url == "https://source-bookmark.test" }),
                    "Imported bookmarks must enter bookmark state without becoming open or pinned pages")
        try require(model.history.map(\.url) == ["https://source-history.test"] && model.livePageCount == 0 &&
                    model.searchText == "Keep local search draft" && model.searchEdited && model.searchExpanded && model.searchFocusToken == focus,
                    "Migration must update history while preserving the local draft and avoiding website navigation")
        let importedPages = model.pages
        let importedBookmarks = model.bookmarks
        try await model.importBrowserData(payload, tabs: tabs)
        try require(model.pages == importedPages && model.bookmarks == importedBookmarks && model.livePageCount == 0,
                    "Repeated apply must retain tab and bookmark identities without loading websites")
        await withCheckedContinuation { continuation in store.flush { continuation.resume() } }
        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.pages == importedPages && saved.bookmarks == importedBookmarks && saved.activeID == "home",
                    "Model apply must remain consistent with the actual isolated SQLite profile")
    }

    private static func passwordID(_ origin: String, _ username: String) throws -> SavedPasswordID {
        guard let url = URL(string: origin), let origin = PasswordOrigin(url: url) else {
            throw TestFailure(description: "Invalid test password origin")
        }
        return SavedPasswordID(origin: origin, username: username)
    }

    private static func cookie(domain: String, path: String, name: String, value: String,
                               expires: Date = Date(timeIntervalSinceNow: 3600)) throws -> HTTPCookie {
        guard let cookie = HTTPCookie(properties: [.domain: domain, .path: path, .name: name, .value: value, .expires: expires]) else {
            throw TestFailure(description: "Could not construct a migration fixture cookie")
        }
        return cookie
    }

    private static func cookieValue(_ cookies: [HTTPCookie], matching target: HTTPCookie) -> String? {
        cookies.first { $0.domain == target.domain && $0.path == target.path && $0.name == target.name }?.value
    }

    private static func expect(_ count: MigrationApplyCount, imported: Int, existing: Int, skipped: Int, failed: Int,
                               _ message: String) throws {
        try require(count.imported == imported && count.existing == existing && count.skipped == skipped && count.failed == failed, message)
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}

private let migrationSecretSentinel = "never-publish-this-import-secret"

private actor MigrationConcurrentPasswordStore: PasswordStore {
    private let backing = InMemoryPasswordStore()
    private let id: SavedPasswordID
    init(id: SavedPasswordID) { self.id = id }
    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata] {
        let before = try await backing.list(origin: origin)
        try await backing.save("new-local-secret", for: id)
        return before
    }
    func password(for id: SavedPasswordID) async throws -> String? { try await backing.password(for: id) }
    func save(_ password: String, for id: SavedPasswordID) async throws { try await backing.save(password, for: id) }
    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool {
        try await backing.insertIfAbsent(password, for: id)
    }
    func delete(_ id: SavedPasswordID) async throws { try await backing.delete(id) }
}

private struct MigrationSecretFailure: LocalizedError {
    var errorDescription: String? { migrationSecretSentinel }
}

private actor MigrationRecordingPasswordStore: PasswordStore {
    private let backing = InMemoryPasswordStore()
    private let rejectedID: SavedPasswordID?
    private var lists = 0
    private var reads = 0
    private var saves = 0
    private var deletes = 0

    init(rejectedID: SavedPasswordID? = nil) { self.rejectedID = rejectedID }

    func counts() -> (total: Int, reads: Int, saves: Int, deletes: Int) {
        (lists + reads + saves + deletes, reads, saves, deletes)
    }

    func stored(_ id: SavedPasswordID) async throws -> String? { try await backing.password(for: id) }

    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata] {
        lists += 1
        return try await backing.list(origin: origin)
    }

    func password(for id: SavedPasswordID) async throws -> String? {
        reads += 1
        return try await backing.password(for: id)
    }

    func save(_ password: String, for id: SavedPasswordID) async throws {
        saves += 1
        if id == rejectedID { throw MigrationSecretFailure() }
        try await backing.save(password, for: id)
    }

    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool {
        saves += 1
        if id == rejectedID { throw MigrationSecretFailure() }
        return try await backing.insertIfAbsent(password, for: id)
    }

    func delete(_ id: SavedPasswordID) async throws {
        deletes += 1
        try await backing.delete(id)
    }
}
