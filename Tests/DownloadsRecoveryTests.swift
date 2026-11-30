import AppKit
import WebKit

@main enum DownloadsRecoveryTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = RecoveryTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    @MainActor fileprivate static func runChecks() async {
        do {
            guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else { throw TestFailure(description: "Loopback port required") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-recovery-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let dataStore = WKWebsiteDataStore.nonPersistent()
            let config = WKWebViewConfiguration()
            config.websiteDataStore = dataStore
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFront(nil)
            defer { window.contentView = nil; window.close() }
            let destination = folder.appendingPathComponent("continued.bin")
            let downloads = DownloadManager(websiteDataStore: dataStore) { _, _, completion in completion(destination) }
            let source = URL(string: "http://127.0.0.1:\(port)/range?case=same-manager")!
            view.startDownload(using: URLRequest(url: source)) { downloads.adopt($0, from: view) }
            try await wait("Download receives its first bytes") { (downloads.items.first?.receivedBytes ?? 0) >= 65536 }
            guard let id = downloads.items.first?.id else { throw TestFailure(description: "Missing transfer") }
            downloads.pause(id)
            try await wait("Pausing must stop the native writer and enter paused state") { downloads.items.first.map { String(describing: $0.status) == "paused" } == true }
            try require(downloads.activeCount == 0 && !FileManager.default.fileExists(atPath: destination.path), "Pausing must not publish the incomplete destination")
            let stoppedBytes = downloads.items.first?.receivedBytes
            try await Task.sleep(for: .milliseconds(150))
            try require(downloads.items.first?.receivedBytes == stoppedBytes, "Paused progress must remain stationary")
            downloads.resume(id)
            try await wait("Native resume must complete") { downloads.items.first?.status == .completed }
            try require(downloads.items.count == 1 && downloads.items.first?.id == id, "Resume must reuse the existing download row")
            let payload = Data((0...255).map(UInt8.init)).repeatedRecovery(32768)
            try require(try Data(contentsOf: destination) == payload, "Resume must preserve the exact response bytes")
            print("PASS: real pause/resume keeps one row and exact downloaded bytes")
            try require(downloads.items.first?.receivedBytes == Int64(payload.count), "Resumed native progress must normalize to actual file size")
            downloads.clearFinished()
            try require(downloads.items.isEmpty && FileManager.default.fileExists(atPath: destination.path), "Clearing history preserves completed user files")

            let profile = folder.appendingPathComponent("profile", isDirectory: true)
            let store = CoreStore(databaseURL: profile.appendingPathComponent("test.sqlite"))
            let restored = try await store.execute(["op": "snapshot"])
            let durableDestination = folder.appendingPathComponent("durable.bin")
            var first: DownloadManager? = DownloadManager(websiteDataStore: dataStore, historyStore: store,
                recoveryDirectory: store.downloadRecoveryDirectory) { _, _, completion in completion(durableDestination) }
            first!.restoreHistory(restored.downloads, damaged: restored.downloadHistoryDamaged)
            view.startDownload(using: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/range?case=durable")!)) { first?.adopt($0, from: view) }
            try await wait("Durable download starts") { (first?.items.first?.receivedBytes ?? 0) >= 65536 }
            let durableID = first!.items[0].id
            var pausedAll = false
            first!.pauseAll { pausedAll = true }
            try await wait("Graceful quit must wait for pause metadata") { pausedAll }
            let persisted = try await store.execute(["op": "snapshot"])
            try require(persisted.downloads.first?.status == "paused" && persisted.downloads.first?.resumeKey != nil, "Paused row and opaque sidecar key persist in SQLite")
            weak var releasedManager = first
            first = nil
            try await wait("Old manager must release after pause") { releasedManager == nil }
            let fresh = DownloadManager(websiteDataStore: WKWebsiteDataStore.nonPersistent(), historyStore: store,
                recoveryDirectory: store.downloadRecoveryDirectory) { _, _, completion in completion(durableDestination) }
            let oldRecords = (1...199).map { number in
                DownloadHistoryRecord(filename: "old-\(number).bin", status: "completed", updatedAt: Double(number))
            }
            let boundedJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(persisted.downloads + oldRecords))
            let bounded = try await store.execute(["op": "download_history_save", "downloads": boundedJSON])
            fresh.restoreHistory(bounded.downloads, damaged: false)
            try require(fresh.items.first?.status == .paused && fresh.items.first?.canResume == true && !fresh.hasPendingTransfers, "Restore must expose Resume without starting network")
            try await Task.sleep(for: .milliseconds(100))
            try require(!FileManager.default.fileExists(atPath: durableDestination.path), "Restore must not publish incomplete data")
            view.startDownload(using: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/range?case=bounded")!)) { fresh.adopt($0, from: view) }
            try await wait("Incoming transfer reserves a bounded history row") { fresh.items.first?.id != durableID && fresh.hasPendingTransfers }
            let boundedID = fresh.items[0].id
            try require(fresh.items.count == 200 && fresh.items.contains { $0.id == durableID && $0.canResume }, "History cap must evict terminal rows before paused recoverable files")
            fresh.cancel(boundedID)
            try await wait("Bounded history transfer stops") { !fresh.hasPendingTransfers }
            fresh.resume(durableID)
            try await wait("Fresh manager resume completes") { fresh.items.first(where: { $0.id == durableID })?.status == .completed }
            try require(try Data(contentsOf: durableDestination) == payload, "Persistent resume must preserve exact bytes")
            let completed = try await store.execute(["op": "snapshot"])
            try require(completed.downloads.first?.id == durableID && completed.downloads.first?.status == "completed" && completed.downloads.first?.resumeKey == nil && completed.downloads.count == 200, "Completion clears durable recovery key and retains row ID")
            let sidecars = try FileManager.default.contentsOfDirectory(at: store.downloadRecoveryDirectory!, includingPropertiesForKeys: nil)
            try require(sidecars.isEmpty, "Completion must remove protected resume sidecar")
            print("PASS: quit pause, SQLite restore and fresh-manager resume keep exact file and release old manager")

            // Corrupt history must remain recoverable rather than silently truncating rows.
            var extra = completed.downloads[0]
            extra.id = UUID().uuidString
            extra.filename = "old.bin"
            let rows = try JSONSerialization.jsonObject(with: JSONEncoder().encode([extra, completed.downloads[0]]))
            _ = try await store.execute(["op": "download_history_save", "downloads": rows])
            let damaged = DownloadManager(websiteDataStore: dataStore, historyStore: store,
                recoveryDirectory: store.downloadRecoveryDirectory)
            damaged.restoreHistory([completed.downloads[0]], damaged: true)
            let untouched = try await store.execute(["op": "snapshot"])
            try require(untouched.downloads.count == 2, "Damaged subset restore must not overwrite original history")
            damaged.retryHistorySaving()
            try await wait("History retry reloads unseen rows") { damaged.items.count == 2 && damaged.historyError == nil }
            print("PASS: damaged history restore preserves original rows and retry rereads metadata")

            let brokenDestination = folder.appendingPathComponent("interrupted.bin")
            let interrupted = DownloadManager(websiteDataStore: dataStore) { _, _, completion in completion(brokenDestination) }
            view.startDownload(using: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/broken")!)) { interrupted.adopt($0, from: view) }
            try await wait("Connection interruption becomes resumable failure") { interrupted.items.first?.status == .failed && !interrupted.hasPendingTransfers }
            try require(interrupted.items.first?.canResume == true, "Connection interruption should retain native recovery")
            interrupted.resume(interrupted.items[0].id)
            try await wait("Failed download resumes") { interrupted.items.first?.status == .completed }
            try require(try Data(contentsOf: brokenDestination) == payload, "Interrupted response resumes without corruption")
            print("PASS: connection failure resumes the original native download")

            let retryDestination = folder.appendingPathComponent("retry.bin")
            let retrying = DownloadManager(websiteDataStore: dataStore) { _, _, completion in completion(retryDestination) }
            view.startDownload(using: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/no-validators")!)) { retrying.adopt($0, from: view) }
            try await wait("Nonresumable server starts") { (retrying.items.first?.receivedBytes ?? 0) >= 65536 }
            let retryID = retrying.items[0].id
            retrying.pause(retryID)
            try await wait("Unsupported pause offers fresh retry") { retrying.items.first?.status == .failed && !retrying.hasPendingTransfers }
            try require(retrying.items[0].canRetry && !retrying.items[0].canResume, "No fake Resume when WebKit returns no resume data")
            try require(try partials(in: folder).isEmpty, "Unsupported resume removes incomplete scratch")
            retrying.retry(retryID)
            try await wait("Fresh GET retry completes") { retrying.items.first?.status == .completed }
            try require(retrying.items.count == 1 && retrying.items[0].id == retryID, "Retry reuses original history row")
            try require(try Data(contentsOf: retryDestination) == payload, "Fresh retry stores exact payload")
            print("PASS: unsupported resume cleans partial and offers working fresh retry")

            let changedDestination = folder.appendingPathComponent("changed.bin")
            let changed = DownloadManager(websiteDataStore: dataStore) { _, _, completion in completion(changedDestination) }
            view.startDownload(using: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/range?case=changed")!)) { changed.adopt($0, from: view) }
            try await wait("Tamper fixture starts") { (changed.items.first?.receivedBytes ?? 0) >= 65536 }
            let changedID = changed.items[0].id
            changed.pause(changedID)
            try await wait("Tamper fixture pauses") { changed.items[0].status == .paused }
            let partial = try partials(in: folder).first!
            let handle = try FileHandle(forWritingTo: partial)
            try handle.write(contentsOf: Data([255, 254, 253, 252])); try handle.close()
            changed.resume(changedID)
            try require(changed.items[0].status == .failed && !changed.hasPendingTransfers && !changed.items[0].canResume, "Changed same-length scratch must be rejected before native resume")
            try require(!FileManager.default.fileExists(atPath: changedDestination.path) && (try partials(in: folder)).isEmpty, "Tampered owned scratch is discarded without creating destination")
            print("PASS: same-length tamper is rejected before WebKit writes")

            let cancelDestination = folder.appendingPathComponent("cancel.bin")
            var cancellation: DownloadManager? = DownloadManager(websiteDataStore: dataStore) { _, _, completion in completion(cancelDestination) }
            view.startDownload(using: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/range?case=cancel")!)) { cancellation?.adopt($0, from: view) }
            try await wait("Cancel fixture starts") { (cancellation?.items.first?.receivedBytes ?? 0) >= 65536 }
            cancellation!.cancel(cancellation!.items[0].id)
            try require(cancellation!.hasPendingTransfers, "Cancel must expose still-stopping native writer until callback")
            var cancelledAll = false
            cancellation!.cancelAll { cancelledAll = true }
            try await wait("Cancel-all must await already-cancelled native transfer") { cancelledAll }
            weak var releasedCancellation = cancellation
            cancellation = nil
            try await wait("Cancelled manager releases") { releasedCancellation == nil }
            try require(try partials(in: folder).isEmpty, "Cancel and immediate close leave no partial files")
            print("PASS: cancel then close waits for writer cleanup and releases manager")

            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }
    private static func partials(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".aer-download-") }
    }
    @MainActor private static func wait(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try require(predicate(), message)
    }
}
private extension Data {
    func repeatedRecovery(_ count: Int) -> Data { var result=Data(); for _ in 0..<count { result.append(self) }; return result }
}
@MainActor private final class RecoveryTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await DownloadsRecoveryTests.runChecks() } }
}
