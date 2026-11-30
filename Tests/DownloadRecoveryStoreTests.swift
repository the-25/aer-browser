import Darwin
import Foundation

@main enum DownloadRecoveryStoreTests {
    static func main() {
        do {
            try roundTripAndPermissions()
            try unchangedSnapshotDetectsSameSizeEdits()
            try replacementSymlinksNeverReachForeignFiles()
            try destinationConsentDoesNotSurviveChanges()
            try envelopeIdentityAndKeysAreValidated()
            try malformedAndOversizedEnvelopesAreRejected()
            try nonregularAndMissingPartialsCannotResume()
            try memoryOnlyMarkersCleanOnlyTheirOwnIdentity()
            print("PASS: download recovery sidecars, snapshots, and cleanup preserve file ownership")
        } catch { reportTestFailure(error) }
    }

    private static func roundTripAndPermissions() throws {
        try withFixture { fixture in
            var state = try fixture.makeState()
            try require(try state.partialIsUnchanged(), "A stopped, unchanged partial must validate")
            try require(try state.destinationIsUnchanged(), "The initially approved destination must validate")
            try fixture.store.save(state)
            let loaded = try fixture.load(state)
            try require(loaded.id == state.id && loaded.key == state.key, "Envelope identity must round-trip")
            try require(loaded.partialURL == state.partialURL && loaded.destinationURL == state.destinationURL,
                        "Recovery must retain the original partial and destination paths")
            try require(loaded.partialSnapshot == state.partialSnapshot && loaded.destinationSnapshot == state.destinationSnapshot,
                        "Recovery must retain both original filesystem snapshots")
            try require(loaded.resumeData == state.resumeData, "Opaque resume bytes must round-trip exactly")
            let directory = try DownloadFileSnapshot.read(fixture.store.directoryURL)
            let sidecar = try DownloadFileSnapshot.read(fixture.sidecar(state.key))
            try require(directory?.isDirectory == true && directory?.owner == geteuid(), "Recovery directory must belong to the current user")
            try require(directory.map { $0.mode & 0o777 } == 0o700, "Recovery directory must be owner-only (0700)")
            try require(sidecar?.isRegular == true && sidecar?.owner == geteuid(), "Resume envelope must be an owned regular file")
            try require(sidecar.map { $0.mode & 0o777 } == 0o600, "Opaque resume bytes must be owner-only (0600)")

            state.resumeData = Data([0, 1, 254, 255, 7])
            try fixture.store.save(state)
            try require(try fixture.load(state).resumeData == state.resumeData, "Saving again must replace the entire envelope")
            let files = try FileManager.default.contentsOfDirectory(atPath: fixture.store.directoryURL.path)
            try require(files == [state.key + ".resume"], "Atomic saves must leave no temporary sidecars")
            fixture.store.remove(key: state.key)
            try require(try DownloadFileSnapshot.read(fixture.sidecar(state.key)) == nil, "Removing a sidecar must remove its key")
            try require(try state.partialIsUnchanged(), "Removing metadata must not remove the user's partial")
            try require(try state.destinationIsUnchanged(), "Removing metadata must not touch the user's destination")
        }
    }

    private static func unchangedSnapshotDetectsSameSizeEdits() throws {
        try withFixture { fixture in
            let state = try fixture.makeState()
            let before = try fixture.snapshot(state.partialURL)
            try fixture.overwriteInPlace(state.partialURL, with: Data(repeating: 0x5a, count: Int(before.size)))
            let after = try fixture.snapshot(state.partialURL)
            try require(after.size == before.size && after.sameIdentity(as: before), "Tamper fixture must preserve size and inode")
            try require(!(try state.partialIsUnchanged()), "Same-size edits must invalidate native resume")
            try require(try state.destinationIsUnchanged(), "Partial edits must not change the destination snapshot")
        }
    }

