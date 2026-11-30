import Foundation
import SQLite3

@main struct BrowserImportTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    static func run() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aer-import-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try chromeProfile(directory.appendingPathComponent("chrome"))
        try chromeAccountStores(directory.appendingPathComponent("chrome-accounts"))
        try safariProfile(directory.appendingPathComponent("safari"))
        try firefoxProfile(directory.appendingPathComponent("firefox"))
        try exportedBookmarks(directory)
        try safariExport(directory.appendingPathComponent("safari-export"))
        try safariBookmarkCompatibility(directory)
        try unicodeTitleBounds(directory)
        try exportFolderBounds(directory)
        try rejectedInputs(directory)
        try limits(directory)
        try permissionFailures(directory.appendingPathComponent("permission-fixtures"))
        try permissionErrorMapping()
        try refreshedSourceMetadata(directory.appendingPathComponent("cached-source"))
        try cachedSymlinkRejection(directory.appendingPathComponent("cached-symlink"))
        try malformedSQLiteURLs(directory.appendingPathComponent("malformed-sqlite-urls"))
        print("PASS: browser import formats, epochs, WAL snapshots, URL validation and limits")
    }

    static func chromeProfile(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("History")
        let db = try openDatabase(path)
        defer { sqlite3_close(db) }
        try execute(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT); CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);")
        try execute(db, "INSERT INTO urls VALUES (1,'https://example.net/a','First'),(2,'https://example.org/b','Latest'),(3,'javascript:alert(1)','Unsafe'),(4,'https://user:secret@example.net/','Credentials'); INSERT INTO visits VALUES (1,1,13344473600000000),(2,2,13344473601000000),(3,3,13344473602000000),(4,4,13344473603000000);")
        try writeJSON(["version":1,"roots":["bookmark_bar":["type":"folder","children":[["type":"url","url":"https://example.net/a","name":"Pinned"],["type":"folder","children":[["type":"url","url":"https://example.org/b","name":String(repeating:"x",count:700)],["type":"url","url":"https://example.net/a","name":"Duplicate"],["type":"url","url":"file:///tmp/local","name":"Unsafe"],["type":"url","url":"https://user@example.net/","name":"Credentials"]]]]]]], to:folder.appendingPathComponent("Bookmarks"))
        let before = try sourceBytes(folder)
        let payload = try BrowserImportReader.read(at: folder, browser: .chrome)
        try require(payload.browser == .chrome && payload.history.count == 2 && payload.sites.count == 2, "profile imports both stores and filters unsafe URLs")
        try require(payload.history[0].title == "Latest" && payload.history[0].visitedAt == 1_700_000_001, "Chrome Windows epoch converts to UNIX seconds and sorts newest first")
        try require(payload.sites[1].title.count == 512, "imported titles are bounded")
        try require(try sourceBytes(folder) == before, "read-only WAL import must leave source files and contents untouched")
        try require(payload.history.contains(where:{$0.url == "https://example.org/b"}), "committed WAL visit must not disappear")
        try require(try BrowserImportReader.read(at:path,browser:.chrome).sites.isEmpty, "selecting History alone must not read adjacent bookmarks")
        try require(try BrowserImportReader.read(at:folder.appendingPathComponent("Bookmarks"),browser:.chrome).history.isEmpty, "selecting Bookmarks alone must not read adjacent history")
        try execute(db,"BEGIN; INSERT INTO urls VALUES (5,'https://example.test/uncommitted','Uncommitted'); INSERT INTO visits VALUES(5,5,13344473604000000);")
        defer { try? execute(db,"ROLLBACK;") }
        let duringTransaction = try BrowserImportReader.read(at:path,browser:.chrome)
        try require(!duringTransaction.history.contains(where:{$0.title == "Uncommitted"}), "WAL snapshot imports only committed visits")
    }

    static func chromeAccountStores(_ folder:URL) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try writeJSON(["version":1,"roots":[:]],to:folder.appendingPathComponent("Bookmarks"))
        try writeJSON(["version":1,"roots":["bookmark_bar":["type":"folder","children":[["type":"url","url":"https://example.test/account","name":"Account site"]]]]],to:folder.appendingPathComponent("AccountBookmarks"))
        try require(try BrowserImportReader.read(at:folder,browser:.chrome).sites.first?.title == "Account site", "profile includes separate Chrome account bookmark store")
        try require(try BrowserImportReader.read(at:folder.appendingPathComponent("AccountBookmarks"),browser:.chrome).sites.count == 1, "individual account store can be chosen explicitly")
        try FileManager.default.removeItem(at:folder.appendingPathComponent("AccountBookmarks"))
        try Data("encrypted bytes".utf8).write(to:folder.appendingPathComponent("EncryptedAccountBookmarks2"))
        do { _ = try BrowserImportReader.read(at:folder,browser:.chrome); throw TestFailure(description:"encrypted-only store cannot be silently skipped") }
        catch let error as BrowserImportError { try require(error.localizedDescription.contains("HTML"),"encrypted Chrome store directs to HTML export") }
    }

    static func safariProfile(_ folder: URL) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let db = try openDatabase(folder.appendingPathComponent("History.db"))
        defer { sqlite3_close(db) }
        try execute(db,"CREATE TABLE history_items (id INTEGER PRIMARY KEY,url TEXT); CREATE TABLE history_visits (id INTEGER PRIMARY KEY,history_item INTEGER,title TEXT,visit_time REAL); INSERT INTO history_items VALUES (1,'https://apple.com/'),(2,'https://example.test/safari'); INSERT INTO history_visits VALUES (1,1,'Apple',721692800.25),(2,2,'Safari page',721692801.5);")
        let plist:[String:Any] = ["WebBookmarkType":"WebBookmarkTypeList","Children":[["WebBookmarkType":"WebBookmarkTypeList","Title":"Favorites","Children":[["WebBookmarkType":"WebBookmarkTypeLeaf","URLString":"https://apple.com/","URIDictionary":["title":"Apple"]],["WebBookmarkType":"WebBookmarkTypeLeaf","URLString":"data:text/plain,unsafe","URIDictionary":["title":"Unsafe"]]]]]]
        try PropertyListSerialization.data(fromPropertyList:plist,format:.binary,options:0).write(to:folder.appendingPathComponent("Bookmarks.plist"))
        let payload = try BrowserImportReader.read(at:folder,browser:.safari)
        try require(payload.history.count == 2 && payload.sites.count == 1, "native Safari profile sources")
        try require(payload.history[0].visitedAt == 1_700_000_001.5, "Safari reference epoch preserves sub-second precision")
        try require(payload.sites[0].title == "Apple", "Safari leaf title comes from URI dictionary")
        try require(try BrowserImportReader.read(at:folder.appendingPathComponent("Bookmarks.plist"),browser:.safari).history.isEmpty, "individual Safari source stays isolated")
    }

    static func firefoxProfile(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let db = try openDatabase(folder.appendingPathComponent("places.sqlite"))
        defer { sqlite3_close(db) }
        try execute(db, """
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT);
            CREATE TABLE moz_historyvisits (id INTEGER PRIMARY KEY, place_id INTEGER, visit_date INTEGER, visit_type INTEGER);
            CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, parent INTEGER, fk INTEGER, title TEXT, guid TEXT);
            INSERT INTO moz_places VALUES (1,'https://firefox.example/','A visit'),(2,'https://download.example/','Download');
            INSERT INTO moz_historyvisits VALUES (1,1,1700000001250000,1),(2,2,1700000002000000,7);
            INSERT INTO moz_bookmarks VALUES (1,1,0,1,'My bookmark','bookmark____');
            """)
        let before = try sourceBytes(folder)
        let payload = try BrowserImportReader.read(at: folder, browser: .firefox)
        try require(payload.history.count == 1 && payload.history.first?.visitedAt == 1_700_000_001.25 &&
                    payload.sites.first?.title == "My bookmark", "Firefox must import bookmarks and UNIX microsecond visits without download entries")
        try require(try sourceBytes(folder) == before, "Firefox import must leave the profile unchanged")
        try withDeniedAccess(folder.appendingPathComponent("places.sqlite")) {
            try expectAccessRequired { _ = try BrowserImportReader.read(at: folder, browser: .firefox) }
        }
    }

    static func exportedBookmarks(_ folder: URL) throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE><H1>Bookmarks</H1><DL><p>
        <DT><H3>Favorites</H3><DL><p>
        <DT><A HREF="https://example.net/?a=1&amp;b=2">Notes &amp; &#x1F331; &quot;ideas&quot;</A>
        <DT><a href='https://example.org/' ADD_DATE="1700000000">Second</a>
        <DT><A HREF="https://example.org/">Duplicate</A>
        <DT><A HREF="javascript:alert(1)">Unsafe</A>
        </DL><p></DL><p>
        """
        let path = folder.appendingPathComponent("Bookmarks.html")
        try Data(html.utf8).write(to:path)
        for browser in ImportBrowser.allCases {
            let payload = try BrowserImportReader.read(at:path,browser:browser)
            try require(payload.sites.count == 2 && payload.history.isEmpty, "every source choice accepts the common Netscape bookmark HTML format")
            try require(payload.sites[0].url == "https://example.net/?a=1&b=2" && payload.sites[0].title == "Notes & 🌱 \"ideas\"", "HTML entities decode in URL and title")
        }
    }

    static func safariExport(_ folder: URL) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try writeJSON(["metadata":["browser_name":"Safari","schema_version":1,"data_type":"history"],"history":[["url":"https://example.test/old","title":"Old","time_usec":1_700_000_000_000_000],["url":"https://example.test/new","time_usec":1_700_000_003_123_456]]],to:folder.appendingPathComponent("История — Личный.json"))
        try Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF=\"https://example.test/pinned\">Saved</A></DL>".utf8).write(to:folder.appendingPathComponent("Закладки.html"))
        try Data("unrelated sensitive data".utf8).write(to:folder.appendingPathComponent("Passwords.csv"))
        try writeJSON(["metadata":["schema_version":1,"data_type":"payment_cards"],"payment_cards":[["card_number":"not for import"]]],to:folder.appendingPathComponent("PaymentCards.json"))
        let payload = try BrowserImportReader.read(at:folder,browser:.safari)
        try require(payload.history.count == 2 && payload.sites.count == 1, "localized Safari export names identified by content")
        try require(abs(payload.history[0].visitedAt - 1_700_000_003.123456) < 0.000001, "official Safari JSON uses UNIX microseconds")
        try require(payload.history[0].title == "example.test", "missing export title falls back to host")
    }

    static func rejectedInputs(_ folder: URL) throws {
        let malformed = folder.appendingPathComponent("Malformed.json")
        try Data("{broken".utf8).write(to:malformed)
        try expectError("malformed JSON") { _ = try BrowserImportReader.read(at:malformed,browser:.chrome) }
        let arbitrary = folder.appendingPathComponent("arbitrary.html")
        try Data("<html><a href=\"https://example.net/\">Not an export</a></html>".utf8).write(to:arbitrary)
        try expectError("arbitrary HTML is not a bookmark export") { _ = try BrowserImportReader.read(at:arbitrary,browser:.safari) }
        let brokenAnchor = folder.appendingPathComponent("BrokenBookmarks.html")
        try Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><A HREF=\"https://example.test/ok\">Good</A><A HREF=\"https://example.test/missing\">Missing close</DL>".utf8).write(to:brokenAnchor)
        try expectError("broken bookmark HTML cannot silently lose links") { _ = try BrowserImportReader.read(at:brokenAnchor,browser:.safari) }
        let corrupt = folder.appendingPathComponent("History.db")
        try Data("not SQLite".utf8).write(to:corrupt)
        try expectError("corrupt database") { _ = try BrowserImportReader.read(at:corrupt,browser:.safari) }
        let zip = folder.appendingPathComponent("Safari.zip")
        try Data([0x50,0x4B,0x03,0x04]).write(to:zip)
        do { _ = try BrowserImportReader.read(at:zip,browser:.safari); throw TestFailure(description:"ZIP needs actionable rejection") }
        catch let error as BrowserImportError { try require(error.localizedDescription.contains("Unzip"),"unsupported ZIP explains extraction") }
        try expectError("missing source") { _ = try BrowserImportReader.read(at:folder.appendingPathComponent("missing"),browser:.chrome) }
    }

    static func safariBookmarkCompatibility(_ folder:URL) throws {
        let path = folder.appendingPathComponent("CompatibleBookmarks.plist")
        let plist:[String:Any] = ["WebBookmarkFileVersion":1,"Children":[["WebBookmarkType":"WebBookmarkTypeList","Title":"Empty"],["WebBookmarkType":"WebBookmarkTypeLeaf","URLString":"HTTPS://EXAMPLE.TEST:443","URIDictionary":["title":"First"]],["WebBookmarkType":"WebBookmarkTypeLeaf","URLString":"https://example.test/","URIDictionary":["title":"Duplicate"]]]]
        try PropertyListSerialization.data(fromPropertyList:plist,format:.xml,options:0).write(to:path)
        let payload = try BrowserImportReader.read(at:path,browser:.safari)
        try require(payload.sites.count == 1 && payload.sites[0].url == "https://example.test/", "Safari root may identify itself by file version; empty folders and canonical duplicate URLs are supported")
    }

    static func unicodeTitleBounds(_ folder:URL) throws {
        let path = folder.appendingPathComponent("UnicodeTitles.json")
        let accent = "e\u{301}"
        let flag = "🇬🇧"
        let family = "👩‍👩‍👧‍👦"
        let titles = [String(repeating:accent,count:400),String(repeating:flag,count:400),String(repeating:family,count:200)]
        let leaves = titles.enumerated().map { ["type":"url","url":"https://example.test/unicode/\($0.offset)","name":$0.element] }
        try writeJSON(["version":1,"roots":["bookmark_bar":["type":"folder","children":leaves]]],to:path)
        let payload = try BrowserImportReader.read(at:path,browser:.chrome)
        try require(payload.sites.allSatisfy { !$0.title.isEmpty && $0.title.unicodeScalars.count <= 512 }, "imported titles obey the Rust storage scalar limit")
        try require(payload.sites[0].title == String(repeating:accent,count:256), "decomposed accents remain complete at the scalar boundary")
        try require(payload.sites[1].title == String(repeating:flag,count:256), "flag pairs remain complete at the scalar boundary")
        try require(payload.sites[2].title == String(repeating:family,count:73), "joined emoji remain complete rather than leaving a trailing joiner")
    }

    static func exportFolderBounds(_ parent:URL) throws {
        let oversized = parent.appendingPathComponent("oversized-export")
        try FileManager.default.createDirectory(at:oversized,withIntermediateDirectories:true)
        for index in 0..<5 {
            let file = oversized.appendingPathComponent("History-\(index).json")
            try writeJSON(["metadata":["schema_version":1,"data_type":"history"],"history":[["url":"https://example.test/\(index)","time_usec":1_700_000_000_000_000]]],to:file)
            let handle = try FileHandle(forWritingTo:file)
            try handle.seekToEnd()
            try handle.write(contentsOf:Data(repeating:0x20,count:14*1024*1024))
            try handle.close()
        }
        do { _ = try BrowserImportReader.read(at:oversized,browser:.safari); throw TestFailure(description:"multiple individually valid exports must obey aggregate input budget") }
        catch let error as BrowserImportError { try require(error.localizedDescription.contains("size limit"),"aggregate size overflow has clear guidance") }
        let merged = parent.appendingPathComponent("merged-export")
        try FileManager.default.createDirectory(at:merged,withIntermediateDirectories:true)
        for part in 0..<3 {
            let records = (0..<350).map { ["url":"https://example.test/visit/\(part*350+$0)","title":"Visit \(part*350+$0)","time_usec":1_700_000_000_000_000 + (part*350+$0)*1_000_000] as [String:Any] }
            try writeJSON(["metadata":["schema_version":1,"data_type":"history"],"history":records],to:merged.appendingPathComponent("History-\(part).json"))
            let html = "<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><A HREF=\"https://example.test/shared\">Shared</A><A HREF=\"https://example.test/site/\(part)\">Unique \(part)</A></DL>"
            try Data(html.utf8).write(to:merged.appendingPathComponent("Bookmarks-\(part).html"))
        }
        let payload = try BrowserImportReader.read(at:merged,browser:.safari)
        try require(payload.history.count == 500 && payload.history.first?.title == "Visit 1049" && payload.history.last?.title == "Visit 550", "merged profiles retain the newest 500 visits across files")
        try require(payload.sites.count == 4, "saved sites deduplicate while merging multiple exports")
    }

    static func limits(_ folder: URL) throws {
        let path = folder.appendingPathComponent("TooManyBookmarks.json")
        let leaves = (0..<257).map { ["type":"url","url":"https://example.test/\($0)","name":"Site"] }
        try writeJSON(["version":1,"roots":["bookmark_bar":["type":"folder","children":leaves]]],to:path)
        do { _ = try BrowserImportReader.read(at:path,browser:.chrome); throw TestFailure(description:"more than 256 unique sites must not silently disappear") }
        catch let error as BrowserImportError { try require(error.localizedDescription.contains("256"),"site overflow has clear limit") }
        let huge = folder.appendingPathComponent("Huge.html")
        FileManager.default.createFile(atPath:huge.path,contents:Data())
        let handle = try FileHandle(forWritingTo:huge)
        try handle.truncate(atOffset:70*1024*1024); try handle.close()
        try expectError("oversized file rejected before loading") { _ = try BrowserImportReader.read(at:huge,browser:.chrome) }
        let recent = folder.appendingPathComponent("Recent.json")
        let history = (0..<510).map { ["url":"https://example.test/\($0)","title":"Visit \($0)","time_usec":1_700_000_000_000_000 + $0*1_000_000] as [String:Any] }
        try writeJSON(["metadata":["schema_version":1,"data_type":"history"],"history":history],to:recent)
        let payload = try BrowserImportReader.read(at:recent,browser:.safari)
        try require(payload.history.count == 500 && payload.history.first?.title == "Visit 509" && payload.history.last?.title == "Visit 10", "explicit recent-500 window retains latest visits")
        let expensive = folder.appendingPathComponent("Expensive.sqlite")
        let db = try openDatabase(expensive)
        defer { sqlite3_close(db) }
        try execute(db,"CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); INSERT INTO urls VALUES(1,'https://example.test/','One'); CREATE VIEW visits AS WITH RECURSIVE sequence(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM sequence WHERE x < 1000000) SELECT 1 AS url,13344473600000000+x AS visit_time FROM sequence;")
        try expectError("SQLite execution work is bounded for unsupported synthetic schemas") { _ = try BrowserImportReader.read(at:expensive,browser:.chrome) }
    }

    static func refreshedSourceMetadata(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let history = folder.appendingPathComponent("History")
        let initial = try openDatabase(history)
        try execute(initial, "CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://fresh-metadata.test/','Current visit'); INSERT INTO visits VALUES(1,1,13344473600000000);")
        sqlite3_close(initial)
        // A caller may already have queried URL metadata before starting an import.
        // Foundation caches these values on that URL, although the source can grow.
        let cached = try history.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let changed = try openDatabase(history)
        try execute(changed, "CREATE TABLE padding(value BLOB); INSERT INTO padding VALUES(zeroblob(16384));")
        sqlite3_close(changed)
        let bytes = try sourceBytes(folder)
        try require(bytes["History"]!.count > (cached.fileSize ?? 0), "The fixture changes the database before import begins")
        let payload = try BrowserImportReader.read(at: history, browser: .chrome)
        try require(payload.history.count == 1 && payload.history[0].url == "https://fresh-metadata.test/",
                    "The reader uses current metadata rather than falsely rejecting a stable database using cached URL size")
        try require(try sourceBytes(folder) == bytes, "Refreshing metadata leaves the current database unchanged")
    }

    static func cachedSymlinkRejection(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Bookmarks.html")
        let linked = folder.appendingPathComponent("LinkedBookmarks.html")
        let data = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><A HREF=\"https://cached-symlink.test/\">Site</A>".utf8)
        try data.write(to: source)
        try data.write(to: linked)
        _ = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: linked)
        do {
            _ = try BrowserImportReader.read(at: source, browser: .chrome)
            throw TestFailure(description: "A current symlink must not pass using cached regular-file metadata")
        } catch let error as BrowserImportError {
            try require(error == .unsupported, "Current symlinks retain the unsupported-source rejection")
        }
        try require(try Data(contentsOf: linked) == data, "Rejecting cached symlink metadata preserves the linked synthetic file")
    }

    static func permissionFailures(_ folder: URL) throws {
        try require(geteuid() != 0, "permission fixtures must run as an unprivileged user")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmarks = folder.appendingPathComponent("Bookmarks.html")
        try Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><A HREF=\"https://example.test/\">Site</A>".utf8).write(to: bookmarks)
        try withDeniedAccess(bookmarks) {
            try expectAccessRequired { _ = try BrowserImportReader.read(at: bookmarks, browser: .chrome) }
        }
        for browser in ImportBrowser.allCases where browser.isChromium || browser == .safari {
            let profile = folder.appendingPathComponent(browser.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            let history = profile.appendingPathComponent(browser.isChromium ? "History" : "History.db")
            let db = try openDatabase(history)
            if browser.isChromium {
                try execute(db, "CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://example.test/','Site'); INSERT INTO visits VALUES(1,1,13344473600000000);")
            } else {
                try execute(db, "CREATE TABLE history_items(id INTEGER PRIMARY KEY,url TEXT); CREATE TABLE history_visits(id INTEGER PRIMARY KEY,history_item INTEGER,title TEXT,visit_time REAL); INSERT INTO history_items VALUES(1,'https://example.test/'); INSERT INTO history_visits VALUES(1,1,'Site',721692800);")
            }
            sqlite3_close(db)
            let before = try sourceBytes(profile)
            try withDeniedAccess(history) {
                try expectAccessRequired { _ = try BrowserImportReader.read(at: profile, browser: browser) }
            }
            try withDeniedAccess(profile) {
                try expectAccessRequired { _ = try BrowserImportReader.read(at: profile, browser: browser) }
            }
            try require(try sourceBytes(profile) == before, "denied imports preserve all source bytes")
        }
        let walProfile = folder.appendingPathComponent("wal", isDirectory: true)
        try FileManager.default.createDirectory(at: walProfile, withIntermediateDirectories: true)
        let db = try openDatabase(walProfile.appendingPathComponent("History"))
        defer { sqlite3_close(db) }
        try execute(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://example.test/','Site'); INSERT INTO visits VALUES(1,1,13344473600000000);")
        let before = try sourceBytes(walProfile)
        try withDeniedAccess(walProfile.appendingPathComponent("History-wal")) {
            try expectAccessRequired { _ = try BrowserImportReader.read(at: walProfile, browser: .chrome) }
        }
        try require(try sourceBytes(walProfile) == before, "denied WAL reads leave the database and committed WAL unchanged")
    }

    static func malformedSQLiteURLs(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for browser in ImportBrowser.allCases where browser.isChromium || browser == .safari {
            let profile = folder.appendingPathComponent(browser.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            let path = profile.appendingPathComponent(browser.isChromium ? "History" : "History.db")
            let db = try openDatabase(path)
            defer { sqlite3_close(db) }
            if browser.isChromium {
                try execute(db, "CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY,url INTEGER,visit_time INTEGER); INSERT INTO urls VALUES(1,'https://kept.test/','Kept'),(2,'https://truncated.test/' || char(0) || 'tail','Invalid'); INSERT INTO visits VALUES(1,1,13344473600000000),(2,2,13344473601000000);")
            } else {
                try execute(db, "CREATE TABLE history_items(id INTEGER PRIMARY KEY,url TEXT); CREATE TABLE history_visits(id INTEGER PRIMARY KEY,history_item INTEGER,title TEXT,visit_time REAL); INSERT INTO history_items VALUES(1,'https://kept.test/'),(2,'https://truncated.test/' || char(0) || 'tail'); INSERT INTO history_visits VALUES(1,1,'Kept',721692800),(2,2,'Invalid',721692801);")
            }
            let oversizedURL = "https://long.test/" + String(repeating: "é", count: 4096)
            if browser.isChromium {
                try execute(db, "INSERT INTO urls VALUES(3,'\(oversizedURL)','Too long'); INSERT INTO visits VALUES(3,3,13344473602000000);")
            } else {
                try execute(db, "INSERT INTO history_items VALUES(3,'\(oversizedURL)'); INSERT INTO history_visits VALUES(3,3,'Too long',721692802);")
            }
            let before = try Data(contentsOf: path)
            let payload = try BrowserImportReader.read(at: path, browser: browser)
            try require(payload.history.map(\.url) == ["https://kept.test/"],
                        "NUL and oversized URLs must be filtered without truncating addresses or damaging valid UTF-8")
            try require(try Data(contentsOf: path) == before, "Rejecting malformed URL data leaves the source unchanged")
            let table = browser.isChromium ? "urls" : "history_items"
            try execute(db, "UPDATE \(table) SET url=CAST(X'68747470733a2f2f757466382e746573742fff' AS TEXT) WHERE id=2;")
            let invalidBytes = try Data(contentsOf: path)
            do {
                _ = try BrowserImportReader.read(at: path, browser: browser)
                throw TestFailure(description: "Invalid SQLite UTF-8 must not become an altered imported URL")
            } catch let error as BrowserImportError {
                try require(error == .malformed, "Invalid SQLite UTF-8 reports malformed source data")
            }
            try require(try Data(contentsOf: path) == invalidBytes, "Rejecting invalid UTF-8 leaves the source unchanged")
        }
    }

    static func permissionErrorMapping() throws {
        let permissions = [
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [NSUnderlyingErrorKey:
                NSError(domain: "Wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])])
        ]
        for error in permissions {
            try require(BrowserImportError.readFailure(for: error) == .accessRequired, "permission errors, including wrapped POSIX denial, preserve the access-required state")
        }
        try require(BrowserImportError.readFailure(for: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))) == .cannotRead, "missing files are not misclassified as permission denial")
        try require(BrowserImportError.readFailure(for: BrowserImportError.malformed) == .malformed, "typed format failures remain unchanged")
    }

    static func withDeniedAccess(_ url: URL, operation: () throws -> Void) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = attributes[.posixPermissions] ?? 0o600
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
        try operation()
    }

    static func expectAccessRequired(_ operation: () throws -> Void) throws {
        do { try operation(); throw TestFailure(description: "expected accessRequired") }
        catch let error as BrowserImportError { try require(error == .accessRequired, "expected accessRequired, received \(error)") }
    }

    static func expectError(_ context:String, _ body:()throws->Void) throws {
        do { try body(); throw TestFailure(description:"expected rejection: \(context)") }
        catch is BrowserImportError { }
    }
    static func openDatabase(_ path:URL) throws -> OpaquePointer {
        var db:OpaquePointer?
        try require(sqlite3_open(path.path,&db) == SQLITE_OK,"fixture database opens")
        return db!
    }
    static func execute(_ db:OpaquePointer,_ query:String) throws {
        try require(sqlite3_exec(db,query,nil,nil,nil) == SQLITE_OK,"fixture SQLite: \(String(cString:sqlite3_errmsg(db)))")
    }
    static func writeJSON(_ object:Any,to path:URL) throws {
        try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]).write(to:path)
    }
    static func sourceBytes(_ folder:URL) throws -> [String:Data] {
        var result:[String:Data] = [:]
        for item in try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil) { result[item.lastPathComponent] = try Data(contentsOf:item) }
        return result
    }
}
