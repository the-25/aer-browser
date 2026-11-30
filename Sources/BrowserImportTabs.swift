import Darwin
import Foundation

struct ImportedTab: Codable, Sendable {
    let title: String
    let url: String
    let pinned: Bool
}

enum BrowserImportTabsError: Error, Equatable, LocalizedError {
    case encryptedSession
    var errorDescription: String? {
        "This browser protects its open tabs. Import them with access to its Safe Storage key."
    }
}

/// Replays Chromium's persisted open-window session, never the closed-tab
/// restore store (Tabs_*), history or bookmarks. Only the selected navigation
/// becomes an imported tab. The caller owns any explicitly authorized decryptor.
///
/// Format references (Chromium): components/sessions/core/{session_command.cc,
/// command_storage_backend.cc, session_service_commands.cc,
/// serialized_navigation_entry.cc}, base/pickle.cc. SNSS v5 on macOS uses the
/// OSCrypt v10 Keychain provider; this reader never accesses Keychain itself.
enum BrowserImportTabsReader {
    private static let fileLimit = 64 * 1024 * 1024
    private static let totalLimit = 128 * 1024 * 1024
    private static let candidateLimit = 128
    private static let tabLimit = 2048

    static func read(profileURL: URL, browser: ImportBrowser,
                     decrypt: ((Data) throws -> Data)? = nil) throws -> [ImportedTab] {
        guard browser.isChromium, profileURL.isFileURL else { throw BrowserImportError.unsupported }
        do {
            let descriptor = open(profileURL.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard descriptor >= 0 else { throw failure(errno) }
            let profile = try Directory(descriptor)
            var directories = [profile]
            var candidates: [Candidate] = []
            for name in ["Sessions", "Sessions_Encrypted"] {
                guard let directory = try profile.childDirectory(name) else { continue }
                directories.append(directory)
                for entry in try directory.entries() {
                    guard entry.hasPrefix("Session_") else { continue }
                    let suffix = entry.dropFirst(8)
                    guard !suffix.isEmpty, suffix.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                          let timestamp = Int64(suffix), timestamp >= 0 else { continue }
                    guard candidates.count < candidateLimit else { throw BrowserImportError.tooLarge }
                    candidates.append(Candidate(directory: directory, name: entry, timestamp: timestamp,
                                                encryptedStore: name == "Sessions_Encrypted"))
                }
            }
            candidates.sort {
                if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
                if $0.encryptedStore != $1.encryptedStore { return $0.encryptedStore }
                return $0.name > $1.name
            }
            // Current Session is the pre-Chrome-85 format. Last Session and
            // Current Tabs are deliberately excluded: they can resurrect closures.
            if try profile.info("Current Session") != nil {
                candidates.append(Candidate(directory: profile, name: "Current Session", timestamp: 0, encryptedStore: false))
            }
            guard !candidates.isEmpty else { throw BrowserImportError.noData }
            var budget = totalLimit
            for candidate in candidates {
                let snapshot = try candidate.directory.snapshot(candidate.name, budget: &budget)
                do {
                    let tabs = try replay(snapshot, decrypt: decrypt)
                    for directory in directories { try directory.checkStable() }
                    return tabs
                } catch BrowserImportError.malformed {
                    // Chromium also keeps its previous completed snapshot while
                    // an initial write is unfinished. Do not accept a partial replay.
                    continue
                }
            }
            for directory in directories { try directory.checkStable() }
            throw BrowserImportError.malformed
        } catch let error as BrowserImportError { throw error }
        catch let error as BrowserImportTabsError { throw error }
        catch { throw BrowserImportError.readFailure(for: error) }
    }

    private struct Candidate {
        let directory: Directory
        let name: String
        let timestamp: Int64
        let encryptedStore: Bool
    }

    private struct Navigation { let title: String; let url: String }
    private struct Tab {
        var window = 0
        var index = 0
        var selected = 0
        var pinned = false
        var navigations: [Int: Navigation] = [:]
    }

    private static func replay(_ data: Data,
                               decrypt: ((Data) throws -> Data)?) throws -> [ImportedTab] {
        var stream = Cursor(data)
        guard try stream.take(4) == Data("SNSS".utf8) else { throw BrowserImportError.malformed }
        let version = try stream.unsigned(4)
        // Version 1 predates the completed-state marker; Chrome 85 moved it
        // into timestamped Sessions files before version 3 arrived in 2021.
        guard [1, 3, 5].contains(version) else { throw BrowserImportError.unsupported }
        if version == 5 && decrypt == nil { throw BrowserImportTabsError.encryptedSession }
        var marker = version == 1
        var tabs: [Int: Tab] = [:]
        var windowTypes: [Int: Int] = [:]
        var closedWindows = Set<Int>()
        var commandCount = 0
        func identity(_ value: Int) throws -> Int {
            guard value > 0 else { throw BrowserImportError.malformed }
            return value
        }
        while !stream.atEnd {
            commandCount += 1
            guard commandCount <= 500_000 else { throw BrowserImportError.tooLarge }
            let length = Int(try stream.unsigned(version == 5 ? 4 : 2))
            guard length > 0, length <= (version == 5 ? 131_072 : 65_535) else { throw BrowserImportError.malformed }
            let frame = try stream.take(length)
            let plaintext: Data
            if version == 5 {
                guard let decrypt else { throw BrowserImportTabsError.encryptedSession }
                plaintext = try decrypt(frame)
            } else { plaintext = frame }
            guard !plaintext.isEmpty, plaintext.count <= 65_535 else { throw BrowserImportError.malformed }
            let command = plaintext[plaintext.startIndex]
            var payload = Cursor(Data(plaintext.dropFirst()))
            func fixed(_ count: Int) throws {
                guard payload.count == count else { throw BrowserImportError.malformed }
            }
            switch command {
            case 255:
                try fixed(0)
                marker = true
            case 0:
                try fixed(8)
                let window = try identity(payload.int())
                let tab = try identity(payload.int())
                tabs[tab, default: Tab()].window = window
            case 2:
                try fixed(8)
                let tab = try identity(payload.int())
                let index = try payload.int()
                guard index >= 0 else { throw BrowserImportError.malformed }
                tabs[tab, default: Tab()].index = index
            case 6:
                // A command's Pickle contains its own uint32 payload length.
                let size = Int(try payload.unsigned(4))
                guard size == payload.remaining, size % 4 == 0 else { throw BrowserImportError.malformed }
                let tab = try identity(payload.int())
                let index = try payload.int()
                guard index >= 0 else { throw BrowserImportError.malformed }
                let url = try payload.string()
                let title = try payload.string16()
                _ = try payload.string() // encoded page state
                _ = try payload.int() // transition type; later additions are optional in Chromium
                guard tabs[tab, default: Tab()].navigations.count < 100_000 else { throw BrowserImportError.tooLarge }
                tabs[tab, default: Tab()].navigations[index] = Navigation(title: title, url: url)
            case 7:
                try fixed(8)
                let tab = try identity(payload.int())
                let index = try payload.int()
                guard index >= -1 else { throw BrowserImportError.malformed }
                tabs[tab, default: Tab()].selected = index
            case 9:
                try fixed(8)
                let window = try identity(payload.int())
                let type = try payload.int()
                guard (0...4).contains(type) else { throw BrowserImportError.malformed }
                windowTypes[window] = type
            case 12:
                try fixed(8) // native int32 tab ID, bool, three padding bytes
                let tab = try identity(payload.int())
                let value = try payload.unsigned(1)
                guard value <= 1 else { throw BrowserImportError.malformed }
                tabs[tab, default: Tab()].pinned = value == 1
            case 16, 17:
                try fixed(16) // native int32 ID, alignment padding, int64 time
                let id = try identity(payload.int())
                if command == 16 { tabs.removeValue(forKey: id) }
                else { closedWindows.insert(id); windowTypes.removeValue(forKey: id) }
            case 5, 11, 24:
                try fixed(command == 24 ? 12 : 8)
                let tab = try identity(payload.int())
                let index = try payload.int()
                guard index >= 0 else { throw BrowserImportError.malformed }
                var record = tabs[tab, default: Tab()]
                if command == 5 {
                    record.navigations = record.navigations.filter { $0.key < index }
                } else {
                    let start = command == 11 ? 0 : index
                    let count: Int
                    if command == 11 { count = index }
                    else { count = try payload.int() }
                    guard count > 0 else { throw BrowserImportError.malformed }
                    let end = start + count
                    if record.selected >= start && record.selected < end { record.selected = start - 1 }
                    else if record.selected >= end { record.selected -= count }
                    var shifted: [Int: Navigation] = [:]
                    for (position, navigation) in record.navigations where position < start || position >= end {
                        shifted[position >= end ? position - count : position] = navigation
                    }
                    record.navigations = shifted
                }
                tabs[tab] = record
            // These published metadata commands cannot open, close, move, pin or
            // select a tab navigation. Future unknown commands are unsupported.
            case 1, 8, 10, 13, 14, 15, 18, 19, 20, 21, 22, 23, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37:
                break
            default: throw BrowserImportError.unsupported
            }
            guard tabs.count <= tabLimit else { throw BrowserImportError.tooLarge }
        }
        guard marker else { throw BrowserImportError.malformed }
        let ordered = tabs.sorted { left, right in
            if left.value.window != right.value.window { return left.value.window < right.value.window }
            if left.value.index != right.value.index { return left.value.index < right.value.index }
            return left.key < right.key
        }
        var result: [ImportedTab] = []
        for (_, tab) in ordered {
            guard tab.window > 0, !closedWindows.contains(tab.window),
                  (windowTypes[tab.window] ?? 0) <= 1 else { continue }
            let indices = tab.navigations.keys.sorted()
            // Chromium picks the first persisted index >= the selected index,
            // or the last navigation if the selected index is beyond the range.
            guard let index = indices.first(where: { $0 >= tab.selected }) ?? indices.last,
                  let navigation = tab.navigations[index], let url = safeURL(navigation.url) else { continue }
            result.append(ImportedTab(title: cleanTitle(navigation.title, url: url), url: url.absoluteString, pinned: tab.pinned))
        }
        return result
    }

    private static func safeURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8192, !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              !host.contains(where: { $0.isWhitespace }), parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        return parts.url
    }

