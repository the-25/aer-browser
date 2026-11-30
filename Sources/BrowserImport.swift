import Darwin
import Foundation
import SQLite3

enum ImportBrowser: String, CaseIterable, Identifiable, Sendable {
    case safari, chrome, firefox, vivaldi, edge, brave, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .safari: return "Safari"
        case .chrome: return "Chrome"
        case .firefox: return "Firefox"
        case .vivaldi: return "Vivaldi"
        case .edge: return "Microsoft Edge"
        case .brave: return "Brave"
        case .other: return "Other browser"
        }
    }
    var supportsDirectImport: Bool { self != .other }
    var isChromium: Bool { [.chrome, .vivaldi, .edge, .brave].contains(self) }
}

struct ImportedVisit: Codable, Sendable {
    let title: String
    let url: String
    /// Seconds since the UNIX epoch, including sub-second precision.
    let visitedAt: Double
}
struct ImportedSite: Codable, Sendable { let title: String; let url: String }
struct BrowserImportPayload: Sendable {
    let browser: ImportBrowser
    let history: [ImportedVisit]
    let sites: [ImportedSite]
}

enum BrowserImportError: LocalizedError, Equatable {
    case unsupported, cannotRead, accessRequired, malformed, tooLarge, tooManySites, noData, sourceChanged, unzipArchive, encryptedBookmarks
    var errorDescription: String? {
        switch self {
        case .unsupported: "Choose a bookmarks HTML file or a supported browser profile."
        case .cannotRead: "The selected browser data could not be read. Export the data or choose a readable copy."
        case .accessRequired: "Allow access to this browser’s data, then try again."
        case .malformed: "The selected browser data is damaged or has an unsupported format."
        case .tooLarge: "The selected browser data exceeds the import size limit. Choose a smaller export."
        case .tooManySites: "This import contains more than 256 saved sites. Choose a smaller bookmarks export."
        case .noData: "No supported history entries or saved websites were found."
        case .sourceChanged: "The browser data changed while it was being read. Close the source browser and try again."
        case .unzipArchive: "Unzip the export, then choose the extracted folder."
        case .encryptedBookmarks: "This browser protects these bookmarks. Export them as HTML, then choose that file."
        }
    }

    static func readFailure(for error: Error) -> BrowserImportError {
        if let typed = error as? BrowserImportError { return typed }
        var current = error as NSError
        var visited = Set<ObjectIdentifier>()
        while visited.insert(ObjectIdentifier(current)).inserted {
            if current.domain == NSCocoaErrorDomain && current.code == NSFileReadNoPermissionError { return .accessRequired }
            if current.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(current.code) { return .accessRequired }
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? Error else { break }
            current = underlying as NSError
        }
        return .cannotRead
    }
}

/// Reads only explicitly chosen local sources. Source databases are never opened by SQLite:
/// a bounded copy of the database and WAL is queried from a private temporary directory.
/// This also prevents SQLite from creating or updating the source's shared-memory file.
/// Safari JSON export schema: developer.apple.com/documentation/safariservices/importing-data-exported-from-safari
/// Chromium history timestamps: base/time/time.h; visits and urls: components/history/core/browser.
enum BrowserImportReader {
    private static let textLimit = 16 * 1024 * 1024
    private static let exportFolderLimit = 64 * 1024 * 1024
    private static let databaseLimit = 256 * 1024 * 1024
    private static let walLimit = 128 * 1024 * 1024
    private static let siteLimit = 256
    private static let historyLimit = 500

