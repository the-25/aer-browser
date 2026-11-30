import Darwin
import Foundation

struct BrowserImportSource: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let url: URL
}

enum BrowserImportSourceError: Error, LocalizedError, Equatable {
    case notFound, accessRequired, invalidSource

    var errorDescription: String? {
        switch self {
        case .notFound: "No browser history or saved sites were found in the standard location."
        case .accessRequired: "macOS has not allowed access to this browser's data."
        case .invalidSource: "The browser profile could not be safely identified."
        }
    }
}

/// Carries the narrow browser directory needed to retry a protected discovery.
struct BrowserImportAccessFailure: Error, LocalizedError, CustomNSError, Sendable {
    let folderURL: URL

    var errorDescription: String? { BrowserImportSourceError.accessRequired.errorDescription }
    static var errorDomain: String { "aer.BrowserImportAccessFailure" }
    var errorCode: Int { 1 }
    var errorUserInfo: [String: Any] {
        [NSFilePathErrorKey: folderURL.path, NSLocalizedDescriptionKey: errorDescription ?? ""]
    }
}

enum BrowserImportSources {
    private static let metadataLimit = 1_048_576
    private static let profileLimit = 128
    private static let directoryEntryLimit = 4096
    private static let chromeComponents = ["Library", "Application Support", "Google", "Chrome"]
    private static let firefoxComponents = ["Library", "Application Support", "Firefox", "Profiles"]
    // Stable, standard locations only. Custom profile locations remain available
    // through the explicit file/folder path; profiles are never guessed or scanned.
    private static let chromiumComponents: [ImportBrowser: [String]] = [
        .chrome: chromeComponents,
        .vivaldi: ["Library", "Application Support", "Vivaldi"],
        .edge: ["Library", "Application Support", "Microsoft Edge"],
        .brave: ["Library", "Application Support", "BraveSoftware", "Brave-Browser"]
    ]

    /// A panel starting location only; this function performs no filesystem access.
    static func accessFolder(for browser: ImportBrowser, homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        // Other has no discovery or profile access request. Its unused panel
        // hint stays within aer's own directory instead of another browser.
        let components: [String]
        switch browser {
        case .safari: components = ["Library", "Safari"]
        case .firefox: components = firefoxComponents
        default: components = chromiumComponents[browser] ?? ["Library", "Application Support", "aer"]
        }
        return components.reduce(homeURL) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    /// Call only in response to an explicit import action. Discovery never reads history
    /// or bookmark contents. Its only content read is Chrome's bounded Local State metadata.
    static func discover(browser: ImportBrowser, homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> [BrowserImportSource] {
        guard browser.supportsDirectImport else { throw BrowserImportSourceError.notFound }
        guard homeURL.isFileURL else { throw BrowserImportSourceError.invalidSource }
        let home = homeURL.standardizedFileURL
        let descriptor = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw failure(errno, folderURL: accessFolder(for: browser, homeURL: home)) }
        let directory = Directory(descriptor: descriptor, url: home)
        switch browser {
        case .safari: return try safariSources(in: directory)
        case .firefox: return try firefoxSources(in: directory)
        case .chrome, .vivaldi, .edge, .brave: return try chromeSources(browser: browser, in: directory)
        case .other: throw BrowserImportSourceError.notFound
        }
    }

    private static func firefoxSources(in home: Directory) throws -> [BrowserImportSource] {
        guard let folder = try existingDirectory(firefoxComponents, in: home) else {
            throw BrowserImportSourceError.notFound
        }
        var profiles: [BrowserImportSource] = []
        for name in try entries(in: folder).sorted() where !name.hasPrefix(".") && validComponent(name) {
            var info = stat()
            if fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw failure(errno, folderURL: folder.url)
            }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { continue }
            guard let profile = try existingDirectory([name], in: folder),
                  try hasStore(in: profile, names: ["places.sqlite"]) else { continue }
            guard profiles.count < profileLimit else { throw BrowserImportSourceError.invalidSource }
            profiles.append(BrowserImportSource(id: "firefox/\(name)", title: name, url: profile.url))
        }
        guard !profiles.isEmpty else { throw BrowserImportSourceError.notFound }
        return profiles
    }

