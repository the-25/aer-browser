import Foundation
import SQLite3

private struct FixtureSafeStorage: SafeStorageKeyProvider {
    var value: Data? = Data("fixture-safe-storage".utf8)
    func password(for browser: ImportBrowser) throws -> Data? {
        guard browser == .chrome else { throw TestFailure(description: "Unexpected Safe Storage browser") }
        return value
    }
}

private struct ForbiddenSafeStorage: SafeStorageKeyProvider {
    func password(for browser: ImportBrowser) throws -> Data? {
        throw TestFailure(description: "Unselected categories must not request a key")
    }
}

private final class CountingSafeStorage: SafeStorageKeyProvider {
    var requests = 0
    func password(for browser: ImportBrowser) throws -> Data? {
        requests += 1
        return Data("fixture-safe-storage".utf8)
    }
}

@main struct BrowserImportSecretsTests {
    static let passwordHex = "763130c30fce8327defc91868c994baba138795592d242d66b6732acd5da843d1c4ba6"
    static let cookie23Hex = "7631306d23b38930f9dfbce13ae34b0c3e4661e3a1cc09aac62da13d3eebe706d9deb3"
    static let cookie24Hex = "763130b8b56b362e478c369d217c0f11f99560cc9f656667f5a12e6e12e4e69074a5503b8e1e61d656b78dddca2b0a1e6077892fac64014840073ae7fcfbcf6ff44bb5"
    static let wrongHashHex = "763130a942a3f5c15fe12bee993d691c6b0b263901f03c432cbed8257ee6d2648790061f068df61c293ac9c60f80f40e1d3c8627ae8f8c80594c0fc61365aa32a430f0"

