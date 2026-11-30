import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

struct ImportSecretsPreview: Sendable {
    var passwordCount: Int = 0
    var cookieCount: Int = 0
    var notes: [String] = []
}

struct ImportSecretsReport: @unchecked Sendable {
    var passwords: [ImportedPassword] = []
    var cookies: [HTTPCookie] = []
    var skippedPasswords: Int = 0
    var skippedCookies: Int = 0
    var notes: [String] = []
}

protocol SafeStorageKeyProvider {
    func password(for browser: ImportBrowser) throws -> Data?
}

struct KeychainSafeStorageKeyProvider: SafeStorageKeyProvider {
    /// The caller invokes this only after the user selects a secret category and
    /// starts import. Never enumerate credentials or create/modify Keychain items.
    func password(for browser: ImportBrowser) throws -> Data? {
        let account: String
        switch browser {
        case .chrome: account = "Chrome"
        case .vivaldi: account = "Vivaldi"
        case .edge: account = "Microsoft Edge"
        case .brave: account = "Brave"
        default: return nil
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: account + " Safe Storage",
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if [errSecItemNotFound, errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed].contains(status) { return nil }
        guard status == errSecSuccess else { throw PasswordStoreError.keychain(status) }
        guard let data = result as? Data, !data.isEmpty, data.count <= 4096 else { return nil }
        return data
    }
}

/// Only explicitly selected files/profile directories are read. Passwords and
/// cookie values exist in memory only; temporary SQLite copies retain the source
/// ciphertext. Safari's public password export is supported, not its private vault.
/// Chromium format references:
/// components/os_crypt/async/browser/keychain_key_provider.mm (v10 + PBKDF2)
/// components/os_crypt/async/common/encryptor.cc (AES128-CBC)
/// net/extras/sqlite/sqlite_persistent_cookie_store.cc (schema23/24 + host digest)
enum BrowserImportSecretsReader {
    private static let csvLimit = 16 * 1024 * 1024
    private static let databaseLimit = 256 * 1024 * 1024
    private static let walLimit = 128 * 1024 * 1024
    private static let rowLimit = 50_000
    private static let safariNote = "Export saved passwords from Safari or the Passwords app as a CSV file. Safari website login sessions cannot be imported directly."

    static func preview(profileURL: URL, browser: ImportBrowser) throws -> ImportSecretsPreview {
        try mappedErrors {
            if profileURL.pathExtension.lowercased() == "csv" {
                let csv = try passwordCSV(profileURL)
                return ImportSecretsPreview(passwordCount: csv.rows.count)
            }
            let sources = try selectedSources(profileURL, browser: browser)
            guard browser.isChromium else { return ImportSecretsPreview(notes: [safariNote]) }
            var preview = ImportSecretsPreview()
            for url in sources.passwords {
                do {
                        try withDatabase(url) { db in
                            preview.passwordCount += try passwordCandidateCount(db)
                            if try !supportedLoginSchema(db) { preview.notes.append("This saved password database has an unsupported schema. Export passwords as CSV instead.") }
                        }
                    } catch {
                        if BrowserImportError.readFailure(for: error) == .accessRequired { throw error }
                        preview.notes.append("Saved passwords could not be inspected from one database. Choose a readable password CSV export instead.")
                    }
                }
                for url in sources.cookies {
                    do {
                        try withDatabase(url) { db in
                            preview.cookieCount += try count(db, table: "cookies")
                            if try !supportedCookieSchema(db) { preview.notes.append("This website login database has an unsupported schema; its cookies will be skipped.") }
                        }
                    } catch {
                        if BrowserImportError.readFailure(for: error) == .accessRequired { throw error }
                        preview.notes.append("Website sign-ins could not be inspected from one database.")
                    }
                }
                preview.notes = unique(preview.notes)
                return preview
            }
        }
    