    private static func safariSources(in home: Directory) throws -> [BrowserImportSource] {
        // These compatibility locations can vary by Safari/macOS version. Prefer the
        // standard store and inspect the container only when that store has no data.
        let candidates = [
            ["Library", "Safari"],
            ["Library", "Containers", "com.apple.Safari", "Data", "Library", "Safari"]
        ]
        for (index, components) in candidates.enumerated() {
            guard let folder = try existingDirectory(components, in: home) else { continue }
            if try hasStore(in: folder, names: ["History.db", "Bookmarks.plist"]) {
                return [BrowserImportSource(id: "safari/\(index)", title: "Safari", url: folder.url)]
            }
        }
        throw BrowserImportSourceError.notFound
    }

    private static func chromeSources(browser: ImportBrowser, in home: Directory) throws -> [BrowserImportSource] {
        guard let components = chromiumComponents[browser],
              let folder = try existingDirectory(components, in: home) else { throw BrowserImportSourceError.notFound }
        let metadata = try chromeMetadata(in: folder)
        var names = Set(metadata.names)
        names.insert("Default")
        if let lastUsed = metadata.lastUsed { names.insert(lastUsed) }
        for name in try entries(in: folder) where numberedProfile(name) { names.insert(name) }
        names.subtract(["Guest Profile", "System Profile"])
        guard names.count <= profileLimit else { throw BrowserImportSourceError.invalidSource }
        let ordered = names.sorted { left, right in
            func priority(_ name: String) -> Int { name == metadata.lastUsed ? 0 : name == "Default" ? 1 : 2 }
            if priority(left) != priority(right) { return priority(left) < priority(right) }
            return left.compare(right, options: .numeric, locale: Locale(identifier: "en_US_POSIX")) == .orderedAscending
        }
        var result: [BrowserImportSource] = []
        for name in ordered {
            guard let profile = try existingDirectory([name], in: folder) else { continue }
            let stores = ["History", "Bookmarks", "AccountBookmarks", "EncryptedBookmarks", "EncryptedBookmarks2", "EncryptedAccountBookmarks", "EncryptedAccountBookmarks2", "Login Data", "Login Data For Account", "Cookies", "Current Session"]
            let ordinaryStore = try hasStore(in: profile, names: stores)
            let sessions = try existingDirectory(["Sessions"], in: profile)
            let encryptedSessions = try existingDirectory(["Sessions_Encrypted"], in: profile)
            let network = try existingDirectory(["Network"], in: profile)
            let networkCookies = try network.map { try hasStore(in: $0, names: ["Cookies"]) } ?? false
            guard ordinaryStore || sessions != nil || encryptedSessions != nil || networkCookies else { continue }
            let label = displayName(metadata.titles[name])
            let title = label.isEmpty || label == name ? name : "\(label) (\(name))"
            result.append(BrowserImportSource(id: "\(browser.rawValue)/\(name)", title: title, url: profile.url))
        }
        guard !result.isEmpty else { throw BrowserImportSourceError.notFound }
        return result
    }

    private struct ChromeMetadata {
        var lastUsed: String?
        var names: [String] = []
        var titles: [String: String] = [:]
    }

