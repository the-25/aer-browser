import AppKit
import Foundation
import SQLite3
import WebKit

@main struct BrowserStorageRecoveryTests {
    @MainActor static func main() async {
        do { try await verify() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func verify() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-storage-recovery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for editsDuringFailure in [false, true] {
            let url = folder.appendingPathComponent("\(editsDuringFailure).sqlite3")
            let saved = [PageRecord(id: "saved-first", title: "New Tab", url: "", pinned: true),
                         PageRecord(id: "saved-last", title: "New Tab", url: "")]
            let savedPreferences = Preferences(theme: "dark", searchEngine: "yandex", palette: "graphite", language: "ru")
            do {
                let initializer = CoreStore(databaseURL: url)
                _ = try await initializer.execute(["op": "save_session", "pages": try json(saved), "activeID": saved[1].id])
                _ = try await initializer.execute(["op": "complete_setup", "preferences": try json(savedPreferences)])
                _ = try await initializer.execute(["op": "visit", "url": "https://retained.test/", "title": "Retained visit"])
            }
            var blocker: OpaquePointer?
            try require(sqlite3_open(url.path, &blocker) == SQLITE_OK, "Open the synthetic recovery lock")
            defer {
                sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil)
                sqlite3_close(blocker)
            }
            try require(sqlite3_exec(blocker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK, "Lock initialization before restore")
            let store = CoreStore(databaseURL: url)
            let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
            await model.restore()
            try require(model.storageError != nil && !model.preparingWelcome && model.livePageCount == 0,
                        "Failed restoration must show a recoverable error without starting website views")
            var earlyID: String?
            var changedPreferences: Preferences?
            if editsDuringFailure {
                model.newPage()
                earlyID = model.activeID
                model.searchText = "Keep this draft"
                model.searchEdited = true
                var preferences = model.preferences
                preferences.palette = "milk"
                preferences.searchEngine = "yandex"
                model.updatePreferences(preferences)
                var expectedPreferences = savedPreferences
                expectedPreferences.palette = "milk"
                changedPreferences = expectedPreferences
            }
            try require(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil) == SQLITE_OK, "Release the synthetic recovery lock")
            let unchanged = try await CoreStore(databaseURL: url).execute(["op": "snapshot"])
            try require(unchanged.pages.map(\.id) == saved.map(\.id) && unchanged.preferences == savedPreferences,
                        "Startup failure and early edits cannot replace durable data")
            await model.restore()
            let recovered = try await store.execute(["op": "snapshot"])
            await Task.yield()
            try require(model.pages.prefix(2).map(\.id) == saved.map(\.id) && recovered.pages.prefix(2).map(\.id) == saved.map(\.id),
                        "An explicit restore retry must recover and retain the previously saved session")
            try require(model.history.count == 1 && recovered.history.count == 1 && model.storageError == nil && !model.welcomePresented,
                        "Successful restore clears its error and retains history and completed setup")
            if let earlyID, let changedPreferences {
                try require(model.activeID == earlyID && model.searchText == "Keep this draft" && model.searchEdited,
                            "Recovery merges early tabs while preserving their draft and active identity")
                try require(model.preferences == changedPreferences && recovered.preferences == changedPreferences,
                            "Preferences changed during failure must persist after successful recovery")
            } else {
                try require(model.activeID == saved[1].id && model.preferences == savedPreferences,
                            "Recovery without early edits restores the saved active page and preferences")
            }
            let ids = model.pages.map(\.id)
            await model.restore()
            try require(model.pages.map(\.id) == ids && model.livePageCount == 0,
                        "Repeated successful restore must not duplicate tabs or allocate blank-page WebViews")
        }
        AerL10n.language = "en"
        print("PASS: explicit startup-storage recovery preserves durable session/history/setup, merges early tabs/drafts, persists early preferences and stays idempotent")
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
