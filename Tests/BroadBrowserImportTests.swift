import Darwin
import Foundation
import SQLite3

/// New presets accidentally taking Safari's schema or Chrome's directory must
/// fail on real fixture files, while the generic route accepts only HTML.
@main enum BroadBrowserImportTests {
    static func main() {
        do { try run() } catch { reportTestFailure(error) }
    }
    static func run() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("aer-broad-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let presets: [(ImportBrowser, String)] = [
            (.vivaldi, "Library/Application Support/Vivaldi"),
            (.edge, "Library/Application Support/Microsoft Edge"),
            (.brave, "Library/Application Support/BraveSoftware/Brave-Browser")
        ]
        var failures: [String] = []
        for (browser, relative) in presets {
            do {
                let root = home.appendingPathComponent(relative, isDirectory: true)
                let profile = root.appendingPathComponent("Profile 1", isDirectory: true)
                let first = root.appendingPathComponent("Default", isDirectory: true)
                try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: first.appendingPathComponent("Bookmarks"))
                try JSONSerialization.data(withJSONObject: ["profile": ["last_used": "Profile 1", "info_cache": ["Default": ["name": "Personal"], "Profile 1": ["name": "Work"]]]]).write(to: root.appendingPathComponent("Local State"))
                try history(profile.appendingPathComponent("History"), chromium: true)
                try Data(#"{"version":1,"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","name":"Saved site","url":"https://saved.test/","nickname":"work","vivaldi":{"speedDial":true}},{"type":"url","name":"unsafe","url":"javascript:alert(1)"}]},"other":{"type":"folder","children":[]}}}"#.utf8).write(to: profile.appendingPathComponent("Bookmarks"))
                let before = try ["History", "Bookmarks", "Local State"].map { name in try Data(contentsOf: (name == "Local State" ? root : profile).appendingPathComponent(name)) }
                let sources = try BrowserImportSources.discover(browser: browser, homeURL: home)
                try require(sources.map(\.url) == [profile, first] && sources.first?.title == "Work (Profile 1)", "\(browser.title) must find and order its own real Chromium profile directories")
                try require(sources.first?.id == "\(browser.rawValue)/Profile 1", "Source identity must retain the selected browser's namespace")
                try require(BrowserImportSources.accessFolder(for: browser, homeURL: home) == root, "Access must request the selected browser's narrow root")
                let payload = try BrowserImportReader.read(at: profile, browser: browser)
                try require(payload.browser == browser && payload.history.count == 1 && payload.sites.count == 1, "New Chromium source must read its History and Bookmarks together")
                try require(payload.history[0].url == "https://visit.test/" && payload.history[0].visitedAt == 1577836800.25 && payload.history[0].title == "Visited site", "Chromium epoch and Unicode-safe history contents must survive import")
                try require(payload.sites[0].url == "https://saved.test/" && payload.sites[0].title == "Saved site", "Extra Vivaldi metadata is ignored and unsafe bookmark schemes are rejected")
                let after = try ["History", "Bookmarks", "Local State"].map { name in try Data(contentsOf: (name == "Local State" ? root : profile).appendingPathComponent(name)) }
                try require(before == after, "Source databases, bookmarks and profile metadata must be byte-preserved")
            } catch { failures.append("\(browser.title): \(error)") }
        }
        do { try otherFiles(home) } catch { failures.append("Generic HTML: \(error)") }
        do { try confinedVivaldi(home) } catch { failures.append("Vivaldi confinement: \(error)") }
        try require(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS: Vivaldi/Edge/Brave profiles, shared Chromium data and epochs, source identity, byte preservation and HTML-only generic import")
    }
    static func otherFiles(_ home: URL) throws {
        let file = home.appendingPathComponent("bookmarks.HTML")
        try Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF='https://one.test/'>One &amp; Two</A><DT><A HREF='javascript:alert(1)'>Unsafe</A><DT><A HREF='https://one.test/'>Duplicate</A></DL>".utf8).write(to: file)
        let payload = try BrowserImportReader.read(at: file, browser: .other)
        try require(payload.browser == .other && payload.history.isEmpty && payload.sites.count == 1 && payload.sites[0].title == "One & Two", "Common HTML exports import bookmarks only with safe URLs and duplicate handling")
        let database = home.appendingPathComponent("History.db")
        try history(database, chromium: false)
        do {
            _ = try BrowserImportReader.read(at: database, browser: .other)
            throw TestFailure(description: "Generic HTML mode must never interpret a source database as Safari")
        } catch let error as BrowserImportError { try require(error == .unsupported, "Non-HTML generic sources must return useful unsupported-format guidance") }
        do {
            _ = try BrowserImportReader.read(at: home, browser: .other)
            throw TestFailure(description: "Generic HTML mode must not read arbitrary profile directories")
        } catch let error as BrowserImportError { try require(error == .unsupported, "Generic profile folder is unsupported") }
    }
    static func confinedVivaldi(_ home: URL) throws {
        let fakeHome = home.appendingPathComponent("Symlink", isDirectory: true)
        let parent = fakeHome.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: parent.appendingPathComponent("Vivaldi"), withDestinationURL: home.appendingPathComponent("Library/Application Support/Vivaldi"))
        do {
            _ = try BrowserImportSources.discover(browser: .vivaldi, homeURL: fakeHome)
            throw TestFailure(description: "Vivaldi source must reject a symlinked profile root")
        } catch let error as BrowserImportSourceError { try require(error == .invalidSource, "Symlinked roots must retain descriptor confinement") }
    }
    static func history(_ url: URL, chromium: Bool) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK, let connection else { throw TestFailure(description: "Fixture SQLite must open") }
        defer { sqlite3_close(connection) }
        let sql = chromium
            ? "CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://visit.test/','Visited site'); INSERT INTO visits VALUES(1,1,13222310400250000);"
            : "CREATE TABLE history_items(id INTEGER PRIMARY KEY,url TEXT); CREATE TABLE history_visits(id INTEGER PRIMARY KEY,history_item INTEGER,title TEXT,visit_time REAL); INSERT INTO history_items VALUES(1,'https://visit.test/'); INSERT INTO history_visits VALUES(1,1,'Visited site',599529600.25);"
        try require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK, "Literal browser fixture must initialize")
    }
}