    private static func chromeMetadata(in folder: Directory) throws -> ChromeMetadata {
        guard let bytes = try metadataData(in: folder, name: "Local State") else { return ChromeMetadata() }
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw BrowserImportSourceError.invalidSource }
            object = value
        } catch { throw BrowserImportSourceError.invalidSource }
        guard let rawProfile = object["profile"] else { return ChromeMetadata() }
        guard let profile = rawProfile as? [String: Any] else { throw BrowserImportSourceError.invalidSource }
        var metadata = ChromeMetadata()
        if let value = profile["last_used"] {
            guard let name = value as? String, validComponent(name) else { throw BrowserImportSourceError.invalidSource }
            metadata.lastUsed = name
        }
        if let value = profile["info_cache"] {
            guard let cache = value as? [String: Any], cache.count <= profileLimit + 2 else { throw BrowserImportSourceError.invalidSource }
            for (name, value) in cache {
                guard validComponent(name), let attributes = value as? [String: Any] else { throw BrowserImportSourceError.invalidSource }
                metadata.names.append(name)
                if let rawName = attributes["name"] {
                    guard let title = rawName as? String else { throw BrowserImportSourceError.invalidSource }
                    metadata.titles[name] = title
                }
            }
        }
        return metadata
    }

    /// Descriptor-relative opens reject symlinks at every source path component.
    /// This confines metadata reads even if a profile path is replaced during discovery.
    private static func existingDirectory(_ components: [String], in parent: Directory) throws -> Directory? {
        guard components.allSatisfy(validComponent) else { throw BrowserImportSourceError.invalidSource }
        // An inaccessible ancestor must still request the intended browser directory,
        // never a broad grant to the user's Library or home directory.
        let target = components.reduce(parent.url) { $0.appendingPathComponent($1, isDirectory: true) }
        var directory = parent
        for name in components {
            let descriptor = openat(directory.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if descriptor < 0 {
                let code = errno
                if code == ENOENT { return nil }
                throw failure(code, folderURL: target)
            }
            directory = Directory(descriptor: descriptor, url: directory.url.appendingPathComponent(name, isDirectory: true))
        }
        return directory
    }

    private static func fileInfo(in directory: Directory, name: String) throws -> stat? {
        var info = stat()
        if fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw failure(code, folderURL: directory.url)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw BrowserImportSourceError.invalidSource }
        return info
    }

    private static func hasStore(in directory: Directory, names: [String]) throws -> Bool {
        var found = false
        for name in names { if try fileInfo(in: directory, name: name) != nil { found = true } }
        return found
    }

    private static func metadataData(in directory: Directory, name: String) throws -> Data? {
        guard let info = try fileInfo(in: directory, name: name) else { return nil }
        guard info.st_size >= 0 && info.st_size <= metadataLimit else { throw BrowserImportSourceError.invalidSource }
        let descriptor = openat(directory.descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw failure(errno, folderURL: directory.url) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw failure(errno, folderURL: directory.url) }
        guard opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), opened.st_size >= 0, opened.st_size <= metadataLimit else { throw BrowserImportSourceError.invalidSource }
        do {
            var data = Data()
            while let chunk = try handle.read(upToCount: min(65_536, metadataLimit - data.count + 1)), !chunk.isEmpty {
                guard data.count + chunk.count <= metadataLimit else { throw BrowserImportSourceError.invalidSource }
                data.append(chunk)
            }
            return data
        } catch let error as BrowserImportSourceError { throw error }
        catch {
            let value = error as NSError
            if value.domain == NSPOSIXErrorDomain { throw failure(Int32(value.code), folderURL: directory.url) }
            if value.domain == NSCocoaErrorDomain && value.code == NSFileReadNoPermissionError { throw BrowserImportAccessFailure(folderURL: directory.url) }
            throw BrowserImportSourceError.invalidSource
        }
    }

    private static func entries(in directory: Directory) throws -> [String] {
        let duplicate = dup(directory.descriptor)
        guard duplicate >= 0 else { throw failure(errno, folderURL: directory.url) }
        guard let stream = fdopendir(duplicate) else {
            let code = errno
            close(duplicate)
            throw failure(code, folderURL: directory.url)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw failure(errno, folderURL: directory.url) }
                break
            }
            var rawName = entry.pointee.d_name
            let name = withUnsafePointer(to: &rawName) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard names.count < directoryEntryLimit else { throw BrowserImportSourceError.invalidSource }
            names.append(name)
        }
        return names
    }

    private static func numberedProfile(_ name: String) -> Bool {
        guard name.hasPrefix("Profile ") else { return false }
        let number = name.dropFirst(8)
        return !number.isEmpty && number.count <= 10 && number.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 && !name.contains("/") && !name.contains("\\") && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func displayName(_ raw: String?) -> String {
        let scalars = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0.value != 0x2028 && $0.value != 0x2029 }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(128))
    }

    private static func failure(_ code: Int32, folderURL: URL) -> Error {
        if code == EACCES || code == EPERM { return BrowserImportAccessFailure(folderURL: folderURL) }
        if code == ENOENT { return BrowserImportSourceError.notFound }
        return BrowserImportSourceError.invalidSource
    }

    private final class Directory {
        let descriptor: Int32
        let url: URL
        init(descriptor: Int32, url: URL) { self.descriptor = descriptor; self.url = url }
        deinit { close(descriptor) }
    }
}
