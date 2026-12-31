import Foundation
import Darwin

struct CoreStoreError: LocalizedError {
    let message: String
    var errorDescription: String? { AerL10n.string(message) }
}

final class CoreStore {
    // Must match the limit at the Rust C ABI.
    static let maximumCommandBytes = 1024 * 1024
    private let queue = DispatchQueue(label: "dev.aer.storage", qos: .userInitiated)
    private let databaseURL: URL?
    private let protectsProfile: Bool
    let isInMemory: Bool
    var profileCreatedAt: Date? {
        guard let databaseURL else { return nil }
        return try? databaseURL.resourceValues(forKeys: [.creationDateKey]).creationDate
    }
    var savedTabSetsURL: URL? { databaseURL?.appendingPathExtension("tab-sets.json") }
    var extensionDirectory: URL? { databaseURL?.appendingPathExtension("extensions") }
    var siteIconDirectory: URL? { databaseURL?.appendingPathExtension("icons") }
    var homeBackgroundURL: URL? { databaseURL?.appendingPathExtension("background.jpg") }
    var homeWallpapersDirectory: URL? { databaseURL?.appendingPathExtension("wallpapers") }
    var downloadRecoveryDirectory: URL? { databaseURL?.deletingLastPathComponent().appendingPathComponent("DownloadResume", isDirectory: true) }
    private var handle: UnsafeMutableRawPointer?
    private var initializationFailure: Error?

    init(databaseURL: URL, protectsProfile: Bool = false) {
        self.databaseURL = databaseURL
        self.protectsProfile = protectsProfile
        isInMemory = false
    }

    init(inMemory: Void) {
        databaseURL = nil
        protectsProfile = false
        isInMemory = true
    }

    func flush(completion: @escaping () -> Void) { queue.async { completion() } }

    deinit {
        // Pending queue jobs retain this store. No call can remain in flight here.
        if let handle { aer_core_close(handle) }
    }

    func execute(_ command: [String: Any]) async throws -> Snapshot {
        try await withCheckedThrowingContinuation { continuation in
            submit(command) { result in continuation.resume(with: result) }
        }
    }

    func submit(_ command: [String: Any], completion: @escaping (Result<Snapshot, Error>) -> Void) {
        // Encode before enqueuing so a caller cannot mutate the request later.
        let encoded: Result<Data, Error> = Result { try JSONSerialization.data(withJSONObject: command) }
        let readsSnapshot = command.count == 1 && command["op"] as? String == "snapshot"
        enqueue(readsSnapshot: readsSnapshot, encode: { try encoded.get() }, completion: completion)
    }

    private struct SessionCommand: Encodable {
        let op = "save_session"
        let activeID: String
        let pages: [PageRecord]
        let splitLayout: SplitLayoutState?
        let splitGroups: [SplitGroupState]
        let spaces: BrowserSpaceSession
    }

    // Capture value types at submission. Encoding occupies the same queue slot
    // as the write, so later commands and flush cannot overtake it.
    func submitSession(activeID: String, pages: [PageRecord], splitLayout: SplitLayoutState?,
                       splitGroups: [SplitGroupState], spaces: BrowserSpaceSession,
                       completion: @escaping (Result<Snapshot, Error>) -> Void) {
        enqueue(readsSnapshot: false, encode: {
            let encoder = JSONEncoder()
            for urlLimit in [8192, 4096, 2048, 1024, 512, 0] {
                let bounded = pages.map {
                    $0.boundedForStorage(urlLimit: urlLimit, titleLimit: urlLimit == 0 ? 64 : 512)
                }
                let command = SessionCommand(activeID: activeID, pages: bounded, splitLayout: splitLayout,
                                             splitGroups: splitGroups, spaces: spaces)
                let data = try encoder.encode(command)
                if data.count <= Self.maximumCommandBytes { return data }
            }
            throw CoreStoreError(message: "Input exceeds the 1 MiB limit")
        }, completion: completion)
    }

    private func enqueue(readsSnapshot: Bool, encode: @escaping () throws -> Data,
                         completion: @escaping (Result<Snapshot, Error>) -> Void) {
        queue.async { [self] in
            let result = Result { () throws -> Snapshot in
                let data = try encode()
                if let failure = initializationFailure {
                    // A later write must not reopen storage and replace a session
                    // that the model has not restored. Recovery starts with a read.
                    guard readsSnapshot else { throw failure }
                    initializationFailure = nil
                }
                if handle == nil {
                    do {
                        if let databaseURL {
                            if protectsProfile { try Self.prepareProtectedProfile(for: databaseURL) }
                            else {
                                try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(),
                                                                        withIntermediateDirectories: true)
                            }
                        }
                        // SQLite recognizes this exact string; converting it to a
                        // file URL would instead create a file named :memory:.
                        let path = Data((databaseURL?.path ?? ":memory:").utf8)
                        handle = path.withUnsafeBytes { bytes in
                            aer_core_open(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                        }
                        guard let handle else { throw CoreStoreError(message: "Couldn't open local storage.") }
                        // Rust retains initialization errors in a non-null handle.
                        // Validate it before any mutation and discard failed handles.
                        let initial = try call(Data(#"{"op":"snapshot"}"#.utf8), using: handle)
                        if readsSnapshot { return initial }
                    } catch {
                        if let handle { aer_core_close(handle) }
                        handle = nil
                        initializationFailure = error
                        throw error
                    }
                }
                guard let handle else { throw CoreStoreError(message: "Couldn't open local storage.") }
                return try call(data, using: handle)
            }
            completion(result)
        }
    }

    private static func prepareProtectedProfile(for database: URL) throws {
        let directory = database.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let profile = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard profile >= 0 else { throw profilePermissionsError() }
        defer { close(profile) }
        var attributes = stat()
        guard fstat(profile, &attributes) == 0, attributes.st_uid == geteuid(), fchmod(profile, 0o700) == 0 else {
            throw profilePermissionsError()
        }

        for suffix in ["", "-journal", "-wal", "-shm"] {
            let name = database.lastPathComponent + suffix
            let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
            let descriptor = openat(profile, name, suffix.isEmpty ? flags | O_CREAT : flags, mode_t(0o600))
            if descriptor < 0 && !suffix.isEmpty && errno == ENOENT { continue }
            guard descriptor >= 0 else { throw profilePermissionsError() }
            defer { close(descriptor) }
            guard fstat(descriptor, &attributes) == 0, attributes.st_uid == geteuid(),
                  attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1,
                  fchmod(descriptor, 0o600) == 0 else { throw profilePermissionsError() }
        }
    }

    private static func profilePermissionsError() -> CoreStoreError {
        CoreStoreError(message: "Couldn't secure local profile storage.")
    }

    private func call(_ data: Data, using handle: UnsafeMutableRawPointer) throws -> Snapshot {
        let buffer = data.withUnsafeBytes { bytes in
            aer_core_call(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        defer { aer_core_buffer_free(buffer) }
        guard let pointer = buffer.data, buffer.len > 0 else {
            throw CoreStoreError(message: "Local storage returned an empty response.")
        }
        let response = Data(bytes: pointer, count: buffer.len)
        let envelope = try JSONDecoder().decode(Envelope.self, from: response)
        guard envelope.ok, let snapshot = envelope.data else {
            throw CoreStoreError(message: envelope.error ?? "Local storage encountered an error.")
        }
        return snapshot
    }

    private struct Envelope: Decodable {
        var ok: Bool
        var data: Snapshot?
        var error: String?
    }
}
