import Darwin
import Foundation

/// lstat never follows a leaf symlink. Full equality validates a stopped writer;
/// identity alone is sufficient to discard only our own scratch after a crash.
struct DownloadFileSnapshot: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let mode: mode_t
    let owner: uid_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    var isRegular: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFREG) }
    var isDirectory: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFDIR) }
    func sameIdentity(as other: DownloadFileSnapshot) -> Bool { device == other.device && inode == other.inode }

    static func read(_ url: URL) throws -> DownloadFileSnapshot? {
        guard url.isFileURL else { throw DownloadRecoveryError.invalidState }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return DownloadFileSnapshot(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                                    mode: info.st_mode, owner: info.st_uid,
                                    modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                                    changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }
}

enum DownloadRecoveryError: Error { case invalidState }

struct DownloadRecoveryState: Codable {
    var id: String
    var key: String
    var partialURL: URL
    var destinationURL: URL
    var destinationSnapshot: DownloadFileSnapshot?
    var partialSnapshot: DownloadFileSnapshot?
    var resumeData: Data?

    var pathsAreValid: Bool {
        guard UUID(uuidString: id) != nil, UUID(uuidString: key) != nil,
              partialURL.isFileURL, destinationURL.isFileURL,
              partialURL.host?.isEmpty != false, destinationURL.host?.isEmpty != false,
              partialURL.query == nil, partialURL.fragment == nil,
              destinationURL.query == nil, destinationURL.fragment == nil,
              partialURL != destinationURL,
              partialURL.standardizedFileURL.deletingLastPathComponent() == destinationURL.standardizedFileURL.deletingLastPathComponent() else { return false }
        let name = partialURL.lastPathComponent
        guard name.hasPrefix(".aer-download-"), name.hasSuffix(".partial") else { return false }
        return UUID(uuidString: String(name.dropFirst(".aer-download-".count).dropLast(".partial".count))) != nil
    }

    func partialIsUnchanged() throws -> Bool {
        guard pathsAreValid, let partialSnapshot, partialSnapshot.isRegular,
              let current = try DownloadFileSnapshot.read(partialURL) else { return false }
        return current.isRegular && current == partialSnapshot
    }

    func destinationIsUnchanged() throws -> Bool {
        guard pathsAreValid else { return false }
        return try DownloadFileSnapshot.read(destinationURL) == destinationSnapshot
    }

    func removeOwnedPartial() {
        guard pathsAreValid, let partialSnapshot, partialSnapshot.isRegular,
              let current = try? DownloadFileSnapshot.read(partialURL), current.isRegular,
              current.sameIdentity(as: partialSnapshot) else { return }
        try? FileManager.default.removeItem(at: partialURL)
    }
}

/// Opaque native data can contain request/session details. It never enters the
/// metadata snapshot: a UUID-only key names an owner-only file in this directory.
final class DownloadRecoveryStore {
    let directoryURL: URL
    init(directoryURL: URL) { self.directoryURL = directoryURL.standardizedFileURL }

    func save(_ state: DownloadRecoveryState) throws {
        guard state.pathsAreValid, state.resumeData.map({ $0.count <= 524_288 }) ?? true else { throw DownloadRecoveryError.invalidState }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try validateDirectory()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
        let data = try JSONEncoder().encode(state)
        guard data.count <= 1_048_576 else { throw DownloadRecoveryError.invalidState }
        let target = try fileURL(key: state.key)
        let temporary = directoryURL.appendingPathComponent(UUID().uuidString + ".tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor); try? FileManager.default.removeItem(at: temporary) }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw DownloadRecoveryError.invalidState }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                offset += count
            }
        }
        guard fsync(descriptor) == 0, rename(temporary.path, target.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func load(key: String, expectedID: String, expectedDestination: URL?) throws -> DownloadRecoveryState {
        try validateDirectory()
        let file = try fileURL(key: key)
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= 1_048_576 else { throw DownloadRecoveryError.invalidState }
        let data = try handle.read(upToCount: 1_048_577) ?? Data()
        guard data.count <= 1_048_576 else { throw DownloadRecoveryError.invalidState }
        let state = try JSONDecoder().decode(DownloadRecoveryState.self, from: data)
        guard state.id == expectedID, state.key == key, state.destinationURL == expectedDestination,
              state.pathsAreValid, state.resumeData.map({ $0.count <= 524_288 }) ?? true else { throw DownloadRecoveryError.invalidState }
        return state
    }

    func remove(key: String) {
        guard (try? validateDirectory()) != nil, let file = try? fileURL(key: key) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func fileURL(key: String) throws -> URL {
        guard UUID(uuidString: key) != nil else { throw DownloadRecoveryError.invalidState }
        return directoryURL.appendingPathComponent(key + ".resume")
    }

    private func validateDirectory() throws {
        guard let snapshot = try DownloadFileSnapshot.read(directoryURL), snapshot.isDirectory,
              snapshot.owner == geteuid() else { throw DownloadRecoveryError.invalidState }
    }
}