    private static func replacementSymlinksNeverReachForeignFiles() throws {
        try withFixture { fixture in
            let state = try fixture.makeState()
            let foreign = fixture.root.appendingPathComponent("foreign-payload.bin")
            let sentinel = Data("foreign bytes must survive".utf8)
            try sentinel.write(to: foreign)
            try FileManager.default.moveItem(at: state.partialURL, to: fixture.root.appendingPathComponent("held-partial"))
            try FileManager.default.createSymbolicLink(at: state.partialURL, withDestinationURL: foreign)
            try require(!(try state.partialIsUnchanged()), "A symlink replacing the paused partial must never resume")
            state.removeOwnedPartial()
            try require(try Data(contentsOf: foreign) == sentinel, "Cleanup must never follow a replacement partial symlink")
            try require(try DownloadFileSnapshot.read(state.partialURL) != nil, "Cleanup must leave a foreign replacement link untouched")

            try fixture.store.save(state)
            let sidecar = fixture.sidecar(state.key)
            try FileManager.default.moveItem(at: sidecar, to: fixture.root.appendingPathComponent("held-envelope"))
            try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: foreign)
            try expectRejection("Loading an envelope must refuse a leaf symlink") { _ = try fixture.load(state) }
            fixture.store.remove(key: state.key)
            try require(try Data(contentsOf: foreign) == sentinel, "Removing an envelope link must preserve its foreign target")

            let foreignDirectory = fixture.root.appendingPathComponent("foreign-directory", isDirectory: true)
            let linkedDirectory = fixture.root.appendingPathComponent("linked-recovery", isDirectory: true)
            try FileManager.default.createDirectory(at: foreignDirectory, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: foreignDirectory)
            let linkedStore = DownloadRecoveryStore(directoryURL: linkedDirectory)
            try expectRejection("A recovery directory must itself be a real owned directory") { try linkedStore.save(state) }
            try require(try FileManager.default.contentsOfDirectory(atPath: foreignDirectory.path).isEmpty,
                        "Saving through a linked recovery directory must not write foreign files")
        }
    }

    private static func destinationConsentDoesNotSurviveChanges() throws {
        try withFixture { fixture in
            let existing = try fixture.makeState()
            let before = try fixture.snapshot(existing.destinationURL)
            try fixture.overwriteInPlace(existing.destinationURL, with: Data(repeating: 0x71, count: Int(before.size)))
            try require(!(try existing.destinationIsUnchanged()), "An edited overwrite target must require fresh save consent")
            try require(try existing.partialIsUnchanged(), "Changing the destination must not mutate the stopped partial")

            let absent = try fixture.makeState(existingDestination: false)
            try require(try absent.destinationIsUnchanged(), "A destination absent at selection must initially validate")
            let laterFile = Data("created after the save choice".utf8)
            try laterFile.write(to: absent.destinationURL)
            try require(!(try absent.destinationIsUnchanged()), "A newly created destination must not inherit overwrite consent")
            absent.removeOwnedPartial()
            try require(try Data(contentsOf: absent.destinationURL) == laterFile, "Discarding a partial must preserve a changed destination")

            let removed = try fixture.makeState()
            try FileManager.default.removeItem(at: removed.destinationURL)
            try require(!(try removed.destinationIsUnchanged()), "Removing an approved existing target must invalidate its snapshot")
        }
    }

    private static func envelopeIdentityAndKeysAreValidated() throws {
        try withFixture { fixture in
            let state = try fixture.makeState()
            try fixture.store.save(state)
            try expectRejection("A sidecar must not be adopted by another history row") {
                _ = try fixture.store.load(key: state.key, expectedID: UUID().uuidString, expectedDestination: state.destinationURL)
            }
            try expectRejection("A sidecar must remain bound to the selected destination") {
                _ = try fixture.store.load(key: state.key, expectedID: state.id,
                                           expectedDestination: state.destinationURL.appendingPathExtension("different"))
            }
            let otherKey = UUID().uuidString
            try FileManager.default.copyItem(at: fixture.sidecar(state.key), to: fixture.sidecar(otherKey))
            try expectRejection("Copying an envelope under another UUID must not change its internal key") {
                _ = try fixture.store.load(key: otherKey, expectedID: state.id, expectedDestination: state.destinationURL)
            }
            for key in ["", "../outside", "not-a-uuid", state.key + "/../outside", "/tmp/foreign"] {
                try expectRejection("Malformed or traversing keys must not be loaded: \(key)") {
                    _ = try fixture.store.load(key: key, expectedID: state.id, expectedDestination: state.destinationURL)
                }
                var invalid = state
                invalid.key = key
                try expectRejection("Malformed or traversing keys must not be saved: \(key)") { try fixture.store.save(invalid) }
                fixture.store.remove(key: key)
            }
            try require(try fixture.load(state).resumeData == state.resumeData, "Rejected identities and keys must preserve the valid envelope")
        }
    }

    private static func malformedAndOversizedEnvelopesAreRejected() throws {
        try withFixture { fixture in
            let state = try fixture.makeState()
            try fixture.store.save(state)
            var oversized = state
            oversized.resumeData = Data(repeating: 0x41, count: 524_289)
            try expectRejection("Resume payloads beyond the bounded envelope limit must fail") { try fixture.store.save(oversized) }
            try require(try fixture.load(state).resumeData == state.resumeData, "Rejected saves must preserve the previous envelope")

            try Data("this is not a recovery envelope".utf8).write(to: fixture.sidecar(state.key))
            try expectRejection("Malformed JSON sidecars must fail without being trusted") { _ = try fixture.load(state) }
            try Data().write(to: fixture.sidecar(state.key))
            try expectRejection("Empty sidecars must be rejected") { _ = try fixture.load(state) }
            try Data(repeating: 0x20, count: 1_048_577).write(to: fixture.sidecar(state.key))
            try expectRejection("Oversized sidecars must be rejected before decoding") { _ = try fixture.load(state) }

            var invalidPath = state
            invalidPath.partialURL = fixture.root.appendingPathComponent("outside-selected-folder.partial")
            try expectRejection("Saving must reject a partial outside the chosen destination directory") { try fixture.store.save(invalidPath) }
            try JSONEncoder().encode(invalidPath).write(to: fixture.sidecar(state.key))
            try expectRejection("Loading must also reject invalid paths in an externally changed envelope") { _ = try fixture.load(state) }
            try require(try state.partialIsUnchanged(), "Rejecting corrupt sidecars must preserve the original partial")
            try require(try state.destinationIsUnchanged(), "Rejecting corrupt sidecars must preserve the approved target")
        }
    }

    private static func nonregularAndMissingPartialsCannotResume() throws {
        try withFixture { fixture in
            var directoryState = try fixture.makeState()
            try FileManager.default.moveItem(at: directoryState.partialURL, to: fixture.root.appendingPathComponent("held-directory-partial"))
            try FileManager.default.createDirectory(at: directoryState.partialURL, withIntermediateDirectories: false)
            directoryState.partialSnapshot = try fixture.snapshot(directoryState.partialURL)
            try require(!(try directoryState.partialIsUnchanged()), "Even an unchanged directory snapshot must never qualify as a partial")
            directoryState.removeOwnedPartial()
            try require(try DownloadFileSnapshot.read(directoryState.partialURL)?.isDirectory == true,
                        "Cleanup must not remove a nonregular partial path")

            let missing = try fixture.makeState()
            try FileManager.default.removeItem(at: missing.partialURL)
            try require(!(try missing.partialIsUnchanged()), "Missing paused partials must fail before native resume can recreate them")
            missing.removeOwnedPartial()
            try require(try DownloadFileSnapshot.read(missing.partialURL) == nil, "Cleanup must not recreate missing partials")

            let fifoKey = UUID().uuidString
            try fixture.store.save(try fixture.makeState())
            try require(mkfifo(fixture.sidecar(fifoKey).path, mode_t(0o600)) == 0, "FIFO sidecar fixture must be created")
            try expectRejection("A FIFO envelope must be rejected without waiting for a writer") {
                _ = try fixture.store.load(key: fifoKey, expectedID: missing.id, expectedDestination: missing.destinationURL)
            }
        }
    }

    private static func memoryOnlyMarkersCleanOnlyTheirOwnIdentity() throws {
        try withFixture { fixture in
            let marker = try fixture.makeState(resumeData: nil)
            try require(marker.resumeData == nil, "The memory-only cleanup marker must contain no native resume bytes")
            let before = try fixture.snapshot(marker.partialURL)
            try fixture.overwriteInPlace(marker.partialURL, with: Data("writer advanced after the first snapshot".utf8))
            try require(try fixture.snapshot(marker.partialURL).sameIdentity(as: before), "Writer fixture must keep its original file identity")
            marker.removeOwnedPartial()
            try require(try DownloadFileSnapshot.read(marker.partialURL) == nil,
                        "A memory-only marker must discard its own stopped scratch even after size and timestamps change")
            try require(try marker.destinationIsUnchanged(), "Memory-only cleanup must preserve the user's destination")

            let replaced = try fixture.makeState(resumeData: nil)
            try FileManager.default.moveItem(at: replaced.partialURL, to: fixture.root.appendingPathComponent("held-owned-partial"))
            let foreignBytes = Data("a different file now owns this path".utf8)
            try foreignBytes.write(to: replaced.partialURL)
            try require(!(try fixture.snapshot(replaced.partialURL).sameIdentity(as: fixture.snapshotValue(replaced.partialSnapshot))),
                        "Replacement fixture must have a different live inode")
            replaced.removeOwnedPartial()
            try require(try Data(contentsOf: replaced.partialURL) == foreignBytes,
                        "A memory-only marker must not delete a different regular file at its old path")
            try require(try DownloadFileSnapshot.read(fixture.store.directoryURL) == nil,
                        "Keeping cleanup markers in memory must not create a recovery directory or sidecar")
        }
    }

    private static func expectRejection(_ message: String, _ body: () throws -> Void) throws {
        var rejected = false
        do { try body() } catch { rejected = true }
        try require(rejected, message)
    }

    private static func withFixture(_ body: (RecoveryStoreFixture) throws -> Void) throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try body(fixture)
    }
}