    private static func cleanTitle(_ raw: String, url: URL) -> String {
        let scalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0.value != 0x2028 && $0.value != 0x2029 }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = cleaned.isEmpty ? url.host ?? "Website" : cleaned
        var result = ""
        var remaining = 512
        for character in source {
            let count = character.unicodeScalars.count
            guard count <= remaining else { break }
            result.append(character)
            remaining -= count
        }
        return result.isEmpty ? "Website" : result
    }

    private struct Cursor {
        private let bytes: [UInt8]
        private var offset = 0
        init(_ data: Data) { bytes = Array(data) }
        var count: Int { bytes.count }
        var remaining: Int { bytes.count - offset }
        var atEnd: Bool { remaining == 0 }
        mutating func unsigned(_ count: Int) throws -> UInt32 {
            guard count >= 1, count <= 4, remaining >= count else { throw BrowserImportError.malformed }
            var value: UInt32 = 0
            for index in 0..<count { value |= UInt32(bytes[offset + index]) << (index * 8) }
            offset += count
            return value
        }
        mutating func int() throws -> Int { Int(Int32(bitPattern: try unsigned(4))) }
        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else { throw BrowserImportError.malformed }
            let result = Data(bytes[offset..<(offset + count)])
            offset += count
            return result
        }
        mutating func string() throws -> String {
            let length = try int()
            let data = try aligned(length)
            guard let value = String(data: data, encoding: .utf8) else { throw BrowserImportError.malformed }
            return value
        }
        mutating func string16() throws -> String {
            let length = try int()
            guard length >= 0, length <= 32_767 else { throw BrowserImportError.malformed }
            let data = try aligned(length * 2)
            guard let value = String(data: data, encoding: .utf16LittleEndian) else { throw BrowserImportError.malformed }
            return value
        }
        private mutating func aligned(_ count: Int) throws -> Data {
            let value = try take(count)
            _ = try take((4 - count % 4) % 4)
            return value
        }
    }

    private struct Stamp: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modified: Int64
        let modifiedNano: Int64
        let changed: Int64
        let changedNano: Int64
        let kind: mode_t
        init(_ info: stat) {
            device = UInt64(UInt32(bitPattern: info.st_dev))
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modified = Int64(info.st_mtimespec.tv_sec)
            modifiedNano = Int64(info.st_mtimespec.tv_nsec)
            changed = Int64(info.st_ctimespec.tv_sec)
            changedNano = Int64(info.st_ctimespec.tv_nsec)
            kind = info.st_mode & mode_t(S_IFMT)
        }
    }

    private final class Directory {
        let descriptor: Int32
        let original: Stamp
        init(_ descriptor: Int32) throws {
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else { let code = errno; close(descriptor); throw failure(code) }
            self.descriptor = descriptor
            original = Stamp(metadata)
            guard original.kind == mode_t(S_IFDIR) else { throw BrowserImportError.unsupported }
        }
        deinit { close(descriptor) }
        func info(_ name: String) throws -> Stamp? {
            var metadata = stat()
            guard fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw failure(errno)
            }
            return Stamp(metadata)
        }
        func childDirectory(_ name: String) throws -> Directory? {
            guard let before = try info(name) else { return nil }
            guard before.kind == mode_t(S_IFDIR) else { throw BrowserImportError.unsupported }
            let child = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard child >= 0 else { throw failure(errno) }
            let directory = try Directory(child)
            guard before == directory.original else { throw BrowserImportError.sourceChanged }
            return directory
        }
        func checkStable() throws {
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else { throw failure(errno) }
            guard Stamp(metadata) == original else { throw BrowserImportError.sourceChanged }
        }
        func entries() throws -> [String] {
            let duplicate = dup(descriptor)
            guard duplicate >= 0 else { throw failure(errno) }
            guard let stream = fdopendir(duplicate) else { let code = errno; close(duplicate); throw failure(code) }
            defer { closedir(stream) }
            var result: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw failure(errno) }
                    break
                }
                var raw = entry.pointee.d_name
                let name = withUnsafePointer(to: &raw) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                guard result.count < 4096 else { throw BrowserImportError.tooLarge }
                result.append(name)
            }
            return result
        }
        func snapshot(_ name: String, budget: inout Int) throws -> Data {
            guard let before = try info(name) else { throw BrowserImportError.sourceChanged }
            guard before.kind == mode_t(S_IFREG) else { throw BrowserImportError.unsupported }
            guard before.size >= 0, before.size <= fileLimit, before.size <= budget else { throw BrowserImportError.tooLarge }
            let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { throw failure(errno) }
            defer { close(file) }
            var metadata = stat()
            guard fstat(file, &metadata) == 0 else { throw failure(errno) }
            guard Stamp(metadata) == before else { throw BrowserImportError.sourceChanged }
            var result = Data()
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let length = Darwin.read(file, &chunk, min(chunk.count, min(fileLimit, budget) - result.count + 1))
                if length < 0 {
                    if errno == EINTR { continue }
                    throw failure(errno)
                }
                if length == 0 { break }
                guard result.count + length <= fileLimit, result.count + length <= budget else { throw BrowserImportError.tooLarge }
                result.append(contentsOf: chunk.prefix(length))
            }
            guard fstat(file, &metadata) == 0 else { throw failure(errno) }
            guard Stamp(metadata) == before, try info(name) == before,
                  Int64(result.count) == before.size else { throw BrowserImportError.sourceChanged }
            budget -= result.count
            return result
        }
    }

    private static func failure(_ code: Int32) -> BrowserImportError {
        if code == EACCES || code == EPERM { return .accessRequired }
        if code == ELOOP || code == ENOTDIR { return .unsupported }
        if code == ENOENT { return .noData }
        return .cannotRead
    }
}