    static func read(at url: URL, browser: ImportBrowser) throws -> BrowserImportPayload {
        guard url.isFileURL else { throw BrowserImportError.unsupported }
        if browser == .other {
            guard ["html", "htm"].contains(url.pathExtension.lowercased()) else { throw BrowserImportError.unsupported }
        }
        if url.pathExtension.lowercased() == "zip" { throw BrowserImportError.unzipArchive }
        do {
            let values = try freshResourceValues(url, forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw BrowserImportError.unsupported }
            if browser == .other, values.isRegularFile != true { throw BrowserImportError.unsupported }
            if browser == .firefox, values.isDirectory == true || url.lastPathComponent.lowercased() == "places.sqlite" {
                let source = values.isDirectory == true ? url.appendingPathComponent("places.sqlite") : url
                return try readFirefoxDatabase(source)
            }
            var history: [ImportedVisit] = []
            var sites: [ImportedSite] = []
            var seenSites = Set<String>()
            func mergeHistory(_ visits: [ImportedVisit]) {
                for visit in visits { insertRecent(visit, into: &history) }
            }
            func mergeSites(_ items: [ImportedSite]) throws {
                for item in items where seenSites.insert(item.url).inserted {
                    guard sites.count < siteLimit else { throw BrowserImportError.tooManySites }
                    sites.append(item)
                }
            }
            if values.isDirectory == true {
                let historyName = browser.isChromium ? "History" : "History.db"
                let historyURL = url.appendingPathComponent(historyName)
                let manager = FileManager.default
                let hasHistory = try sourceExists(at: historyURL)
                let siteNames = browser.isChromium ? ["Bookmarks", "AccountBookmarks"] : ["Bookmarks.plist"]
                let siteURLs = try siteNames.map { url.appendingPathComponent($0) }.filter { try sourceExists(at: $0) }
                let hasSites = !siteURLs.isEmpty
                if browser.isChromium {
                    for (plain, encrypted) in [("Bookmarks", ["EncryptedBookmarks2", "EncryptedBookmarks"]), ("AccountBookmarks", ["EncryptedAccountBookmarks2", "EncryptedAccountBookmarks"])] {
                        if try !sourceExists(at: url.appendingPathComponent(plain)), try encrypted.contains(where: { try sourceExists(at: url.appendingPathComponent($0)) }) {
                            throw BrowserImportError.encryptedBookmarks
                        }
                    }
                }
                if hasHistory { mergeHistory(try readHistoryDatabase(historyURL, browser: browser)) }
                for file in siteURLs { try mergeSites(readSitesFile(file, browser: browser)) }
                if !hasHistory && !hasSites && browser == .safari {
                    let files = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                    guard files.count <= 128 else { throw BrowserImportError.tooLarge }
                    let relevant = files.filter { ["html", "htm", "json"].contains($0.pathExtension.lowercased()) }
                    var declaredBytes = 0
                    for file in relevant {
                        declaredBytes += try stamp(file, limit: textLimit).size
                        guard declaredBytes <= exportFolderLimit else { throw BrowserImportError.tooLarge }
                    }
                    let budget = ReadBudget(remaining: exportFolderLimit)
                    for file in relevant.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        let ext = file.pathExtension.lowercased()
                        if ext == "json" {
                            if let visits = try readSafariExport(file, requireHistory: false, budget: budget) { mergeHistory(visits) }
                        } else { try mergeSites(readHTML(file, budget: budget)) }
                    }
                } else if !hasHistory && !hasSites { throw BrowserImportError.unsupported }
            } else {
                let name = url.lastPathComponent.lowercased()
                let ext = url.pathExtension.lowercased()
                if browser.isChromium && name.hasPrefix("encrypted") && name.contains("bookmarks") { throw BrowserImportError.encryptedBookmarks }
                if browser != .firefox,
                   name == (browser.isChromium ? "history" : "history.db") || ["sqlite", "sqlite3", "db"].contains(ext) {
                    history = try readHistoryDatabase(url, browser: browser)
                } else if ["html", "htm"].contains(ext) { sites = try readHTML(url) }
                else if browser == .safari && ext == "json" { history = try readSafariExport(url, requireHistory: true) ?? [] }
                else if browser.isChromium && (["bookmarks", "accountbookmarks"].contains(name) || ext == "json") { sites = try readChromeBookmarks(url) }
                else if browser == .safari && ext == "plist" { sites = try readSafariBookmarks(url) }
                else { throw BrowserImportError.unsupported }
            }
            var siteURLs = Set<String>()
            sites = sites.filter { siteURLs.insert($0.url).inserted }
            guard sites.count <= siteLimit else { throw BrowserImportError.tooManySites }
            var visits = Set<String>()
            history = history.sorted { $0.visitedAt > $1.visitedAt }.filter {
                visits.insert("\($0.visitedAt)|\($0.url)").inserted
            }
            history = Array(history.prefix(historyLimit))
            guard !history.isEmpty || !sites.isEmpty else { throw BrowserImportError.noData }
            return BrowserImportPayload(browser: browser, history: history, sites: sites)
        } catch let error as BrowserImportError { throw error }
        catch { throw BrowserImportError.readFailure(for: error) }
    }

    /// Unlike fileExists, a metadata failure remains an error. A protected profile or
    /// WAL must not look absent and silently turn into unsupported/empty browser data.
    private static func sourceExists(at url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// URL caches resource values. Validate current file types and capture a fresh
    /// size/date for every snapshot check, even if a caller inspected the URL first.
    private static func freshResourceValues(_ url: URL, forKeys keys: Set<URLResourceKey>) throws -> URLResourceValues {
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        return try freshURL.resourceValues(forKeys: keys)
    }

    private static func readSitesFile(_ url: URL, browser: ImportBrowser) throws -> [ImportedSite] {
        browser.isChromium ? try readChromeBookmarks(url) : try readSafariBookmarks(url)
    }

    /// Retains a bounded window while processing each file, including shuffled profile exports.
    private static func insertRecent(_ visit: ImportedVisit, into visits: inout [ImportedVisit]) {
        func precedes(_ left: ImportedVisit, _ right: ImportedVisit) -> Bool {
            left.visitedAt > right.visitedAt || (left.visitedAt == right.visitedAt && left.url < right.url)
        }
        if visits.count == historyLimit, let last = visits.last, !precedes(visit, last) { return }
        guard !visits.contains(where: { $0.url == visit.url && $0.visitedAt == visit.visitedAt }) else { return }
        var low = 0
        var high = visits.count
        while low < high {
            let middle = (low + high) / 2
            if precedes(visit, visits[middle]) { high = middle } else { low = middle + 1 }
        }
        visits.insert(visit, at: low)
        if visits.count > historyLimit { visits.removeLast() }
    }

    private static func validURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8192, !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              var parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, !host.contains(where: { $0.isWhitespace }),
              parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        return parts.url
    }

    private static func title(_ raw: String?, url: URL) -> String {
        let cleaned = (raw ?? "").unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.value != 0x2028 && $0.value != 0x2029
        }
        let result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        var bounded = ""
        var remaining = 512
        for character in result.isEmpty ? url.host ?? "Website" : result {
            let count = character.unicodeScalars.count
            guard count <= remaining else { break }
            bounded.append(character)
            remaining -= count
        }
        // Storage bounds Unicode scalars. Keep whole displayed characters when possible,
        // so decomposed accents, flag pairs and joined emoji do not end midway through a cluster.
        return bounded.isEmpty ? "Website" : bounded
    }

    private static func site(_ raw: String, title name: String?) -> ImportedSite? {
        guard let url = validURL(raw) else { return nil }
        return ImportedSite(title: title(name, url: url), url: url.absoluteString)
    }

    private static func visit(_ raw: String, title name: String?, time: Double) -> ImportedVisit? {
        guard time.isFinite, time >= 0, time <= 4_102_444_800, let url = validURL(raw) else { return nil }
        return ImportedVisit(title: title(name, url: url), url: url.absoluteString, visitedAt: time)
    }

    private final class ReadBudget {
        var remaining: Int
        init(remaining: Int) { self.remaining = remaining }
    }

    private static func checkedData(_ url: URL, limit requestedLimit: Int = textLimit, budget: ReadBudget? = nil) throws -> Data {
        let limit = min(requestedLimit, budget?.remaining ?? requestedLimit)
        let values = try freshResourceValues(url, forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BrowserImportError.unsupported }
        guard let size = values.fileSize, size <= limit else { throw BrowserImportError.tooLarge }
        // Read with an explicit upper bound even if the source grows after its size was checked.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, limit - data.count + 1)), !chunk.isEmpty {
            guard data.count + chunk.count <= limit else { throw BrowserImportError.tooLarge }
            data.append(chunk)
        }
        if let budget { budget.remaining -= data.count }
        return data
    }

    private static func copyBounded(_ source: URL, to destination: URL, limit: Int) throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw BrowserImportError.cannotRead }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var count = 0
        while let chunk = try input.read(upToCount: min(64 * 1024, limit - count + 1)), !chunk.isEmpty {
            count += chunk.count
            guard count <= limit else { throw BrowserImportError.tooLarge }
            try output.write(contentsOf: chunk)
        }
    }

    private static func json(_ url: URL, budget: ReadBudget? = nil) throws -> [String: Any] {
        let data = try checkedData(url, budget: budget)
        do {
            guard let dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw BrowserImportError.malformed }
            return dictionary
        } catch { throw BrowserImportError.malformed }
    }

    private static func readChromeBookmarks(_ url: URL) throws -> [ImportedSite] {
        let object = try json(url)
        guard isSchemaOne(object["version"]), let roots = object["roots"] as? [String: Any] else { throw BrowserImportError.malformed }
        // Chrome account storage may contain only sync metadata and no permanent folders.
        if roots.isEmpty { return [] }
        var sites: [ImportedSite] = []
        var seen = Set<String>()
        func walk(_ value: Any, depth: Int) throws {
            guard depth <= 64, let node = value as? [String: Any], let type = node["type"] as? String else { throw BrowserImportError.malformed }
            switch type {
            case "url":
                guard let raw = node["url"] as? String else { throw BrowserImportError.malformed }
                if let item = site(raw, title: node["name"] as? String), seen.insert(item.url).inserted {
                    sites.append(item)
                    guard sites.count <= siteLimit else { throw BrowserImportError.tooManySites }
                }
            case "folder":
                guard let children = node["children"] as? [Any] else { throw BrowserImportError.malformed }
                for child in children { try walk(child, depth: depth + 1) }
            default: throw BrowserImportError.malformed
            }
        }
        let knownRoots = ["bookmark_bar", "other", "synced", "mobile"]
        for key in knownRoots { if let root = roots[key] { try walk(root, depth: 0) } }
        guard knownRoots.contains(where: { roots[$0] != nil }) else { throw BrowserImportError.malformed }
        return sites
    }

    private static func readSafariBookmarks(_ url: URL) throws -> [ImportedSite] {
        let data = try checkedData(url)
        let object: Any
        do { object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) }
        catch { throw BrowserImportError.malformed }
        var sites: [ImportedSite] = []
        var seen = Set<String>()
        func walk(_ value: Any, depth: Int) throws {
            guard depth <= 64, let node = value as? [String: Any] else { throw BrowserImportError.malformed }
            let type = node["WebBookmarkType"] as? String ?? (depth == 0 && node["WebBookmarkFileVersion"] != nil ? "WebBookmarkTypeList" : "")
            if type == "WebBookmarkTypeList" {
                guard node["Children"] == nil || node["Children"] is [Any] else { throw BrowserImportError.malformed }
                let children = node["Children"] as? [Any] ?? []
                for child in children { try walk(child, depth: depth + 1) }
            } else if type == "WebBookmarkTypeLeaf" {
                guard let raw = node["URLString"] as? String else { throw BrowserImportError.malformed }
                let uri = node["URIDictionary"] as? [String: Any]
                if let item = site(raw, title: uri?["title"] as? String ?? node["Title"] as? String), seen.insert(item.url).inserted {
                    sites.append(item)
                    guard sites.count <= siteLimit else { throw BrowserImportError.tooManySites }
                }
            } else if type != "WebBookmarkTypeProxy" { throw BrowserImportError.malformed }
        }
        try walk(object, depth: 0)
        return sites
    }

    private static func readSafariExport(_ url: URL, requireHistory: Bool, budget: ReadBudget? = nil) throws -> [ImportedVisit]? {
        let object = try json(url, budget: budget)
        guard let metadata = object["metadata"] as? [String: Any], let type = metadata["data_type"] as? String else { throw BrowserImportError.malformed }
        guard type == "history" else {
            if requireHistory { throw BrowserImportError.unsupported }
            return nil
        }
        guard isSchemaOne(metadata["schema_version"]), let items = object["history"] as? [[String: Any]] else { throw BrowserImportError.malformed }
        var result: [ImportedVisit] = []
        for item in items {
            guard let raw = item["url"] as? String, let stamp = item["time_usec"] as? NSNumber,
                  CFGetTypeID(stamp) != CFBooleanGetTypeID() else { throw BrowserImportError.malformed }
            if let entry = visit(raw, title: item["title"] as? String, time: stamp.doubleValue / 1_000_000) { insertRecent(entry, into: &result) }
        }
        return result
    }

    private static func isSchemaOne(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue == 1
    }

    private static func readHTML(_ url: URL, budget: ReadBudget? = nil) throws -> [ImportedSite] {
        let data = try checkedData(url, budget: budget)
        guard let html = String(data: data, encoding: .utf8), html.range(of: "NETSCAPE-Bookmark-file-1", options: .caseInsensitive) != nil else { throw BrowserImportError.malformed }
        // Browser exports use a small, fixed HTML interchange format. Parse anchors as text,
        // never render HTML in AppKit/WebKit, so imports cannot execute scripts or fetch resources.
        let links = try NSRegularExpression(pattern: "<a\\b([^>]*)>([\\s\\S]*?)</a\\s*>", options: [.caseInsensitive])
        let starts = try NSRegularExpression(pattern: "<a\\b", options: [.caseInsensitive])
        let href = try NSRegularExpression(pattern: #"\bhref\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: [.caseInsensitive])
        let text = html as NSString
        var sites: [ImportedSite] = []
        var seen = Set<String>()
        let range = NSRange(location: 0, length: text.length)
        let matches = links.matches(in: html, range: range)
        guard matches.count == starts.numberOfMatches(in: html, range: range) else { throw BrowserImportError.malformed }
        for match in matches {
            let attributes = text.substring(with: match.range(at: 1))
            guard let attribute = href.firstMatch(in: attributes, range: NSRange(location: 0, length: (attributes as NSString).length)) else { throw BrowserImportError.malformed }
            let range = attribute.range(at: 1).location == NSNotFound ? attribute.range(at: 2) : attribute.range(at: 1)
            let raw = decodeEntities((attributes as NSString).substring(with: range))
            let name = decodeEntities(text.substring(with: match.range(at: 2)))
            if let item = site(raw, title: name), seen.insert(item.url).inserted {
                sites.append(item)
                guard sites.count <= siteLimit else { throw BrowserImportError.tooManySites }
            }
        }
        return sites
    }

    private static func decodeEntities(_ value: String) -> String {
        let expression = try! NSRegularExpression(pattern: "&(#x[0-9a-fA-F]+|#[0-9]+|amp|quot|apos|lt|gt|nbsp);", options: [.caseInsensitive])
        let input = value as NSString
        let output = NSMutableString(string: value)
        for match in expression.matches(in: value, range: NSRange(location: 0, length: input.length)).reversed() {
            let entity = input.substring(with: match.range(at: 1)).lowercased()
            let named = ["amp": "&", "quot": "\"", "apos": "'", "lt": "<", "gt": ">", "nbsp": " "]
            var replacement = named[entity]
            if entity.hasPrefix("#") {
                let hex = entity.hasPrefix("#x")
                let number = UInt32(entity.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10)
                if let number, let scalar = UnicodeScalar(number) { replacement = String(scalar) }
            }
            if let replacement { output.replaceCharacters(in: match.range, with: replacement) }
        }
        return output as String
    }

    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
        let identifier: UInt64
    }
    private static func stamp(_ url: URL, limit: Int) throws -> FileStamp {
        let values = try freshResourceValues(url, forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BrowserImportError.unsupported }
        guard let size = values.fileSize, size <= limit, let date = values.contentModificationDate else { throw BrowserImportError.tooLarge }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return FileStamp(size: size, modified: date, identifier: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    private static func readDatabase<T>(_ source: URL, _ read: (OpaquePointer) throws -> T) throws -> T {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("aer-import-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("History")
        let walSource = URL(fileURLWithPath: source.path + "-wal")
        let walCopy = URL(fileURLWithPath: copy.path + "-wal")
        var stable = false
        for _ in 0..<3 {
            let before = try stamp(source, limit: databaseLimit)
            let walBefore = try sourceExists(at: walSource) ? stamp(walSource, limit: walLimit) : nil
            try? manager.removeItem(at: copy)
            try? manager.removeItem(at: walCopy)
            try copyBounded(source, to: copy, limit: databaseLimit)
            if walBefore != nil { try copyBounded(walSource, to: walCopy, limit: walLimit) }
            let after = try stamp(source, limit: databaseLimit)
            let walAfter = try sourceExists(at: walSource) ? stamp(walSource, limit: walLimit) : nil
            if before == after && walBefore == walAfter {
                let copiedWALSize = walBefore == nil ? nil : try stamp(walCopy, limit: walLimit).size
                guard try stamp(copy, limit: databaseLimit).size == before.size,
                      copiedWALSize == walBefore?.size else { continue }
                stable = true
                break
            }
        }
        guard stable else { throw BrowserImportError.sourceChanged }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(copy.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard opened == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw BrowserImportError.malformed
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1500)
        sqlite3_limit(database, SQLITE_LIMIT_LENGTH, Int32(textLimit))
        sqlite3_limit(database, SQLITE_LIMIT_SQL_LENGTH, 4096)
        sqlite3_exec(database, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;", nil, nil, nil)
        let budget = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        budget.initialize(to: 8000)
        sqlite3_progress_handler(database, 1000, { context in
            guard let context else { return 1 }
            let remaining = context.assumingMemoryBound(to: Int.self)
            remaining.pointee -= 1
            return remaining.pointee <= 0 ? 1 : 0
        }, budget)
        defer {
            sqlite3_progress_handler(database, 0, nil, nil)
            budget.deinitialize(count: 1)
            budget.deallocate()
        }
        return try read(database)
    }

    private static func readHistoryDatabase(_ source: URL, browser: ImportBrowser) throws -> [ImportedVisit] {
        let query: String
        // Bound URL bytes rather than SQLite text characters: text substr stops
        // at an embedded NUL and would hide that invalid part before validation.
        if browser.isChromium {
            query = "SELECT substr(CAST(u.url AS BLOB),1,8193),substr(u.title,1,1024),v.visit_time FROM visits v JOIN urls u ON u.id=v.url ORDER BY v.visit_time DESC LIMIT 10000"
        } else {
            query = "SELECT substr(CAST(i.url AS BLOB),1,8193),substr(v.title,1,1024),v.visit_time FROM history_visits v JOIN history_items i ON i.id=v.history_item ORDER BY v.visit_time DESC LIMIT 10000"
        }
        return try readDatabase(source) { database in
            try historyRows(database, query: query) { time in
                browser.isChromium ? time / 1_000_000 - 11_644_473_600 : time + 978_307_200
            }
        }
    }

    private static func readFirefoxDatabase(_ source: URL) throws -> BrowserImportPayload {
        try readDatabase(source) { database in
            let history = try historyRows(database, query: """
                SELECT substr(CAST(p.url AS BLOB),1,8193),substr(p.title,1,1024),v.visit_date
                FROM moz_historyvisits v JOIN moz_places p ON p.id=v.place_id
                WHERE v.visit_type IN (1,2,3,5,6,9) ORDER BY v.visit_date DESC LIMIT 10000
                """) { $0 / 1_000_000 }
            let query = """
                SELECT substr(CAST(p.url AS BLOB),1,8193),substr(COALESCE(b.title,p.title),1,1024)
                FROM moz_bookmarks b JOIN moz_places p ON p.id=b.fk
                LEFT JOIN moz_bookmarks folder ON folder.id=b.parent
                LEFT JOIN moz_bookmarks root ON root.id=folder.parent
                WHERE b.type=1 AND COALESCE(root.guid,'')<>'tags________' ORDER BY b.id LIMIT 10000
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw BrowserImportError.malformed
            }
            defer { sqlite3_finalize(statement) }
            var sites: [ImportedSite] = []
            var seen = Set<String>()
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if sqlite3_column_bytes(statement, 0) <= 8192,
                   let address = try databaseText(statement, column: 0),
                   let entry = site(address, title: try databaseText(statement, column: 1)),
                   seen.insert(entry.url).inserted {
                    guard sites.count < siteLimit else { throw BrowserImportError.tooManySites }
                    sites.append(entry)
                }
                status = sqlite3_step(statement)
            }
            if status == SQLITE_INTERRUPT { throw BrowserImportError.tooLarge }
            guard status == SQLITE_DONE else { throw BrowserImportError.malformed }
            guard !sites.isEmpty || !history.isEmpty else { throw BrowserImportError.noData }
            return BrowserImportPayload(browser: .firefox, history: history, sites: sites)
        }
    }

    private static func historyRows(_ database: OpaquePointer, query: String,
                                    convertTime: (Double) -> Double) throws -> [ImportedVisit] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else { throw BrowserImportError.malformed }
        defer { sqlite3_finalize(statement) }
        var result: [ImportedVisit] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL,
                  [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(statement, 2)) else { throw BrowserImportError.malformed }
            // Oversized URLs are filtered before decoding because the bounded
            // byte prefix may end within an otherwise valid UTF-8 character.
            if sqlite3_column_bytes(statement, 0) <= 8192 {
                guard let raw = try databaseText(statement, column: 0) else { throw BrowserImportError.malformed }
                let name = try databaseText(statement, column: 1)
                let sourceTime = sqlite3_column_double(statement, 2)
                let time = convertTime(sourceTime)
                if let entry = visit(raw, title: name, time: time) { result.append(entry) }
            }
            if result.count == historyLimit { break }
            status = sqlite3_step(statement)
        }
        if status == SQLITE_INTERRUPT { throw BrowserImportError.tooLarge }
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw BrowserImportError.malformed }
        return result
    }

    private static func databaseText(_ statement: OpaquePointer, column: Int32) throws -> String? {
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard let value = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8) else {
            throw BrowserImportError.malformed
        }
        return value
    }
}
