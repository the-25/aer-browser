import Darwin
import Foundation

struct UpdateInstaller: Sendable {
    let app: URL
    let identifier: String
    let currentVersion: String

    func install(_ manifest: UpdateManifest, check: UpdateCheck, onProgress: @escaping @Sendable (Int) -> Void,
                 didDownload: @MainActor @Sendable () -> Void,
                 beginReplacement: @MainActor @Sendable () throws -> Void) async throws {
        let files = FileManager.default
        let parent = app.deletingLastPathComponent()
        guard try parent.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true,
              files.isWritableFile(atPath: parent.path) else { throw UpdateError.readOnlyLocation }

        let cache = try files.url(for: .cachesDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
            .appendingPathComponent(identifier, isDirectory: true)
            .appendingPathComponent("updates", isDirectory: true)
        try files.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = Darwin.open(cache.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw UpdateError.installationInProgress }

        let token = UUID()
        let work = cache.appendingPathComponent(token.uuidString, isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }
        let image = work.appendingPathComponent("aer.dmg")
        try await check.download(manifest, to: image, onProgress: onProgress)
        await didDownload()
        try manifest.validateImage(at: image)
        try Task.checkCancellation()

        let backup = Self.backupDirectory(for: app, token: token)
        do {
            try files.createDirectory(at: backup, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
        } catch let error as CocoaError where error.code == .fileWriteNoPermission || error.code == .fileWriteVolumeReadOnly {
            throw UpdateError.readOnlyLocation
        }
        var keepBackup = false
        defer { if !keepBackup { try? files.removeItem(at: backup) } }
        let staged = backup.appendingPathComponent("aer.app", isDirectory: true)
        try stageApplication(from: image, in: work, at: staged, version: manifest.version)

        try Task.checkCancellation()
        try await beginReplacement()
        guard Self.matchesApp(at: app, identifier: identifier, version: currentVersion) else { throw UpdateError.appChanged }
        do {
            try Self.swap(app, staged)
        } catch let error as POSIXError where [.EACCES, .EPERM, .EROFS].contains(error.code) {
            throw UpdateError.readOnlyLocation
        }
        keepBackup = true
        do {
            try relaunch(token: token)
        } catch {
            do {
                try Self.swap(app, staged)
                keepBackup = false
            } catch {
                throw UpdateError.appRollback
            }
            throw UpdateError.appRelaunch
        }
    }

    private func stageApplication(from image: URL, in work: URL, at staged: URL, version: String) throws {
        let mount = work.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        try Self.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, image.path],
                     failure: .imageMount)
        var mounted = true
        defer { if mounted { try? Self.detach(mount) } }

        let source = mount.appendingPathComponent("aer.app", isDirectory: true)
        guard Self.matchesApp(at: source, identifier: identifier, version: version) else { throw UpdateError.appIdentity }
        try Task.checkCancellation()
        try Self.run("/usr/bin/ditto", [source.path, staged.path], failure: .appCopy)
        try Self.detach(mount)
        mounted = false
        try Task.checkCancellation()
        guard Self.matchesApp(at: staged, identifier: identifier, version: version) else { throw UpdateError.appIdentity }
        try Self.run("/usr/bin/codesign", ["--verify", "--strict", staged.path], failure: .appSignature)
    }

    private static func detach(_ mount: URL) throws {
        do {
            try run("/usr/bin/hdiutil", ["detach", mount.path], failure: .imageUnmount)
        } catch {
            try run("/usr/bin/hdiutil", ["detach", "-force", mount.path], failure: .imageUnmount)
        }
    }

    private static func swap(_ first: URL, _ second: URL) throws {
        // The staging slot becomes the backup in the same filesystem operation.
        guard renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func matchesApp(at app: URL, identifier: String, version: String) -> Bool {
        guard let values = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false,
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return false }
        return info["CFBundleIdentifier"] as? String == identifier &&
            info["CFBundleShortVersionString"] as? String == version
    }

    private func relaunch(token: UUID) throws {
        var arguments = ["-n"]
        #if AER_BUILD_PREVIEW
        if let manifestURL = ProcessInfo.processInfo.environment["AER_UPDATE_MANIFEST_URL"] {
            arguments += ["--env", "AER_UPDATE_MANIFEST_URL=\(manifestURL)"]
        }
        #endif
        arguments += [app.path, "--args", "--aer-update-restart",
                      String(ProcessInfo.processInfo.processIdentifier), token.uuidString]
        #if AER_BUILD_PREVIEW
        if CommandLine.arguments.contains("--first-run") { arguments.append("--first-run") }
        #endif
        try Self.run("/usr/bin/open", arguments, failure: .appRelaunch)
    }

    private static func run(_ executable: String, _ arguments: [String], failure: UpdateError) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw failure }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw failure }
    }

    struct Restart {
        let previousPID: pid_t
        let token: UUID

        init?(arguments: [String]) {
            guard let index = arguments.firstIndex(of: "--aer-update-restart"), arguments.count > index + 2,
                  let pid = pid_t(arguments[index + 1]), pid > 1, pid != getpid(),
                  let token = UUID(uuidString: arguments[index + 2]) else { return nil }
            previousPID = pid
            self.token = token
        }
    }

    static func removeBackup(for app: URL, restart: Restart) async {
        let backup = backupDirectory(for: app, token: restart.token)
        let values = try? backup.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink == false else { return }
        try? FileManager.default.removeItem(at: backup)
    }

    private static func backupDirectory(for app: URL, token: UUID) -> URL {
        app.deletingLastPathComponent()
            .appendingPathComponent(".\(app.lastPathComponent).\(token.uuidString).bak", isDirectory: true)
    }
}