    static func main() {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-secret-fixture-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try chromiumPasswords(root.appendingPathComponent("passwords"))
            try chromiumCookies(root.appendingPathComponent("cookies"))
            try csvPasswords(root.appendingPathComponent("csv"))
            try isolationAndBounds(root.appendingPathComponent("isolation"))
            try walSnapshot(root.appendingPathComponent("wal"))
            try genericDecryptor()
            try corruptSiblingIsolation(root.appendingPathComponent("corrupt-sibling"))
            print("PASS: selected password CSV and Chromium v10 imports, cookie scope/hash/expiry, unsupported skips, key denial, bounded read-only snapshots")
        } catch { reportTestFailure(error) }
    }

    static func chromiumPasswords(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("Login Data")
        try database(path) { db in
            try loginSchema(db)
            try sql(db, "INSERT INTO logins VALUES('https://account.example.test/login','Alice',X'\(passwordHex)',0,0,'')")
            try sql(db, "INSERT INTO logins VALUES('https://other.example.test/','Bob',X'763230010203',0,0,'')")
            try sql(db, "INSERT INTO logins VALUES('https://blocked.example.test/','',X'',1,0,'')")
            try sql(db, "INSERT INTO logins VALUES('http://insecure.example.test/','unsafe',X'\(passwordHex)',0,0,'')")
            try sql(db, "INSERT INTO logins VALUES('https://federated.example.test/','federated',X'\(passwordHex)',0,0,'https://idp.example.test')")
        }
        let before = try Data(contentsOf: path)
        let preview = try BrowserImportSecretsReader.preview(profileURL: folder, browser: .chrome)
        try require(preview.passwordCount == 3 && preview.cookieCount == 0, "Preview counts saved nonfederated login candidates without decrypting")
        let report = try BrowserImportSecretsReader.read(profileURL: folder, browser: .chrome, passwords: true, cookies: false, keyProvider: FixtureSafeStorage())
        try require(report.passwords.count == 1 && report.skippedPasswords == 2, "Unsupported encryption and unaccepted origins must be counted as skipped")
        try require(report.passwords.first?.id.origin.value == "https://account.example.test" && report.passwords.first?.id.username == "Alice", "Imported identity preserves canonical origin and username")
        try require(report.passwords.first?.password == "correct, horse\nsecret", "Chromium v10 must derive PBKDF2-SHA1/1003 and decrypt AES128-CBC")
        try require(!report.notes.isEmpty, "Partial imports explain unsupported or invalid rows")
        let denied = try BrowserImportSecretsReader.read(profileURL: folder, browser: .chrome, passwords: true, cookies: false, keyProvider: FixtureSafeStorage(value: nil))
        try require(denied.passwords.isEmpty && denied.skippedPasswords == 3 && !denied.notes.isEmpty, "Unavailable Safe Storage leaves an explicit partial result")
        let empty = try BrowserImportSecretsReader.read(profileURL: folder, browser: .chrome, passwords: false, cookies: false, keyProvider: ForbiddenSafeStorage())
        try require(empty.passwords.isEmpty && empty.cookies.isEmpty, "Unselected secret categories return no secrets")
        try require(try Data(contentsOf: path) == before && !FileManager.default.fileExists(atPath: path.path + "-shm"), "Import cannot mutate the source or create source SHM")
        let unselectedCookies = folder.appendingPathComponent("Cookies")
        try FileManager.default.createSymbolicLink(at: unselectedCookies, withDestinationURL: path)
        let isolated = try BrowserImportSecretsReader.read(profileURL: folder, browser: .chrome, passwords: true, cookies: false, keyProvider: FixtureSafeStorage())
        try require(isolated.passwords.count == 1, "Unselected sibling cookie sources must not even be opened")
    }

    static func chromiumCookies(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Network"), withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("Network/Cookies")
        try database(path) { db in
            try cookieSchema(db, version: 24)
            try cookie(db, name: "session", encrypted: cookie24Hex)
            try cookie(db, name: "partitioned", encrypted: cookie24Hex, partition: "https://top.example.test")
            try cookie(db, name: "wrong-domain", encrypted: wrongHashHex)
            try cookie(db, name: "modern", encrypted: "763230010203")
            try cookie(db, name: "expired", encrypted: cookie24Hex, expires: 11_644_473_601_000_000)
            try cookie(db, name: "clear", plain: "public-value", encrypted: "")
            try cookie(db, name: "conflicting", plain: "must-not-win", encrypted: cookie24Hex)
            try sql(db, "INSERT INTO cookies VALUES('.account.example.test','invalid-secure','ordinary-value',X'','/',0,2,0,0,0,1,'',0)")
            try sql(db, "INSERT INTO cookies VALUES('.account.example.test','invalid-persistence','ordinary-value',X'','/',13960915200000000,1,1,1,0,1,'',0)")
        }
        let preview = try BrowserImportSecretsReader.preview(profileURL: folder, browser: .chrome)
        try require(preview.cookieCount == 9, "Preview exposes candidate count without requesting encryption keys")
        let report = try BrowserImportSecretsReader.read(profileURL: folder, browser: .chrome, passwords: false, cookies: true, keyProvider: FixtureSafeStorage())
        try require(report.cookies.count == 2 && report.skippedCookies == 7, "Partitioned, domain mismatch, unsupported encryption, expired, conflicting and invalid flag cookies are skipped")
        guard let item = report.cookies.first(where: { $0.name == "session" }) else { throw TestFailure(description: "Missing supported session cookie") }
        try require(item.value == "cookie-session-sentinel" && item.domain == ".account.example.test" && item.path == "/account", "Domain hash is verified and stripped while retaining cookie scope")
        try require(item.isSecure && item.isHTTPOnly && item.expiresDate != nil, "Secure, HttpOnly and expiration survive import")
        try require(item.sameSitePolicy?.rawValue == "strict", "SameSite restriction survives public cookie construction")
        let single = try BrowserImportSecretsReader.read(profileURL: path, browser: .chrome, passwords: true, cookies: false, keyProvider: ForbiddenSafeStorage())
        try require(single.passwords.isEmpty, "Selecting Cookies alone cannot discover adjacent passwords")
        let old = folder.appendingPathComponent("Cookies")
        try database(old) { db in
            try cookieSchema(db, version: 23)
            try cookie(db, name: "old", encrypted: cookie23Hex)
            try sql(db, "INSERT INTO cookies VALUES('host.account.example.test','host-only','ordinary-value',X'','/',0,0,0,0,0,1,'',0)")
            try sql(db, "INSERT INTO cookies VALUES('host.account.example.test','implicit-lax','ordinary-value',X'','/',0,0,0,0,0,-1,'',0)")
        }
        let oldReport = try BrowserImportSecretsReader.read(profileURL: old, browser: .chrome, passwords: false, cookies: true, keyProvider: FixtureSafeStorage())
        try require(oldReport.cookies.first?.value == "cookie-session-sentinel", "Schema23 cookies have no domain digest prefix")
        guard let hostOnly = oldReport.cookies.first(where: { $0.name == "host-only" }) else { throw TestFailure(description: "Missing supported host-only cookie") }
        try require(hostOnly.domain == "host.account.example.test" && !hostOnly.isSecure && !hostOnly.isHTTPOnly && hostOnly.expiresDate == nil && hostOnly.isSessionOnly && hostOnly.sameSitePolicy?.rawValue == "lax",
                    "Host-only scope, session lifetime and false security flags must remain exact")
        try require(oldReport.cookies.first(where: { $0.name == "implicit-lax" })?.sameSitePolicy?.rawValue == "lax", "Chromium's implicit Lax policy cannot become unrestricted in WebKit")
        try database(old) { db in try sql(db, "UPDATE meta SET value=999 WHERE key='version'") }
        let future = try BrowserImportSecretsReader.read(profileURL: old, browser: .chrome, passwords: false, cookies: true, keyProvider: ForbiddenSafeStorage())
        try require(future.cookies.isEmpty && future.skippedCookies == 3 && !future.notes.isEmpty, "Unknown schemas explicitly skip without decrypting")
    }

    static func csvPasswords(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let csv = folder.appendingPathComponent("Passwords.csv")
        try Data("\u{feff}Title,URL,Username,Password,Notes,OTPAuth\r\nExample,https://account.example.test/login,\"alice, work\",\"first\nsecond\"\"line\",,\r\nBad,http://unsafe.example.test,bob,no,,\r\nDuplicate,https://account.example.test,\"alice, work\",later,,\r\n".utf8).write(to: csv)
        let preview = try BrowserImportSecretsReader.preview(profileURL: csv, browser: .safari)
        try require(preview.passwordCount == 3 && preview.cookieCount == 0, "Password CSV preview counts rows without external access")
        let report = try BrowserImportSecretsReader.read(profileURL: csv, browser: .safari, passwords: true, cookies: true, keyProvider: ForbiddenSafeStorage())
        try require(report.passwords.count == 1 && report.skippedPasswords == 2 && report.cookies.isEmpty, "CSV keeps first duplicate and counts rejected origins and duplicates")
        try require(report.passwords.first?.id.username == "alice, work" && report.passwords.first?.password == "first\nsecond\"line", "BOM, quoted comma, doubled quote and embedded newline parse without changing secret bytes")
        try Data("name,url,username,password,note\nExample,https://chrome.example.test,alice,chrome-secret,\n".utf8).write(to: csv)
        let chrome = try BrowserImportSecretsReader.readPasswordCSV(at: csv)
        try require(chrome.passwords.first?.id.origin.value == "https://chrome.example.test", "Chrome standard lowercase export headers are supported")
        try Data("URL,Username,Password\nhttps://a.test,u,\"unterminated\n".utf8).write(to: csv)
        try expectError { _ = try BrowserImportSecretsReader.readPasswordCSV(at: csv) }
        try Data("URL,Username,Password\nhttps://a.test,u,secret\u{0}\n".utf8).write(to: csv)
        let nul = try BrowserImportSecretsReader.readPasswordCSV(at: csv)
        try require(nul.passwords.isEmpty && nul.skippedPasswords == 1, "NUL-bearing secrets cannot be silently truncated")
    }

    static func isolationAndBounds(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let csv = folder.appendingPathComponent("real.csv")
        try Data("URL,Username,Password\nhttps://a.test,u,secret\n".utf8).write(to: csv)
        let link = folder.appendingPathComponent("link.csv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: csv)
        try expectError { _ = try BrowserImportSecretsReader.readPasswordCSV(at: link) }
        let parentLink = folder.appendingPathComponent("linked-folder")
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: folder)
        try expectError { _ = try BrowserImportSecretsReader.readPasswordCSV(at: parentLink.appendingPathComponent("real.csv")) }
        let huge = folder.appendingPathComponent("huge.csv")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try handle.close()
        try expectError { _ = try BrowserImportSecretsReader.readPasswordCSV(at: huge) }
        let safari = try BrowserImportSecretsReader.preview(profileURL: folder, browser: .safari)
        try require(safari.passwordCount == 0 && safari.cookieCount == 0 && !safari.notes.isEmpty, "Safari direct vault and session limitations are explicit")
    }

    static func walSnapshot(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("Login Data")
        try database(path) { db in
            try sql(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
            try loginSchema(db)
            try sql(db, "INSERT INTO logins VALUES('https://wal.example.test','committed',X'\(passwordHex)',0,0,'')")
            let wal = URL(fileURLWithPath: path.path + "-wal")
            let before = try Data(contentsOf: wal)
            try sql(db, "BEGIN; INSERT INTO logins VALUES('https://uncommitted.example.test','hidden',X'\(passwordHex)',0,0,'')")
            let report = try BrowserImportSecretsReader.read(profileURL: path, browser: .chrome, passwords: true, cookies: false, keyProvider: FixtureSafeStorage())
            try require(report.passwords.count == 1 && report.passwords.first?.id.username == "committed", "Private SQLite snapshot includes committed WAL rows and excludes uncommitted rows")
            try require(try Data(contentsOf: wal) == before, "Reading cannot mutate the source WAL")
            try sql(db, "ROLLBACK")
        }
    }

    static func genericDecryptor() throws {
        let provider = CountingSafeStorage()
        let decrypt = BrowserImportSecretsReader.makeChromiumDecryptor(browser: .chrome, keyProvider: provider)
        try require(provider.requests == 0, "Creating a session decryptor must not access Keychain")
        let unsupported = try decrypt(Data("v20unsupported".utf8))
        try require(unsupported == nil && provider.requests == 0, "Unsupported encryption never requests a Safe Storage key")
        let bytes = stride(from: 0, to: passwordHex.count, by: 2).compactMap { index -> UInt8? in
            let start = passwordHex.index(passwordHex.startIndex, offsetBy: index)
            let end = passwordHex.index(start, offsetBy: 2)
            return UInt8(passwordHex[start..<end], radix: 16)
        }
        let first = try decrypt(Data(bytes))
        let second = try decrypt(Data(bytes))
        try require(first == Data("correct, horse\nsecret".utf8) && second == first && provider.requests == 1,
                    "One import decrypts multiple generic session records with a single Safe Storage lookup")
    }

    static func corruptSiblingIsolation(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: folder.appendingPathComponent("Login Data"))
        try database(folder.appendingPathComponent("Cookies")) { db in
            try cookieSchema(db, version: 24)
            try cookie(db, name: "readable", plain: "ordinary-value", encrypted: "")
        }
        let preview = try BrowserImportSecretsReader.preview(profileURL: folder, browser: .chrome)
        try require(preview.cookieCount == 1 && !preview.notes.isEmpty, "Damaged password data must not hide readable website sign-in metadata")
        let report = try BrowserImportSecretsReader.read(profileURL: folder, browser: .chrome, passwords: true, cookies: true, keyProvider: ForbiddenSafeStorage())
        try require(report.cookies.count == 1 && report.passwords.isEmpty && !report.notes.isEmpty,
                    "One damaged category must not prevent selected supported cookies from importing")
    }

    static func loginSchema(_ db: OpaquePointer) throws {
        try sql(db, "CREATE TABLE meta(key TEXT PRIMARY KEY,value INTEGER); INSERT INTO meta VALUES('version',43),('last_compatible_version',40); CREATE TABLE logins(origin_url TEXT,username_value TEXT,password_value BLOB,blacklisted_by_user INTEGER,scheme INTEGER,federation_url TEXT)")
    }
    static func cookieSchema(_ db: OpaquePointer, version: Int) throws {
        try sql(db, "CREATE TABLE meta(key TEXT PRIMARY KEY,value INTEGER); INSERT INTO meta VALUES('version',\(version)),('last_compatible_version',\(version)); CREATE TABLE cookies(host_key TEXT,name TEXT,value TEXT,encrypted_value BLOB,path TEXT,expires_utc INTEGER,is_secure INTEGER,is_httponly INTEGER,has_expires INTEGER,is_persistent INTEGER,samesite INTEGER,top_frame_site_key TEXT,has_cross_site_ancestor INTEGER)")
    }
    static func cookie(_ db: OpaquePointer, name: String, plain: String = "", encrypted: String, partition: String = "", expires: Int64 = 13_960_915_200_000_000) throws {
        try sql(db, "INSERT INTO cookies VALUES('.account.example.test','\(name)','\(plain)',X'\(encrypted)','/account',\(expires),1,1,1,1,2,'\(partition)',0)")
    }
    static func database(_ path: URL, body: (OpaquePointer) throws -> Void) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path.path, &db) == SQLITE_OK, let db else { throw TestFailure(description: "Cannot open isolated fixture database") }
        defer { sqlite3_close(db) }
        try body(db)
    }
    static func sql(_ db: OpaquePointer, _ statement: String) throws {
        try require(sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK, "Fixture SQL failed")
    }
    static func expectError(_ action: () throws -> Void) throws {
        do { try action() } catch is BrowserImportError { return }
        throw TestFailure(description: "Expected rejected secret source")
    }
}
