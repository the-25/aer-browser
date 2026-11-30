import Darwin
import Foundation
import SQLite3

@main struct BrowserImportSourcesTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    static func run() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-import-source-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(String, (URL) throws -> Void)] = [
            ("Safari metadata discovery", safariMetadata),
            ("Safari container fallback", safariContainer),
            ("Firefox standard profiles", firefoxProfiles),
            ("absent profiles", absentProfiles),
            ("Chrome Default without metadata", chromeDefault),
            ("Chrome account-password-only profile", chromeAccountPasswordsOnly),
            ("Chrome legacy-session-only profile", chromeLegacySessionOnly),
            ("SQLite database and WAL remain unchanged", unchangedDatabase),
            ("canonical access-panel starting locations", accessFolders),
            ("Chrome profile ordering and display names", chromeProfiles),
            ("Chrome multiple profiles without metadata", chromeUnlistedProfiles),
            ("malformed and bounded Local State", invalidMetadata),
            ("metadata path traversal", pathTraversal),
            ("symlink escape rejection", symlinks),
            ("unsupported source file types", invalidFiles),
            ("permission-denied classification", permissions),
            ("Safari fallback access target", safariFallbackAccessTarget),
            ("Chrome profile metadata access target", chromeProfileAccessTarget),
            ("Chrome Local State access target", chromeMetadataAccessTarget),
            ("denied home retains a narrow browser target", deniedHomeAccessTarget),
            ("profile-count bound", tooManyProfiles)
        ]
        var failures: [String] = []
        for (name, test) in cases {
            let home = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            do { try test(home) }
            catch { failures.append("\(name): \(error)") }
        }
        try require(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS: explicit browser-source discovery, canonical profiles, metadata bounds, permissions and symlink confinement")
    }

    static func firefoxProfiles(_ home: URL) throws {
        let parent = BrowserImportSources.accessFolder(for: .firefox, homeURL: home)
        let first = parent.appendingPathComponent("aaa.default-release", isDirectory: true)
        let second = parent.appendingPathComponent("bbb.work", isDirectory: true)
        try directory(first)
        try directory(second)
        try directory(parent.appendingPathComponent("empty", isDirectory: true))
        try emptyFile(parent.appendingPathComponent("readme"))
        for profile in [first, second] { try emptyFile(profile.appendingPathComponent("places.sqlite")) }
        let found = try BrowserImportSources.discover(browser: .firefox, homeURL: home)
        try require(found.map(\.url) == [first, second] && Set(found.map(\.title)).count == 2,
                    "Only Firefox directories containing Places data may be offered, with distinct names")
    }

    static func safariMetadata(_ home: URL) throws {
        let folder = home.appendingPathComponent("Library/Safari", isDirectory: true)
        try directory(folder)
        // Invalid file contents are intentional: discovery must only inspect metadata.
        let history = folder.appendingPathComponent("History.db")
        let bookmarks = folder.appendingPathComponent("Bookmarks.plist")
        try Data("not a database".utf8).write(to: history)
        try Data("not a property list".utf8).write(to: bookmarks)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: history.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: history.path) }
        let sources = try BrowserImportSources.discover(browser: .safari, homeURL: home)
        try require(sources.count == 1 && sources[0].url == folder, "Safari discovers its native store without parsing history or bookmarks")
        try require(sources[0].title == "Safari", "Safari source has a display name")
        try require(try Data(contentsOf: bookmarks) == Data("not a property list".utf8), "discovery does not modify bookmark data")
        let values = try history.resourceValues(forKeys: [.fileSizeKey])
        try require(values.fileSize == 14, "discovery leaves the history file untouched")
    }

    static func safariContainer(_ home: URL) throws {
        let folder = home.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari", isDirectory: true)
        try directory(folder)
        try emptyFile(folder.appendingPathComponent("Bookmarks.plist"))
        let sources = try BrowserImportSources.discover(browser: .safari, homeURL: home)
        try require(sources.count == 1 && sources[0].url == folder, "Safari can discover the canonical container store when the main store is absent")
    }

    static func absentProfiles(_ home: URL) throws {
        try expect(.notFound) { _ = try BrowserImportSources.discover(browser: .safari, homeURL: home) }
        try expect(.notFound) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
    }

    static func chromeDefault(_ home: URL) throws {
        let root = chromeRoot(home)
        let profile = root.appendingPathComponent("Default", isDirectory: true)
        try directory(profile)
        try Data("not a database".utf8).write(to: profile.appendingPathComponent("History"))
        try Data("not bookmarks JSON".utf8).write(to: profile.appendingPathComponent("Bookmarks"))
        let before = try Data(contentsOf: profile.appendingPathComponent("History"))
        let sources = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(sources.count == 1 && sources[0].url == profile && sources[0].title == "Default", "the default Chrome profile requires no Local State")
        try require(try Data(contentsOf: profile.appendingPathComponent("History")) == before, "discovery leaves source history bytes unchanged")
    }

    static func chromeAccountPasswordsOnly(_ home: URL) throws {
        let profile = chromeRoot(home).appendingPathComponent("Default", isDirectory: true)
        try directory(profile)
        let file = profile.appendingPathComponent("Login Data For Account")
        try Data("fixture".utf8).write(to: file)
        let sources = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(sources.count == 1 && sources[0].url == profile,
                    "a profile containing only account-scoped passwords must be discoverable")
        try require(try Data(contentsOf: file) == Data("fixture".utf8), "discovery must not modify the password database")
    }

    static func chromeLegacySessionOnly(_ home: URL) throws {
        let profile = chromeRoot(home).appendingPathComponent("Default", isDirectory: true)
        try directory(profile)
        try emptyFile(profile.appendingPathComponent("Current Session"))
        let sources = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(sources.count == 1 && sources[0].url == profile,
                    "a profile containing only a supported legacy session must be discoverable")
    }

    static func unchangedDatabase(_ home: URL) throws {
        let folder = chromeRoot(home).appendingPathComponent("Default", isDirectory: true)
        try directory(folder)
        var database: OpaquePointer?
        try require(sqlite3_open(folder.appendingPathComponent("History").path, &database) == SQLITE_OK, "synthetic database opens")
        defer { sqlite3_close(database) }
        try require(sqlite3_exec(database, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE visits (url TEXT); INSERT INTO visits VALUES ('https://example.test/');", nil, nil, nil) == SQLITE_OK, "synthetic committed WAL fixture initializes")
        let names = ["History", "History-wal", "History-shm"]
        let before = try names.map { try Data(contentsOf: folder.appendingPathComponent($0)) }
        let sources = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(sources.count == 1, "a live WAL database is discoverable without opening SQLite")
        let after = try names.map { try Data(contentsOf: folder.appendingPathComponent($0)) }
        try require(after == before, "discovery preserves every database, WAL and shared-memory byte")
    }

    static func accessFolders(_ home: URL) throws {
        // No browser directories exist: asking for a panel location must not discover.
        try require(BrowserImportSources.accessFolder(for: .safari, homeURL: home).path == home.path + "/Library/Safari", "Safari panel starts at the narrow expected directory")
        try require(BrowserImportSources.accessFolder(for: .chrome, homeURL: home).path == home.path + "/Library/Application Support/Google/Chrome", "Chrome panel starts at its standard data root")
        try require(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty, "panel-location lookup has no filesystem side effects")
    }

    static func chromeProfiles(_ home: URL) throws {
        let root = chromeRoot(home)
        for name in ["Default", "Profile 2", "Profile 10", "Guest Profile", "System Profile"] {
            let profile = root.appendingPathComponent(name, isDirectory: true)
            try directory(profile)
            try emptyFile(profile.appendingPathComponent("History"))
        }
        try json(["profile": ["last_used": "Profile 2", "info_cache": [
            "Default": ["name": "Personal"], "Profile 2": ["name": " Work\n\u{2028} "],
            "Profile 10": ["name": "Personal"], "Guest Profile": ["name": "Guest"], "System Profile": ["name": "System"]
        ]]], to: root.appendingPathComponent("Local State"))
        let localState = try Data(contentsOf: root.appendingPathComponent("Local State"))
        let sources = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(sources.map { $0.url.lastPathComponent } == ["Profile 2", "Default", "Profile 10"], "last-used first, then Default; guest/system profiles are excluded")
        try require(sources.map(\.title) == ["Work (Profile 2)", "Personal (Default)", "Personal (Profile 10)"], "profile titles are cleaned and duplicate names retain the directory identity")
        try require(Set(sources.map(\.id)).count == 3, "duplicate profile names keep stable distinct identities")
        try require(try Data(contentsOf: root.appendingPathComponent("Local State")) == localState, "metadata discovery does not rewrite Local State")
    }

    static func chromeUnlistedProfiles(_ home: URL) throws {
        let root = chromeRoot(home)
        for name in ["Profile 10", "Default", "Profile 2", "Unrelated"] {
            let profile = root.appendingPathComponent(name, isDirectory: true)
            try directory(profile)
            try emptyFile(profile.appendingPathComponent("AccountBookmarks"))
        }
        let sources = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(sources.map { $0.url.lastPathComponent } == ["Default", "Profile 2", "Profile 10"], "canonical numbered profiles are discovered without metadata, using numeric order")
        try FileManager.default.removeItem(at: root.appendingPathComponent("Default"))
        try json(["profile": ["last_used": "Default"]], to: root.appendingPathComponent("Local State"))
        let after = try BrowserImportSources.discover(browser: .chrome, homeURL: home)
        try require(after.map { $0.url.lastPathComponent } == ["Profile 2", "Profile 10"], "a stale Default preference does not hide existing profiles")
    }

    static func invalidMetadata(_ home: URL) throws {
        let root = chromeRoot(home)
        try directory(root.appendingPathComponent("Default"))
        try emptyFile(root.appendingPathComponent("Default/History"))
        let metadata = root.appendingPathComponent("Local State")
        for data in [Data("{invalid".utf8), Data("[]".utf8), Data(repeating: 32, count: 1_048_577)] {
            try data.write(to: metadata)
            try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        }
    }

    static func pathTraversal(_ home: URL) throws {
        let root = chromeRoot(home)
        try directory(root)
        for name in ["../outside", "/outside", "nested/profile", "Profile\\2", ".", "..", "bad\u{0}name"] {
            try json(["profile": ["last_used": name, "info_cache": [name: ["name": "Unsafe"]]]], to: root.appendingPathComponent("Local State"))
            try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        }
    }

    static func symlinks(_ home: URL) throws {
        let outside = home.appendingPathComponent("outside", isDirectory: true)
        try directory(outside)
        try emptyFile(outside.appendingPathComponent("History"))
        let root = chromeRoot(home)
        try directory(root)
        let profile = root.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: outside)
        try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        try FileManager.default.removeItem(at: profile)
        try directory(profile)
        try FileManager.default.createSymbolicLink(at: profile.appendingPathComponent("History"), withDestinationURL: outside.appendingPathComponent("History"))
        try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        try FileManager.default.removeItem(at: profile.appendingPathComponent("History"))
        try emptyFile(profile.appendingPathComponent("History"))
        try emptyFile(outside.appendingPathComponent("Local State"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Local State"), withDestinationURL: outside.appendingPathComponent("Local State"))
        try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        try FileManager.default.removeItem(at: home.appendingPathComponent("Library"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Library"), withDestinationURL: outside)
        try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .safari, homeURL: home) }
    }

    static func invalidFiles(_ home: URL) throws {
        let folder = home.appendingPathComponent("Library/Safari", isDirectory: true)
        try directory(folder.appendingPathComponent("History.db"))
        try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .safari, homeURL: home) }
    }

    static func permissions(_ home: URL) throws {
        guard geteuid() != 0 else { throw TestFailure(description: "permission fixture must run as an unprivileged user") }
        let folder = home.appendingPathComponent("Library/Safari", isDirectory: true)
        try directory(folder)
        try emptyFile(folder.appendingPathComponent("History.db"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try expect(.accessRequired) { _ = try BrowserImportSources.discover(browser: .safari, homeURL: home) }
    }

    static func safariFallbackAccessTarget(_ home: URL) throws {
        let fallback = home.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari", isDirectory: true)
        try directory(fallback)
        try emptyFile(fallback.appendingPathComponent("History.db"))
        try withPermissions(0o000, at: fallback) {
            try expectAccessFolder(fallback) { _ = try BrowserImportSources.discover(browser: .safari, homeURL: home) }
        }
    }

    static func chromeProfileAccessTarget(_ home: URL) throws {
        let root = chromeRoot(home)
        let profile = root.appendingPathComponent("Profile 2", isDirectory: true)
        try directory(profile)
        try emptyFile(profile.appendingPathComponent("History"))
        try json(["profile": ["last_used": "Profile 2"]], to: root.appendingPathComponent("Local State"))
        // The directory can be opened, but file metadata cannot be inspected without
        // execute permission. Recovery must identify this profile rather than Chrome's root.
        try withPermissions(0o400, at: profile) {
            try expectAccessFolder(profile) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        }
    }

    static func chromeMetadataAccessTarget(_ home: URL) throws {
        let root = chromeRoot(home)
        try directory(root.appendingPathComponent("Default", isDirectory: true))
        try emptyFile(root.appendingPathComponent("Default/History"))
        let metadata = root.appendingPathComponent("Local State")
        try json(["profile": ["last_used": "Default"]], to: metadata)
        try withPermissions(0o000, at: metadata) {
            try expectAccessFolder(root) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
        }
    }

    static func deniedHomeAccessTarget(_ home: URL) throws {
        try withPermissions(0o000, at: home) {
            for (browser, suffix) in [(ImportBrowser.safari, "Library/Safari"), (.chrome, "Library/Application Support/Google/Chrome")] {
                let expected = home.appendingPathComponent(suffix, isDirectory: true)
                try expectAccessFolder(expected) { _ = try BrowserImportSources.discover(browser: browser, homeURL: home) }
            }
        }
    }

    static func tooManyProfiles(_ home: URL) throws {
        let root = chromeRoot(home)
        for number in 1...129 {
            let folder = root.appendingPathComponent("Profile \(number)", isDirectory: true)
            try directory(folder)
            try emptyFile(folder.appendingPathComponent("History"))
        }
        try expect(.invalidSource) { _ = try BrowserImportSources.discover(browser: .chrome, homeURL: home) }
    }

    static func chromeRoot(_ home: URL) -> URL { home.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true) }
    static func directory(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    static func emptyFile(_ url: URL) throws { try Data().write(to: url) }
    static func json(_ object: [String: Any], to url: URL) throws { try JSONSerialization.data(withJSONObject: object).write(to: url) }
    static func withPermissions(_ mode: Int, at url: URL, _ operation: () throws -> Void) throws {
        try require(geteuid() != 0, "permission fixture must run as an unprivileged user")
        let original = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] ?? 0o700
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: original], ofItemAtPath: url.path) }
        try operation()
    }
    static func expectAccessFolder(_ expected: URL, _ operation: () throws -> Void) throws {
        do { try operation(); throw TestFailure(description: "expected access request for \(expected.path)") }
        catch {
            let path = (error as NSError).userInfo[NSFilePathErrorKey] as? String
            try require(path == expected.standardizedFileURL.path,
                        "access recovery must target \(expected.path), received \(path ?? "no folder path")")
        }
    }
    static func expect(_ expected: BrowserImportSourceError, _ operation: () throws -> Void) throws {
        do { try operation(); throw TestFailure(description: "expected \(expected)") }
        catch is BrowserImportAccessFailure { try require(expected == .accessRequired, "expected \(expected), received accessRequired") }
        catch let error as BrowserImportSourceError { try require(error == expected, "expected \(expected), received \(error)") }
    }
}