        static func read(profileURL: URL, browser: ImportBrowser, passwords: Bool, cookies: Bool,
                         keyProvider: any SafeStorageKeyProvider = KeychainSafeStorageKeyProvider()) throws -> ImportSecretsReport {
            guard passwords || cookies else { return ImportSecretsReport() }
            return try mappedErrors {
                if profileURL.pathExtension.lowercased() == "csv" {
                    return passwords ? try readPasswordCSV(at: profileURL) : ImportSecretsReport()
                }
                let sources = try selectedSources(profileURL, browser: browser, passwords: passwords, cookies: cookies)
                guard browser.isChromium else { return ImportSecretsReport(notes: [safariNote]) }
                let decryptor = ChromiumDecryptor(browser: browser, provider: keyProvider)
                var report = ImportSecretsReport()
                var passwordIDs = Set<SavedPasswordID>()
                var cookieIDs = Set<String>()
                var reasons = [String: Int]()
                var unreadableStores = [String]()
                if passwords {
                    for url in sources.passwords {
                        var candidateCount = 0
                        let beforeImported = report.passwords.count
                        let beforeSkipped = report.skippedPasswords
                        do {
                        try withDatabase(url) { db in
                            let candidates = try passwordCandidateCount(db)
                            candidateCount = candidates
                            guard try supportedLoginSchema(db) else {
                                report.skippedPasswords += candidates
                                add("saved passwords with an unsupported database schema", candidates, to: &reasons)
                                return
                            }
                            try rows(db, "SELECT origin_url,username_value,password_value FROM logins WHERE blacklisted_by_user=0 AND scheme=0 AND (federation_url='' OR federation_url IS NULL)") { row in
                                func skip(_ reason: String) {
                                    report.skippedPasswords += 1
                                    add("saved passwords: " + reason, 1, to: &reasons)
                                }
                                guard let raw = text(row, 0, limit: 8192), safeText(raw),
                                      let url = URL(string: raw), let origin = PasswordOrigin(url: url),
                                      let username = text(row, 1, limit: 1024), !username.contains("\0") else {
                                    skip("invalid or unsupported identity"); return
                                }
                                let id = SavedPasswordID(origin: origin, username: username)
                                guard !passwordIDs.contains(id) else { skip("duplicate account"); return }
                                guard let encrypted = blob(row, 2, limit: 16_416), encrypted.starts(with: Data("v10".utf8)) else {
                                    skip("unsupported encryption"); return
                                }
                                guard let data = decryptor.decrypt(encrypted), data.count <= 16_384,
                                      let password = String(data: data, encoding: .utf8), !password.isEmpty, !password.contains("\0") else {
                                    skip("Safe Storage access denied or decryption failed"); return
                                }
                                passwordIDs.insert(id)
                                report.passwords.append(ImportedPassword(id: id, password: password))
                            }
                        }
                    } catch {
                        if BrowserImportError.readFailure(for: error) == .accessRequired { throw error }
                        let remaining = max(0, candidateCount - (report.passwords.count - beforeImported) - (report.skippedPasswords - beforeSkipped))
                        report.skippedPasswords += remaining
                        if remaining > 0 { add("saved passwords from an unreadable database", remaining, to: &reasons) }
                        unreadableStores.append("One saved password database could not be read. Other selected data was processed.")
                    }
                }
            }
            if cookies {
                for url in sources.cookies {
                    var candidateCount = 0
                    let beforeImported = report.cookies.count
                    let beforeSkipped = report.skippedCookies
                    do {
                        try withDatabase(url) { db in
                            let candidates = try count(db, table: "cookies")
                            candidateCount = candidates
                            guard try supportedCookieSchema(db), let version = try schemaVersion(db) else {
                                report.skippedCookies += candidates
                                add("cookies with an unsupported database schema", candidates, to: &reasons)
                                return
                            }
                            try rows(db, "SELECT host_key,name,value,encrypted_value,path,expires_utc,is_secure,is_httponly,has_expires,is_persistent,samesite,top_frame_site_key,has_cross_site_ancestor FROM cookies") { row in
                                func skip(_ reason: String) {
                                    report.skippedCookies += 1
                                    add("cookies: " + reason, 1, to: &reasons)
                                }
                                guard let partition = text(row, 11, limit: 8192), partition.isEmpty,
                                      boolean(row, 12) == false else { skip("partitioned or unsupported partition metadata"); return }
                                guard let domain = text(row, 0, limit: 254),
                                      let name = text(row, 1, limit: 4096),
                                      let plain = text(row, 2, limit: 4096),
                                      let encrypted = blob(row, 3, limit: 4192),
                                      let path = text(row, 4, limit: 4096) else { skip("invalid cookie fields"); return }
                                guard encrypted.isEmpty || plain.isEmpty else { skip("conflicting plaintext and encrypted values"); return }
                                let value: String
                                if encrypted.isEmpty { value = plain }
                                else {
                                    guard encrypted.starts(with: Data("v10".utf8)) else { skip("unsupported encryption"); return }
                                    guard var data = decryptor.decrypt(encrypted) else { skip("Safe Storage access denied or decryption failed"); return }
                                    if version == 24 {
                                        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
                                        let domainData = Data(domain.utf8)
                                        _ = domainData.withUnsafeBytes { CC_SHA256($0.baseAddress, CC_LONG($0.count), &digest) }
                                        guard data.count >= digest.count, data.prefix(digest.count).elementsEqual(digest) else { skip("domain integrity check failed"); return }
                                        data.removeFirst(digest.count)
                                    }
                                    guard let decoded = String(data: data, encoding: .utf8) else { skip("invalid cookie value"); return }
                                    value = decoded
                                }
                                guard let secure = boolean(row, 6), let httpOnly = boolean(row, 7),
                                      let hasExpires = boolean(row, 8), let persistent = boolean(row, 9),
                                      hasExpires == persistent,
                                      sqlite3_column_type(row, 5) == SQLITE_INTEGER,
                                      sqlite3_column_type(row, 10) == SQLITE_INTEGER else {
                                    skip("invalid security or persistence flags"); return
                                }
                                let expires: Date?
                                if hasExpires {
                                    let seconds = Double(sqlite3_column_int64(row, 5)) / 1_000_000 - 11_644_473_600
                                    guard seconds.isFinite, seconds > Date().timeIntervalSince1970, seconds <= 253_402_300_799 else { skip("expired or invalid expiration"); return }
                                    expires = Date(timeIntervalSince1970: seconds)
                                } else { expires = nil }
                                let sameSite = sqlite3_column_int(row, 10)
                                guard let item = makeCookie(domain: domain, name: name, value: value, path: path,
                                                            secure: secure, httpOnly: httpOnly, expires: expires, sameSite: sameSite) else {
                                    skip("invalid scope or unsupported cookie attributes"); return
                                }
                                let id = "\(domain)\n\(path)\n\(name)"
                                guard cookieIDs.insert(id).inserted else { skip("duplicate cookie"); return }
                                report.cookies.append(item)
                            }
                        }
                    } catch {
                        if BrowserImportError.readFailure(for: error) == .accessRequired { throw error }
                        let remaining = max(0, candidateCount - (report.cookies.count - beforeImported) - (report.skippedCookies - beforeSkipped))
                        report.skippedCookies += remaining
                        if remaining > 0 { add("cookies from an unreadable database", remaining, to: &reasons) }
                        unreadableStores.append("One website sign-in database could not be read. Other selected data was processed.")
                    }
                }
            }
            report.notes = reasons.keys.sorted().map { "Skipped \(reasons[$0] ?? 0) \($0)." } + unique(unreadableStores)
            return report
        }
    }

