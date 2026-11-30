import Darwin
import Foundation

@main struct BrowserImportTabsTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    static func run() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("aer-import-tabs-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let cases: [(String, (URL) throws -> Void)] = [
            ("normal and pinned tabs, selected navigation, closures and visual order", openTabs),
            ("newest numeric timestamp, separate closed-tab store", newestSession),
            ("completed initial-state marker and truncated-file fallback", completedSessions),
            ("empty latest session does not resurrect old tabs", emptySession),
            ("legacy Current Session", legacySession),
            ("version 1 timestamped sessions", legacyTimestampedSession),
            ("no closed-session or bookmarks fallback", noStaleFallback),
            ("unsafe URLs and selected unsafe navigation", unsafeURLs),
            ("navigation pruning and sparse selected indices", pruning),
            ("encrypted v5 requires explicit decryptor", encryptedRequiresAccess),
            ("v5 encrypted command framing and replay", encryptedCommands),
            ("source bytes, metadata and directory remain unchanged", unchangedSource),
            ("symlink and unsupported-file rejection", unsafeFiles),
            ("bounded session size", boundedFile),
            ("unsupported browser", unsupportedBrowser)
        ]
        var failures: [String] = []
        for (name, test) in cases {
            let profile = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: profile, withIntermediateDirectories: true)
            do { try test(profile) }
            catch { failures.append("\(name): \(error)") }
        }
        try require(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS: Chromium open/pinned tabs, SNSS replay, complete snapshots, encrypted framing, bounds and source safety")
    }

    static func openTabs(_ profile: URL) throws {
        var commands = window(20) + window(10)
        commands += tab(20, 201, 0, "https://second.test/", "Second window", true)
        commands += tab(10, 102, 5, "https://normal.test/", "Обычная 🐦", false)
        commands += tab(10, 101, 1, "https://old.test/", "Old", true)
        commands += [navigation(101, 1, "https://forward.test/", "Forward"), selected(101, 0)]
        commands += tab(10, 103, 6, "https://closed.test/", "Closed", false) + [closed(16, 103)]
        commands += window(30) + tab(30, 301, 0, "https://closed-window.test/", "Closed window", false) + [closed(17, 30)]
        commands += window(40, type: 3) + tab(40, 401, 0, "https://devtools.test/", "Developer tools", false)
        // A later pin update must win, and equal URLs in distinct tabs must survive.
        commands += [pinned(102, true), pinned(102, false)]
        commands += tab(20, 202, 1, "https://normal.test/", "Duplicate tab", false)
        try put(profile, "Sessions/Session_100", snss(commands))
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
        try require(tabs.map(\.url) == ["https://old.test/", "https://normal.test/", "https://second.test/", "https://normal.test/"], "only open tabs survive, with older windows and visual indices first")
        try require(tabs.map(\.pinned) == [true, false, true, false], "source pin flags are preserved; ordinary tabs remain ordinary")
        try require(tabs[1].title == "Обычная 🐦", "Chromium UTF-16 titles retain Unicode")
    }

    static func newestSession(_ profile: URL) throws {
        try put(profile, "Sessions/Session_9", one("https://older.test/"))
        try put(profile, "Sessions/Session_10", one("https://newer.test/"))
        try put(profile, "Sessions/Tabs_999", one("https://closed.test/"))
        try put(profile, "Sessions/Session_bad", one("https://invalid-name.test/"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: profile.appendingPathComponent("Sessions/Session_10").path)
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .vivaldi)
        try require(tabs.map(\.url) == ["https://newer.test/"], "Session numeric timestamp chooses the newest store; mtime and Tabs restore store do not")
    }

    static func completedSessions(_ profile: URL) throws {
        try put(profile, "Sessions/Session_1", one("https://complete.test/"))
        try put(profile, "Sessions/Session_2", snss(window(1) + tab(1, 1, 0, "https://unfinished.test/", "Incomplete", false), marker: false))
        try require(try BrowserImportTabsReader.read(profileURL: profile, browser: .edge).first?.url == "https://complete.test/", "initial-state marker is required for version 3")
        var truncated = one("https://truncated.test/")
        truncated.append(contentsOf: [8, 0, 7, 0])
        try put(profile, "Sessions/Session_3", truncated)
        try require(try BrowserImportTabsReader.read(profileURL: profile, browser: .edge).first?.url == "https://complete.test/", "a partial final command rejects the snapshot instead of inventing open state")
        try FileManager.default.removeItem(at: profile.appendingPathComponent("Sessions/Session_1"))
        try expect(.malformed) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .edge) }
    }

    static func emptySession(_ profile: URL) throws {
        try put(profile, "Sessions/Session_1", one("https://stale.test/"))
        try put(profile, "Sessions/Session_2", snss([]))
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .brave)
        try require(tabs.isEmpty, "a valid empty latest session must not resurrect an older session")
    }

    static func legacySession(_ profile: URL) throws {
        try put(profile, "Current Session", snss(window(1) + tab(1, 1, 0, "https://legacy.test/", "Legacy", true), version: 1, marker: false))
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
        try require(tabs.count == 1 && tabs[0].url == "https://legacy.test/" && tabs[0].pinned, "the old Current Session has the same command framing without initial marker")
    }

    static func legacyTimestampedSession(_ profile: URL) throws {
        try put(profile, "Sessions/Session_1", snss(window(1) + tab(1, 1, 0, "https://chrome85.test/", "Chrome 85", false), version: 1, marker: false))
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
        try require(tabs.count == 1 && tabs[0].url == "https://chrome85.test/", "version 1 framing remained in timestamped stores before the completed-state marker was added")
    }

    static func noStaleFallback(_ profile: URL) throws {
        try put(profile, "Last Session", one("https://closed-last-session.test/"))
        try put(profile, "Current Tabs", one("https://closed-tabs.test/"))
        try put(profile, "Bookmarks", Data("{\"url\":\"https://bookmark.test/\"}".utf8))
        try expect(.noData) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome) }
    }

    static func unsafeURLs(_ profile: URL) throws {
        let urls = ["javascript:alert(1)", "file:///tmp/private", "chrome://settings", "data:text/html,secret", "https://user:pass@example.test/", "https:///missing-host", "https://example.test/\nInjected", "https://safe.test/path?q=one#two"]
        var commands = window(1)
        for (index, url) in urls.enumerated() { commands += tab(1, Int32(index + 1), Int32(index), url, "URL", false) }
        // Do not import a historical safe navigation when the current one is unsafe.
        commands += tab(1, 30, 30, "https://historical.test/", "Historical", false)
        commands += [navigation(30, 1, "javascript:alert(2)", "Current unsafe"), selected(30, 1)]
        try put(profile, "Sessions/Session_1", snss(commands))
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
        try require(tabs.map(\.url) == ["https://safe.test/path?q=one#two"], "only currently selected public HTTP(S) URLs without embedded credentials are admitted")
    }

    static func pruning(_ profile: URL) throws {
        var commands = window(1) + tab(1, 1, 0, "https://zero.test/", "Zero", false)
        commands += [navigation(1, 1, "https://one.test/", "One"), navigation(1, 2, "https://two.test/", "Two"), selected(1, 2), command(11, ints(1, 1))]
        commands += [navigation(1, 2, "https://three.test/", "Three"), selected(1, 2), command(24, ints(1, 1, 1)), command(5, ints(1, 2))]
        commands += tab(1, 2, 1, "https://sparse-first.test/", "Sparse first", false)
        commands += [navigation(2, 7, "https://sparse-last.test/", "Sparse last"), selected(2, 5)]
        try put(profile, "Sessions/Session_1", snss(commands))
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
        try require(tabs.map(\.url) == ["https://three.test/", "https://sparse-last.test/"], "navigation pruning renumbers entries and Chromium's nearest selected index is respected")
    }

    static func encryptedRequiresAccess(_ profile: URL) throws {
        try put(profile, "Sessions/Session_1", one("https://stale-cleartext.test/"))
        try put(profile, "Sessions_Encrypted/Session_1", snss([], version: 5))
        do {
            _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
            throw TestFailure(description: "encrypted current session must require explicit access, without using stale cleartext")
        } catch BrowserImportTabsError.encryptedSession { }
    }

    static func encryptedCommands(_ profile: URL) throws {
        // Test the storage seam without reading any Keychain: actual OSCrypt AES
        // is tested by the credential importer. These opaque ciphertext tokens
        // map to command plaintext exactly as SessionCommand::SerializeWithEncryption.
        let clear = window(1) + tab(1, 1, 0, "https://encrypted.test/", "Encrypted", true) + [command(255, Data())]
        var fixture = Data("SNSS".utf8) + ints(5)
        var decrypted: [Data: Data] = [:]
        for (index, bytes) in clear.enumerated() {
            let cipher = Data("v10-opaque-test-command-\(index)".utf8)
            decrypted[cipher] = Data(bytes.dropFirst(2))
            fixture.append(ints(Int32(cipher.count)))
            fixture.append(cipher)
        }
        try put(profile, "Sessions_Encrypted/Session_5", fixture)
        var calls = 0
        let tabs = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome, decrypt: { cipher in
            calls += 1
            guard let plaintext = decrypted[cipher] else { throw BrowserImportError.malformed }
            return plaintext
        })
        try require(calls == clear.count && tabs.count == 1 && tabs[0].pinned && tabs[0].url == "https://encrypted.test/", "v5 uint32 ciphertext frames decrypt to ID plus command payload")
    }

    static func unchangedSource(_ profile: URL) throws {
        let file = profile.appendingPathComponent("Sessions/Session_1")
        try put(profile, "Sessions/Session_1", one("https://unchanged.test/"))
        let before = try Data(contentsOf: file)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let names = try FileManager.default.contentsOfDirectory(atPath: profile.appendingPathComponent("Sessions").path)
        _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome)
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        try require(try Data(contentsOf: file) == before, "source data remains unchanged")
        try require(attributes[.modificationDate] as? Date == after[.modificationDate] as? Date, "source mtime remains unchanged")
        try require(try FileManager.default.contentsOfDirectory(atPath: profile.appendingPathComponent("Sessions").path) == names, "no source files are created or removed")
    }

    static func unsafeFiles(_ profile: URL) throws {
        let target = profile.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try one("https://outside.test/").write(to: target.appendingPathComponent("Session_1"))
        let sessions = profile.appendingPathComponent("Sessions")
        try FileManager.default.createSymbolicLink(at: sessions, withDestinationURL: target)
        try expect(.unsupported) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome) }
        try FileManager.default.removeItem(at: sessions)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("Session_1"), withDestinationURL: target.appendingPathComponent("Session_1"))
        try expect(.unsupported) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome) }
        try FileManager.default.removeItem(at: sessions.appendingPathComponent("Session_1"))
        try FileManager.default.createDirectory(at: sessions.appendingPathComponent("Session_1"), withIntermediateDirectories: true)
        try expect(.unsupported) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome) }
    }

    static func boundedFile(_ profile: URL) throws {
        try put(profile, "Sessions/Session_1", Data())
        let file = profile.appendingPathComponent("Sessions/Session_1")
        let descriptor = open(file.path, O_WRONLY)
        try require(descriptor >= 0, "sparse test file opens")
        defer { close(descriptor) }
        try require(ftruncate(descriptor, 65 * 1024 * 1024) == 0, "sparse test file obtains oversized declared length")
        try expect(.tooLarge) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .chrome) }
    }

    static func unsupportedBrowser(_ profile: URL) throws {
        try put(profile, "Sessions/Session_1", one("https://example.test/"))
        try expect(.unsupported) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .safari) }
        try expect(.unsupported) { _ = try BrowserImportTabsReader.read(profileURL: profile, browser: .other) }
    }

    static func expect(_ expected: BrowserImportError, _ body: () throws -> Void) throws {
        do { try body(); throw TestFailure(description: "expected \(expected)") }
        catch let error as BrowserImportError { try require(error == expected, "expected \(expected), received \(error)") }
    }

    static func put(_ profile: URL, _ name: String, _ bytes: Data) throws {
        let file = profile.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
    }

    // Binary fixtures follow Chromium's SessionCommand::SerializeAsCleartext,
    // session_service_commands.cc payload structs, base::Pickle (32-bit size and
    // four-byte alignment), and SerializedNavigationEntry::WriteToPickle.
    static func ints(_ values: Int32...) -> Data { values.reduce(into: Data()) { data, value in
        var bytes = value.littleEndian; withUnsafeBytes(of: &bytes) { data.append(contentsOf: $0) }
    } }
    static func command(_ id: UInt8, _ payload: Data) -> Data {
        let length = payload.count + 1
        return Data([UInt8(length & 255), UInt8(length >> 8), id]) + payload
    }
    static func window(_ id: Int32, type: Int32 = 0) -> [Data] { [command(9, ints(id, type))] }
    static func selected(_ tab: Int32, _ index: Int32) -> Data { command(7, ints(tab, index)) }
    static func pinned(_ tab: Int32, _ value: Bool) -> Data { command(12, ints(tab) + Data([value ? 1 : 0, 0, 0, 0])) }
    static func closed(_ id: UInt8, _ item: Int32) -> Data { command(id, ints(item, 0, 0, 0)) }
    static func tab(_ window: Int32, _ id: Int32, _ index: Int32, _ url: String, _ title: String, _ pin: Bool) -> [Data] {
        [command(0, ints(window, id)), command(2, ints(id, index)), navigation(id, 0, url, title), selected(id, 0), pinned(id, pin)]
    }
    static func string(_ value: String) -> Data {
        let bytes = Data(value.utf8)
        return ints(Int32(bytes.count)) + bytes + Data(repeating: 0, count: (4 - bytes.count % 4) % 4)
    }
    static func string16(_ value: String) -> Data {
        var bytes = Data()
        for unit in value.utf16 { bytes.append(contentsOf: [UInt8(unit & 255), UInt8(unit >> 8)]) }
        return ints(Int32(value.utf16.count)) + bytes + Data(repeating: 0, count: (4 - bytes.count % 4) % 4)
    }
    static func navigation(_ tab: Int32, _ index: Int32, _ url: String, _ title: String) -> Data {
        var payload = ints(tab, index) + string(url) + string16(title) + string("") + ints(0)
        payload += ints(0) + string("") + ints(0) + string("") + ints(0, 0, 0) + string16("") + ints(200, 0, 0)
        payload += Data(repeating: 0, count: 28)
        return command(6, ints(Int32(payload.count)) + payload)
    }
    static func snss(_ commands: [Data], version: Int32 = 3, marker: Bool = true) -> Data {
        var bytes = Data("SNSS".utf8) + ints(version)
        for command in commands { bytes.append(command) }
        if marker { bytes.append(command(255, Data())) }
        return bytes
    }
    static func one(_ url: String) -> Data { snss(window(1) + tab(1, 1, 0, url, "Example", false)) }
}
