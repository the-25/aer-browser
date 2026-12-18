import Darwin
import Foundation

struct SavedTabSet: Codable, Identifiable {
    struct Tab: Codable {
        let title: String
        let url: String
    }

    let id: UUID
    let name: String
    let savedAt: Date
    let tabs: [Tab]
    let selectedIndex: Int?

    static func webAddress(_ value: String) -> URL? {
        guard !value.isEmpty, value.utf8.count <= 8_192, let url = URL(string: value),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return url
    }
}

enum SavedTabSetError: LocalizedError {
    case unavailable, invalidName, empty, limit, storage

    var errorDescription: String? {
        switch self {
        case .unavailable: return AerL10n.string("Tab sets are unavailable in this window.")
        case .invalidName: return AerL10n.string("Enter a name up to 80 characters.")
        case .empty: return AerL10n.string("There are no web pages to save in this Space.")
        case .limit: return AerL10n.string("This tab set exceeds the local storage limit.")
        case .storage: return AerL10n.string("Couldn't read or update saved tab sets.")
        }
    }
}

struct SavedTabSetStore {
    static let maximumTabs = 100
    private static let maximumSets = 24
    private static let maximumBytes = 4 * 1_024 * 1_024
    let file: URL

    func load() throws -> [SavedTabSet] {
        let handle: FileHandle
        let fd = file.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        if fd < 0 && errno == ENOENT { return [] }
        guard fd >= 0 else { throw SavedTabSetError.storage }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_size > 0, info.st_size <= Self.maximumBytes else { throw SavedTabSetError.storage }
        do {
            let bytes = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
            guard bytes.count <= Self.maximumBytes else { throw SavedTabSetError.storage }
            let sets = try JSONDecoder().decode([SavedTabSet].self, from: bytes)
            guard sets.count <= Self.maximumSets, Set(sets.map(\.id)).count == sets.count,
                  sets.allSatisfy({ set in
                      !set.name.isEmpty && set.name.count <= 80 && set.name.utf8.count <= 1_024 &&
                      !set.tabs.isEmpty && set.tabs.count <= Self.maximumTabs &&
                      (set.selectedIndex.map { set.tabs.indices.contains($0) } ?? true) &&
                      set.tabs.allSatisfy { SavedTabSet.webAddress($0.url) != nil && $0.title.unicodeScalars.count <= 256 }
                  }) else { throw SavedTabSetError.storage }
            return sets
        } catch { throw SavedTabSetError.storage }
    }

    func write(_ sets: [SavedTabSet]) throws {
        guard sets.count <= Self.maximumSets else { throw SavedTabSetError.limit }
        let bytes = try JSONEncoder().encode(sets)
        guard bytes.count <= Self.maximumBytes else { throw SavedTabSetError.limit }
        // Replace only after a complete, mode-0600 write in the same profile directory.
        let folder = file.deletingLastPathComponent()
        let pending = folder.appendingPathComponent(".tab-sets-" + UUID().uuidString)
        let fd = pending.path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { throw SavedTabSetError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: pending) }
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try handle.close()
            guard rename(pending.path, file.path) == 0 else { throw SavedTabSetError.storage }
        } catch { throw SavedTabSetError.storage }
    }
}