    static func readPasswordCSV(at url: URL) throws -> ImportSecretsReport {
        try mappedErrors {
            let csv = try passwordCSV(url)
            var result = ImportSecretsReport()
            var seen = Set<SavedPasswordID>()
            for row in csv.rows {
                guard row.count == csv.columns.count,
                      let originURL = URL(string: row[csv.url]), safeText(row[csv.url]),
                      let origin = PasswordOrigin(url: originURL),
                      row[csv.username].utf8.count <= 1024, !row[csv.username].contains("\0"),
                      !row[csv.password].isEmpty, row[csv.password].utf8.count <= 16_384, !row[csv.password].contains("\0") else {
                    result.skippedPasswords += 1; continue
                }
                let id = SavedPasswordID(origin: origin, username: row[csv.username])
                guard seen.insert(id).inserted else { result.skippedPasswords += 1; continue }
                result.passwords.append(ImportedPassword(id: id, password: row[csv.password]))
            }
            if result.skippedPasswords > 0 { result.notes = ["Skipped \(result.skippedPasswords) saved passwords with unsupported origins, invalid values or duplicate accounts."] }
            return result
        }
    }

    /// Generic v10 macOS OSCrypt decryption, also used for encrypted SNSS records.
    /// Cookie schema24 host digest removal belongs to the cookie reader only.
    static func decryptChromiumValue(_ encrypted: Data, browser: ImportBrowser,
                                     keyProvider: any SafeStorageKeyProvider = KeychainSafeStorageKeyProvider()) throws -> Data? {
        ChromiumDecryptor(browser: browser, provider: keyProvider).decrypt(encrypted)
    }

