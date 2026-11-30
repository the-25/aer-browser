import Foundation
import SQLite3

@main struct CoreBridgeTests {
    static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    static func run() async throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("aer-profile-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: profile) }
        let profileDB = profile.appendingPathComponent("aer.sqlite3")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        _ = try await CoreStore(databaseURL: profileDB).execute(["op": "snapshot"])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: profileDB.path)
        _ = try await CoreStore(databaseURL: profileDB, protectsProfile: true).execute(["op": "snapshot"])
        for (path, expected) in [(profile.path, 0o700), (profileDB.path, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            try require((attributes[.posixPermissions] as? NSNumber)?.intValue == expected,
                        "A protected profile must tighten the permissions of existing storage")
        }
        let link = profile.appendingPathComponent("linked.sqlite3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: profileDB)
        do {
            _ = try await CoreStore(databaseURL: link, protectsProfile: true).execute(["op": "snapshot"])
            throw TestFailure(description: "Protected storage must refuse a symbolic link")
        } catch is CoreStoreError { }
        let longURL = "https://example.org/" + String(repeating: "a", count: 8300)
        var oversized = PageRecord(id: "oversized", title: String(repeating: "a\u{0301}", count: 800),
                                   url: longURL, pinned: true)
        oversized.rememberPinnedURL()
        let bounded = oversized.boundedForStorage(urlLimit: 8192, titleLimit: 512)
        try require(bounded.url == "https://example.org" && bounded.pinnedURL == bounded.url &&
                    bounded.title.unicodeScalars.count == 512 && oversized.url == longURL,
                    "Storage projection bounds website metadata while preserving the original live address")
        for engine in ["bing", "duckduckgo"] {
            let data = try JSONSerialization.data(withJSONObject: ["theme": "dark", "searchEngine": engine, "motionDuration": 0.67])
            let legacyPreferences = try JSONDecoder().decode(Preferences.self, from: data)
            let legacyPreferencesJSON = try jsonValue(legacyPreferences) as! [String: Any]
            try require(legacyPreferencesJSON["palette"] as? String == "sage", "legacy Preferences JSON defaults to the sage palette")
            try require(legacyPreferencesJSON["language"] as? String == "en", "legacy Preferences JSON defaults to English")
            try require(legacyPreferencesJSON["theme"] as? String == "dark" && legacyPreferencesJSON["searchEngine"] as? String == "google" && legacyPreferencesJSON["motionDuration"] as? Double == 0.67, "retired engines become Google while appearance and motion remain intact")
            try require(Preferences(searchEngine: engine).searchEngine == "google", "initializer must normalize retired engines before setup or preferences saving")
        }
        let defaultsJSON = try jsonValue(Preferences()) as! [String: Any]
        let legacySnapshot = try JSONDecoder().decode(Snapshot.self, from: Data(#"{"pages":[],"activeID":null,"bookmarks":[],"history":[],"preferences":{"theme":"system","searchEngine":"google","motionDuration":0.24}}"#.utf8))
        let legacySnapshotJSON = try jsonValue(legacySnapshot) as! [String: Any]
        try require((legacySnapshotJSON["siteZoom"] as? [String: Double])?.isEmpty == true,
                    "legacy Snapshot JSON acquires an empty site zoom map")
        try require(defaultsJSON["palette"] as? String == "sage", "new preferences use the sage palette")
        try require(defaultsJSON["searchEngine"] as? String == "google", "new preferences use Google")
        try require(defaultsJSON["language"] as? String == "en", "new preferences use English independently of macOS")
        let graphite = try JSONDecoder().decode(Preferences.self, from: Data(#"{"theme":"light","searchEngine":"yandex","motionDuration":0.5,"palette":"graphite","language":"ru"}"#.utf8))
        try require(graphite.searchEngine == "yandex", "Preferences JSON preserves Yandex")
        try require((try jsonValue(graphite) as! [String: Any])["palette"] as? String == "graphite", "Preferences JSON preserves an explicit palette")
        let legacyPage = try JSONDecoder().decode(PageRecord.self, from: Data(#"{"id":"legacy","title":"Legacy","url":""}"#.utf8))
        let legacyJSON = try jsonValue(legacyPage) as! [String: Any]
        try require(legacyJSON["pinned"] as? Bool == false, "legacy PageRecord JSON defaults to an unpinned tab")
        let defaultJSON = try jsonValue(PageRecord(id: "default", title: "Default", url: "")) as! [String: Any]
        try require(defaultJSON["pinned"] as? Bool == false, "existing PageRecord initializer creates an unpinned tab")
        let pinnedPage = try JSONDecoder().decode(PageRecord.self, from: Data(#"{"id":"p1","title":"Заметки","url":"https://example.net","pinned":true}"#.utf8))
        let pinnedJSON = try jsonValue(pinnedPage) as! [String: Any]
        try require(pinnedJSON["pinned"] as? Bool == true, "PageRecord JSON preserves its pin")
        do {
            _ = try JSONDecoder().decode(PageRecord.self, from: Data(#"{"id":"invalid","title":"Invalid","url":"","pinned":"true"}"#.utf8))
            throw TestFailure(description: "non-boolean pin must fail to decode")
        } catch is DecodingError { }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-bridge-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.sqlite3")
        var page = pinnedPage
        page.rememberPinnedURL()
        do {
            let store = CoreStore(databaseURL: url)
            let empty = try await store.execute(["op": "snapshot"])
            try require(empty.pages.isEmpty && empty.bookmarks.isEmpty)
            try require(empty.preferences.searchEngine == "google", "fresh Swift/Rust storage defaults to Google")
            try require(empty.preferences.language == "en", "fresh Swift/Rust storage defaults to English")
            try require(empty.siteZoom.isEmpty, "fresh Swift/Rust storage has no custom site zoom")
            let zoomed = try await store.execute(["op": "site_zoom_set", "host": "Example.NET.", "factor": 1.25])
            try require(zoomed.siteZoom == ["example.net": 1.25], "bridge returns the normalized site zoom snapshot")
            _ = try await store.execute(["op": "save_session", "pages": try jsonValue([page]), "activeID": "p1"])
            _ = try await store.execute(["op": "bookmark_toggle", "url": page.url, "title": page.title])
            _ = try await store.execute(["op": "visit", "url": page.url, "title": page.title])
            _ = try await store.execute(["op": "preferences_save", "preferences": try jsonValue(graphite)])
        }
        let reopened = CoreStore(databaseURL: url)
        let saved = try await reopened.execute(["op": "snapshot"])
        try require(saved.pages == [page] && saved.activeID == "p1", "session survives Swift/Rust reopen")
        try require(saved.bookmarks.first?.title == "Заметки", "Unicode survives bridge")
        try require(saved.history.first?.url == page.url, "history is durable")
        try require(saved.preferences == graphite, "palette and independent preferences survive Swift/Rust reopen")
        try require(saved.preferences.language == "ru", "Russian survives Swift/Rust reopen")
        try require(saved.siteZoom == ["example.net": 1.25], "site zoom survives Swift/Rust reopen and unrelated commands")
        for command: [String: Any] in [
            ["op": "site_zoom_set", "host": "example.net/path", "factor": 1.5],
            ["op": "site_zoom_set", "host": "example.net", "factor": 0.1]
        ] {
            do {
                _ = try await reopened.execute(command)
                throw TestFailure(description: "invalid site zoom must fail")
            } catch is CoreStoreError { }
        }
        try require(try await reopened.execute(["op": "snapshot"]).siteZoom == ["example.net": 1.25],
                    "invalid site zoom commands preserve the saved scale")
        let resetZoom = try await reopened.execute(["op": "site_zoom_set", "host": "example.net", "factor": 1.0])
        try require(resetZoom.siteZoom.isEmpty, "100 percent clears the stored site override")
        let resetReopened = try await CoreStore(databaseURL: url).execute(["op": "snapshot"])
        try require(resetReopened.siteZoom.isEmpty, "site zoom reset survives Swift/Rust reopen")
        do {
            _ = try await reopened.execute(["op": "preferences_save", "preferences": ["theme": "dark", "searchEngine": "yandex", "motionDuration": 0.9, "palette": "sage", "language": "de"]])
            throw TestFailure(description: "invalid language must fail")
        } catch is CoreStoreError { }
        try require(try await reopened.execute(["op": "snapshot"]).preferences == graphite, "invalid language leaves all saved preferences unchanged")
        do {
            _ = try await reopened.execute(["op": "preferences_save", "preferences": ["theme": "dark", "searchEngine": "yandex", "motionDuration": 0.9, "palette": "invalid"]])
            throw TestFailure(description: "invalid palette must fail")
        } catch is CoreStoreError { }
        let afterInvalidPalette = try await reopened.execute(["op": "snapshot"])
        try require(afterInvalidPalette.preferences == graphite, "invalid palette leaves all saved preferences unchanged")
        for engine in ["bing", "duckduckgo", "unknown"] {
            do {
                _ = try await reopened.execute(["op": "preferences_save", "preferences": ["theme": "dark", "searchEngine": engine, "motionDuration": 0.9, "palette": "sage"]])
                throw TestFailure(description: "retired or unknown search engine must fail to save")
            } catch is CoreStoreError { }
        }
        try require(try await reopened.execute(["op": "snapshot"]).preferences == graphite, "invalid engines leave all saved preferences unchanged")
        do { _ = try await reopened.execute(["op": "unknown"]); throw TestFailure(description: "invalid op must fail") }
        catch is CoreStoreError { }
        let invalid = folder.appendingPathComponent("existing-file")
        try Data("preserve-me".utf8).write(to: invalid)
        do {
            _ = try await CoreStore(databaseURL: invalid).execute(["op": "snapshot"])
            throw TestFailure(description: "corrupt database must fail")
        } catch is CoreStoreError { }
        let preserved = try String(contentsOf: invalid, encoding: .utf8)
        try require(preserved == "preserve-me", "failed opening must preserve file")
        try await initializationFailureNeedsReadOnlyRetry(folder)
        print("PASS: Swift/Rust bridge pin and palette persistence, legacy decoding, preference validation, Unicode, invalid commands, corrupt DB preservation")
    }

    static func initializationFailureNeedsReadOnlyRetry(_ folder: URL) async throws {
        for firstOperation in ["snapshot", "save_session"] {
            let path = folder.appendingPathComponent("locked-open-\(firstOperation).sqlite3")
            var saved = PageRecord(id: "saved", title: "Durable", url: "https://saved.test/", pinned: true)
            saved.rememberPinnedURL()
            do {
                let initializer = CoreStore(databaseURL: path)
                _ = try await initializer.execute(["op": "save_session", "pages": try jsonValue([saved]), "activeID": saved.id])
            }
            var blocker: OpaquePointer?
            try require(sqlite3_open(path.path, &blocker) == SQLITE_OK, "Synthetic lock connection opens")
            defer {
                sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil)
                sqlite3_close(blocker)
            }
            try require(sqlite3_exec(blocker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK, "Synthetic initialization lock starts")
            let store = CoreStore(databaseURL: path)
            let placeholder = PageRecord(id: "placeholder", title: "New Tab", url: "")
            let write: [String: Any] = ["op": "save_session", "pages": try jsonValue([placeholder]), "activeID": placeholder.id]
            do {
                _ = try await store.execute(firstOperation == "snapshot" ? ["op": "snapshot"] : write)
                throw TestFailure(description: "Locked initialization must fail")
            } catch is CoreStoreError { }
            try require(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil) == SQLITE_OK, "Synthetic initialization lock ends")
            do {
                _ = try await store.execute(write)
                throw TestFailure(description: "A write must not reopen failed initialization or overwrite an unrestored session")
            } catch is CoreStoreError { }
            let unchanged = try await CoreStore(databaseURL: path).execute(["op": "snapshot"])
            try require(unchanged.pages == [saved] && unchanged.activeID == saved.id,
                        "A write after failed initialization preserves the durable session")
            let recovered = try await store.execute(["op": "snapshot"])
            try require(recovered.pages == [saved] && recovered.activeID == saved.id,
                        "An explicit read-only snapshot can retry initialization after the lock clears")
            let updated = try await store.execute(write)
            try require(updated.pages == [placeholder] && updated.activeID == placeholder.id,
                        "Successful restoration enables ordinary session writes")
            do {
                _ = try await store.execute(["op": "unknown"])
                throw TestFailure(description: "Invalid command must fail")
            } catch is CoreStoreError { }
            let bookmarked = try await store.execute(["op": "bookmark_toggle", "url": "https://retry.test/", "title": "Retry"])
            try require(bookmarked.bookmarks.first?.url == "https://retry.test/",
                        "A failed mutation on a healthy handle does not require a snapshot retry")
        }
    }
    static func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