private struct RecoveryStoreFixture {
    let root: URL
    let store: DownloadRecoveryStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-recovery-store-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        store = DownloadRecoveryStore(directoryURL: root.appendingPathComponent("Recovery", isDirectory: true))
    }

    func makeState(existingDestination: Bool = true, resumeData: Data? = Data([0, 255, 1, 128, 42])) throws -> DownloadRecoveryState {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let destination = folder.appendingPathComponent("selected.bin")
        let partial = folder.appendingPathComponent(".aer-download-" + UUID().uuidString + ".partial")
        if existingDestination { try Data("original approved destination".utf8).write(to: destination) }
        try Data("paused partial response bytes".utf8).write(to: partial)
        return DownloadRecoveryState(id: UUID().uuidString, key: UUID().uuidString,
                                     partialURL: partial, destinationURL: destination,
                                     destinationSnapshot: try DownloadFileSnapshot.read(destination),
                                     partialSnapshot: try snapshot(partial), resumeData: resumeData)
    }

    func sidecar(_ key: String) -> URL { store.directoryURL.appendingPathComponent(key + ".resume") }
    func load(_ state: DownloadRecoveryState) throws -> DownloadRecoveryState {
        try store.load(key: state.key, expectedID: state.id, expectedDestination: state.destinationURL)
    }
    func snapshot(_ url: URL) throws -> DownloadFileSnapshot {
        try snapshotValue(DownloadFileSnapshot.read(url))
    }
    func snapshotValue(_ snapshot: DownloadFileSnapshot?) throws -> DownloadFileSnapshot {
        guard let snapshot else { throw TestFailure(description: "Expected fixture file snapshot") }
        return snapshot
    }
    func overwriteInPlace(_ url: URL, with bytes: Data) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: bytes)
        try file.synchronize()
        // Make detection deterministic even on filesystems with coarse clocks.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 5)], ofItemAtPath: url.path)
    }
}