    /// The closure retains one import's derived key, and releases it with that
    /// import. Creating it does not query Keychain; the first v10 record does.
    static func makeChromiumDecryptor(browser: ImportBrowser,
                                      keyProvider: any SafeStorageKeyProvider = KeychainSafeStorageKeyProvider()) -> (Data) throws -> Data? {
        let decryptor = ChromiumDecryptor(browser: browser, provider: keyProvider)
        return { decryptor.decrypt($0) }
    }

    private final class ChromiumDecryptor {
        let browser: ImportBrowser
        let provider: any SafeStorageKeyProvider
        var loaded = false
        var key: Data?
        init(browser: ImportBrowser, provider: any SafeStorageKeyProvider) { self.browser = browser; self.provider = provider }

        func decrypt(_ encrypted: Data) -> Data? {
            guard browser.isChromium, encrypted.count > 3, encrypted.count <= 16 * 1024 * 1024,
                  encrypted.starts(with: Data("v10".utf8)), (encrypted.count - 3) % 16 == 0 else { return nil }
            if !loaded {
                loaded = true
                if let password = try? provider.password(for: browser), !password.isEmpty, password.count <= 4096 {
                    var derived = [UInt8](repeating: 0, count: 16)
                    let salt = Array("saltysalt".utf8)
                    let status = password.withUnsafeBytes { input in
                        salt.withUnsafeBufferPointer { saltBytes in
                            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), input.bindMemory(to: Int8.self).baseAddress,
                                                input.count, saltBytes.baseAddress, saltBytes.count,
                                                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &derived, 16)
                        }
                    }
                    if status == kCCSuccess { key = Data(derived) }
                }
            }
            guard let key else { return nil }
            let ciphertext = Data(encrypted.dropFirst(3))
            let iv = [UInt8](repeating: 0x20, count: 16)
            var output = [UInt8](repeating: 0, count: ciphertext.count + 16)
            let capacity = output.count
            var written = 0
            let status = key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    ciphertext.withUnsafeBytes { input in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, keyBytes.count, ivBytes.baseAddress, input.baseAddress, input.count,
                                &output, capacity, &written)
                    }
                }
            }
            guard status == kCCSuccess else { return nil }
            return Data(output.prefix(written))
        }
    }

    private static func makeCookie(domain: String, name: String, value: String, path: String,
                                   secure: Bool, httpOnly: Bool, expires: Date?, sameSite: Int32) -> HTTPCookie? {
        let host = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        guard !host.isEmpty, !host.hasPrefix("."), domain.utf8.count <= 254,
              let url = URL(string: "https://" + host), let origin = PasswordOrigin(url: url),
              origin.value == "https://" + host.lowercased(),
              !name.isEmpty, name.utf8.count + value.utf8.count <= 4096,
              name.utf8.allSatisfy({ (0x21...0x7e).contains($0) && !Array("()<>@,;:\\\"/[]?={}".utf8).contains($0) }),
              value.utf8.allSatisfy({ (0x21...0x7e).contains($0) && ![UInt8(0x22), 0x2c, 0x3b, 0x5c].contains($0) }),
              path.hasPrefix("/"), safeText(path), !path.contains(";"), path.utf8.count <= 4096,
              [-1, 0, 1, 2].contains(sameSite) else { return nil }
        if name.hasPrefix("__Secure-"), !secure { return nil }
        if name.hasPrefix("__Host-"), !secure || domain.hasPrefix(".") || path != "/" { return nil }
        if sameSite == 0, !secure { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .domain: domain, .path: path, .name: name, .value: value,
            .originURL: url, .version: "0"
        ]
        // NSHTTPCookieSecure treats the presence of any value as true.
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        // Foundation treats even a FALSE discard string as a session-only cookie
        // and removes its expiration. Omit the key for persistent cookies.
        if expires == nil { properties[.discard] = "TRUE" }
        if let expires { properties[.expires] = expires }
        // Chromium's unspecified SameSite uses Lax by default. Foundation's nil
        // policy becomes unrestricted in WebKit, so retain the safer Lax policy.
        if sameSite == -1 || sameSite == 1 { properties[.sameSitePolicy] = "lax" }
        if sameSite == 2 { properties[.sameSitePolicy] = "strict" }
        guard let cookie = HTTPCookie(properties: properties), cookie.domain == domain.lowercased(),
              cookie.path == path, cookie.name == name, cookie.value == value,
              cookie.isSecure == secure, cookie.isHTTPOnly == httpOnly,
              cookie.isSessionOnly == (expires == nil) else { return nil }
        if let expires {
            guard let retained = cookie.expiresDate, retained <= expires else { return nil }
        } else if cookie.expiresDate != nil { return nil }
        if sameSite == -1 || sameSite == 1, cookie.sameSitePolicy?.rawValue != "lax" { return nil }
        if sameSite == 2, cookie.sameSitePolicy?.rawValue != "strict" { return nil }
        return cookie
    }

    private struct SourceFiles { var passwords: [URL] = []; var cookies: [URL] = [] }
    private static func selectedSources(_ url: URL, browser: ImportBrowser, passwords: Bool = true, cookies: Bool = true) throws -> SourceFiles {
        guard url.isFileURL else { throw BrowserImportError.unsupported }
        let descriptor = try secureOpen(url)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard browser.isChromium else { return SourceFiles() }
            var result = SourceFiles()
            if passwords {
                for name in ["Login Data", "Login Data For Account"] {
                    let item = url.appendingPathComponent(name)
                    if try sourceExists(item) { result.passwords.append(item) }
                }
            }
            if cookies {
                let network = url.appendingPathComponent("Network/Cookies")
                let legacy = url.appendingPathComponent("Cookies")
                if try sourceExists(network) { result.cookies.append(network) }
                else if try sourceExists(legacy) { result.cookies.append(legacy) }
            }
            return result
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw BrowserImportError.unsupported }
        switch url.lastPathComponent {
        case "Login Data", "Login Data For Account": return SourceFiles(passwords: [url])
        case "Cookies": return SourceFiles(cookies: [url])
        default: return SourceFiles()
        }
    }

    private static func supportedLoginSchema(_ db: OpaquePointer) throws -> Bool {
        guard let version = try schemaVersion(db), (20...43).contains(version),
              let compatible = try metadata(db, key: "last_compatible_version"), compatible <= 43,
              try columns(db, table: "logins").isSuperset(of: ["origin_url", "username_value", "password_value", "blacklisted_by_user", "scheme", "federation_url"]) else { return false }
        return true
    }
    private static func supportedCookieSchema(_ db: OpaquePointer) throws -> Bool {
        guard let version = try schemaVersion(db), [23, 24].contains(version),
              let compatible = try metadata(db, key: "last_compatible_version"), compatible <= 24,
              try columns(db, table: "cookies").isSuperset(of: ["host_key", "name", "value", "encrypted_value", "path", "expires_utc", "is_secure", "is_httponly", "has_expires", "is_persistent", "samesite", "top_frame_site_key", "has_cross_site_ancestor"]) else { return false }
        return true
    }
    private static func passwordCandidateCount(_ db: OpaquePointer) throws -> Int {
        let available = try columns(db, table: "logins")
        if available.isSuperset(of: ["blacklisted_by_user", "scheme", "federation_url"]) {
            return try scalar(db, "SELECT COUNT(*) FROM logins WHERE blacklisted_by_user=0 AND scheme=0 AND (federation_url='' OR federation_url IS NULL)")
        }
        return try count(db, table: "logins")
    }
    private static func schemaVersion(_ db: OpaquePointer) throws -> Int? { try metadata(db, key: "version") }
    private static func metadata(_ db: OpaquePointer, key: String) throws -> Int? {
        guard try tableExists(db, "meta") else { return nil }
        var value: Int?
        try rows(db, "SELECT value FROM meta WHERE key='\(key)'") { row in
            if sqlite3_column_type(row, 0) == SQLITE_INTEGER { value = Int(sqlite3_column_int64(row, 0)) }
            else if let raw = text(row, 0, limit: 20), let parsed = Int(raw) { value = parsed }
        }
        return value
    }
    private static func tableExists(_ db: OpaquePointer, _ table: String) throws -> Bool {
        var exists = false
        try rows(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='\(table)'") { _ in exists = true }
        return exists
    }
    private static func columns(_ db: OpaquePointer, table: String) throws -> Set<String> {
        guard try tableExists(db, table) else { throw BrowserImportError.malformed }
        var result = Set<String>()
        try rows(db, "PRAGMA table_info(\(table))") { row in if let name = text(row, 1, limit: 128) { result.insert(name) } }
        return result
    }
    private static func count(_ db: OpaquePointer, table: String) throws -> Int {
        guard try tableExists(db, table) else { throw BrowserImportError.malformed }
        return try scalar(db, "SELECT COUNT(*) FROM \(table)")
    }
    private static func scalar(_ db: OpaquePointer, _ sql: String) throws -> Int {
        var value: Int64 = 0
        try rows(db, sql) { row in value = sqlite3_column_int64(row, 0) }
        guard value >= 0, value <= rowLimit else { throw BrowserImportError.tooLarge }
        return Int(value)
    }
    private static func rows(_ db: OpaquePointer, _ sql: String, body: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw BrowserImportError.malformed }
        defer { sqlite3_finalize(statement) }
        var count = 0
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw BrowserImportError.malformed }
            count += 1
            guard count <= rowLimit else { throw BrowserImportError.tooLarge }
            try body(statement)
        }
    }
    private static func text(_ row: OpaquePointer, _ index: Int32, limit: Int) -> String? {
        guard sqlite3_column_type(row, index) == SQLITE_TEXT else { return nil }
        let length = Int(sqlite3_column_bytes(row, index))
        guard length >= 0, length <= limit else { return nil }
        if length == 0 { return "" }
        guard let pointer = sqlite3_column_text(row, index) else { return nil }
        return String(data: Data(bytes: pointer, count: length), encoding: .utf8)
    }
    private static func blob(_ row: OpaquePointer, _ index: Int32, limit: Int) -> Data? {
        let type = sqlite3_column_type(row, index)
        guard type == SQLITE_BLOB || (type == SQLITE_TEXT && sqlite3_column_bytes(row, index) == 0) else { return nil }
        let length = Int(sqlite3_column_bytes(row, index))
        guard length >= 0, length <= limit else { return nil }
        if length == 0 { return Data() }
        guard let pointer = sqlite3_column_blob(row, index) else { return nil }
        return Data(bytes: pointer, count: length)
    }
    private static func boolean(_ row: OpaquePointer, _ index: Int32) -> Bool? {
        guard sqlite3_column_type(row, index) == SQLITE_INTEGER else { return nil }
        switch sqlite3_column_int64(row, index) { case 0: return false; case 1: return true; default: return nil }
    }

    private struct CSV {
        let columns: [String]
        let rows: [[String]]
        let url: Int
        let username: Int
        let password: Int
    }
    private static func passwordCSV(_ url: URL) throws -> CSV {
        let bytes = Array(try boundedData(url, limit: csvLimit))
        guard String(bytes: bytes, encoding: .utf8) != nil else { throw BrowserImportError.malformed }
        var records = [[String]](), record = [String](), field = [UInt8]()
        var state = 0 // 0 field start, 1 unquoted, 2 quoted, 3 closing quote
        var index = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        func endField() throws {
            guard let text = String(bytes: field, encoding: .utf8) else { throw BrowserImportError.malformed }
            record.append(text); field.removeAll(keepingCapacity: true); state = 0
            guard record.count <= 64 else { throw BrowserImportError.tooLarge }
        }
        func endRecord() throws {
            try endField()
            if record.count != 1 || !record[0].isEmpty { records.append(record) }
            record.removeAll(keepingCapacity: true)
            guard records.count <= rowLimit + 1 else { throw BrowserImportError.tooLarge }
        }
        while index < bytes.count {
            let byte = bytes[index]
            if state == 2 {
                if byte == 0x22 { state = 3 } else { field.append(byte) }
            } else if state == 3, byte == 0x22 { field.append(byte); state = 2 }
            else if byte == 0x2c { try endField() }
            else if byte == 0x0d || byte == 0x0a {
                try endRecord()
                if byte == 0x0d, index + 1 < bytes.count, bytes[index + 1] == 0x0a { index += 1 }
            } else if state == 0, byte == 0x22 { state = 2 }
            else {
                guard state != 3, byte != 0x22 else { throw BrowserImportError.malformed }
                field.append(byte); state = 1
            }
            guard field.count <= 65_536 else { throw BrowserImportError.tooLarge }
            index += 1
        }
        guard state != 2 else { throw BrowserImportError.malformed }
        if !field.isEmpty || !record.isEmpty || state != 0 { try endRecord() }
        guard let header = records.first else { throw BrowserImportError.malformed }
        let columns = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard Set(columns).count == columns.count, let origin = columns.firstIndex(of: "url"),
              let username = columns.firstIndex(of: "username"), let password = columns.firstIndex(of: "password") else { throw BrowserImportError.malformed }
        return CSV(columns: columns, rows: Array(records.dropFirst()), url: origin, username: username, password: password)
    }

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        let changeSeconds: Int
        let changeNanos: Int
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec; changeNanos = info.st_ctimespec.tv_nsec
        }
    }
    /// Walk each path component using O_NOFOLLOW. Only macOS's fixed /var and
    /// /tmp system aliases are canonicalized; user-controlled symlinks fail closed.
    private static func secureOpen(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else { throw BrowserImportError.unsupported }
        var path = url.standardizedFileURL.path
        if path == "/var" || path.hasPrefix("/var/") { path = "/private" + path }
        if path == "/tmp" || path.hasPrefix("/tmp/") { path = "/private" + path }
        let parts = path.split(separator: "/").map(String.init)
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        for (index, part) in parts.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (index < parts.count - 1 ? O_DIRECTORY : 0)
            let next = part.withCString { openat(descriptor, $0, flags) }
            close(descriptor)
            guard next >= 0 else { throw posixError() }
            descriptor = next
        }
        return descriptor
    }
    private static func sourceExists(_ url: URL) throws -> Bool {
        do { let descriptor = try secureOpen(url); close(descriptor); return true }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return false }
    }
    private static func fileStamp(_ url: URL, limit: Int) throws -> FileStamp {
        let descriptor = try secureOpen(url)
        defer { close(descriptor) }
        return try checkedStamp(descriptor, limit: limit)
    }
    private static func checkedStamp(_ descriptor: Int32, limit: Int) throws -> FileStamp {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw BrowserImportError.unsupported }
        guard info.st_size >= 0, info.st_size <= limit else { throw BrowserImportError.tooLarge }
        return FileStamp(info)
    }
    private static func boundedData(_ url: URL, limit: Int) throws -> Data {
        let descriptor = try secureOpen(url)
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        let before = try checkedStamp(descriptor, limit: limit)
        var data = Data()
        while let chunk = try input.read(upToCount: min(65_536, limit - data.count + 1)), !chunk.isEmpty {
            guard data.count + chunk.count <= limit else { throw BrowserImportError.tooLarge }
            data.append(chunk)
        }
        guard before == (try checkedStamp(descriptor, limit: limit)), before == (try fileStamp(url, limit: limit)), data.count == before.size else { throw BrowserImportError.sourceChanged }
        return data
    }
    private static func copyFile(_ source: URL, to destination: URL, limit: Int) throws {
        let descriptor = try secureOpen(source)
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        let before = try checkedStamp(descriptor, limit: limit)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw BrowserImportError.cannotRead }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var count = 0
        while let chunk = try input.read(upToCount: min(65_536, limit - count + 1)), !chunk.isEmpty {
            count += chunk.count
            guard count <= limit else { throw BrowserImportError.tooLarge }
            try output.write(contentsOf: chunk)
        }
        guard count == before.size, before == (try checkedStamp(descriptor, limit: limit)) else { throw BrowserImportError.sourceChanged }
    }
    private static func withDatabase<T>(_ source: URL, body: (OpaquePointer) throws -> T) throws -> T {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("aer-secret-snapshot-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("Source")
        let walSource = URL(fileURLWithPath: source.path + "-wal")
        let walCopy = URL(fileURLWithPath: copy.path + "-wal")
        let before = try fileStamp(source, limit: databaseLimit)
        let walBefore = try sourceExists(walSource) ? fileStamp(walSource, limit: walLimit) : nil
        try copyFile(source, to: copy, limit: databaseLimit)
        if walBefore != nil { try copyFile(walSource, to: walCopy, limit: walLimit) }
        let walAfter = try sourceExists(walSource) ? fileStamp(walSource, limit: walLimit) : nil
        guard before == (try fileStamp(source, limit: databaseLimit)), walBefore == walAfter else { throw BrowserImportError.sourceChanged }
        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw BrowserImportError.malformed
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 65_536)
        sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 4096)
        guard sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else { throw BrowserImportError.malformed }
        let budget = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        budget.initialize(to: 8000)
        sqlite3_progress_handler(db, 1000, { pointer in
            guard let pointer else { return 1 }
            let remaining = pointer.assumingMemoryBound(to: Int.self)
            remaining.pointee -= 1
            return remaining.pointee > 0 ? 0 : 1
        }, budget)
        defer { sqlite3_progress_handler(db, 0, nil, nil); budget.deinitialize(count: 1); budget.deallocate() }
        return try body(db)
    }
    private static func safeText(_ value: String) -> Bool {
        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    private static func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private static func mappedErrors<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch { throw BrowserImportError.readFailure(for: error) }
    }
    private static func add(_ reason: String, _ count: Int, to reasons: inout [String: Int]) { if count > 0 { reasons[reason, default: 0] += count } }
    private static func unique(_ items: [String]) -> [String] { var seen = Set<String>(); return items.filter { seen.insert($0).inserted } }
}
