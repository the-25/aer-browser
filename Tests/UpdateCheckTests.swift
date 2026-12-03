import Foundation

@main enum UpdateCheckTests {
    static func main() {
        do {
            try checkVersions()
            try checkManifest()
            try checkImage()
            try checkAutomaticSchedule()
            print("PASS: Update versions, manifest, compatibility, DMG size and SHA-256, 24-hour schedule")
        } catch {
            reportTestFailure(error)
        }
    }

    private static func checkVersions() throws {
        try require(UpdateCheck.compareVersions("0.1.10", "0.1.9") == .orderedDescending)
        try require(UpdateCheck.compareVersions("0.2.0", "0.1.99") == .orderedDescending)
        try require(UpdateCheck.compareVersions("0.1.9", "0.1.10") == .orderedAscending)
        try require(UpdateCheck.compareVersions("14.0", "14.0.0") == .orderedSame)
        try require(UpdateCheck.compareVersions("0.1.1", "0.1.1") == .orderedSame)
        try require(UpdateCheck.compareVersions("0..1", "0.1") == nil)
    }

    private static func checkManifest() throws {
        let update = try manifest()
        try require(update.version == "9.9.9" && update.date == "2026-12-01")
        try require(update.dmgUrl.absoluteString == "https://aer-browser.pages.dev/download/aer-9.9.9.dmg")
        try require(update.size == 3 && update.sha256 == checksum)
        try require(update.architecture == "arm64" && update.minimumMacOS == "14.0")
        try update.validateCompatibility(architecture: "arm64", macOS: "14.0.0")
        try requireRejection(.architecture) {
            try manifest(architecture: "x86_64").validateCompatibility(architecture: "arm64", macOS: "14.0")
        }
        try requireRejection(.minimumMacOS) {
            try manifest(minimumMacOS: "14.1").validateCompatibility(architecture: "arm64", macOS: "14.0.0")
        }
        try requireRejection(.invalidManifest) { _ = try manifest(sha256: "invalid") }
        try requireRejection(.invalidManifest) { _ = try manifest(dmgUrl: "http://example.com/aer.dmg") }
    }

    private static func checkImage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("aer.dmg")
        try Data("abc".utf8).write(to: image)
        try manifest().validateImage(at: image)
        try requireRejection(.imageSize) { try manifest(size: 2).validateImage(at: image) }
        try requireRejection(.imageChecksum) {
            try manifest(sha256: String(repeating: "0", count: 64)).validateImage(at: image)
        }
    }

    private static func checkAutomaticSchedule() throws {
        let suite = "aer.update-test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure(description: "Could not create update test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try require(UpdateCheck.beginAutomaticCheck(defaults: defaults, now: start))
        try require(!UpdateCheck.beginAutomaticCheck(defaults: defaults, now: start.addingTimeInterval(86_399)))
        try require(UpdateCheck.beginAutomaticCheck(defaults: defaults, now: start.addingTimeInterval(86_400)))
    }

    private static let checksum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    private static func manifest(
        sha256: String = checksum, size: Int = 3, architecture: String = "arm64",
        minimumMacOS: String = "14.0", dmgUrl: String = "https://aer-browser.pages.dev/download/aer-9.9.9.dmg"
    ) throws -> UpdateManifest {
        let data = Data("""
        {
            "version": "9.9.9", "date": "2026-12-01", "dmgUrl": "\(dmgUrl)",
            "sha256": "\(sha256)", "size": \(size), "minimumMacOS": "\(minimumMacOS)",
            "architecture": "\(architecture)", "platform": "Apple Silicon"
        }
        """.utf8)
        return try UpdateCheck.decodeManifest(data, allowsLoopbackHTTP: false)
    }

    private static func requireRejection(_ expected: UpdateError, _ operation: () throws -> Void) throws {
        do {
            try operation()
            throw TestFailure(description: "Expected update rejection: \(expected)")
        } catch let error as UpdateError {
            try require(error == expected, "Expected \(expected), got \(error)")
        }
    }
}
