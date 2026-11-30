import AppKit
import WebKit

@main enum DownloadHistoryClearTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = HistoryClearTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-history-clear-" + UUID().uuidString)
        var manager: DownloadManager?
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]),
                  let source = URL(string: "http://127.0.0.1:\(port)/range?case=history-clear") else {
                throw TestFailure(description: "Loopback port required")
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let database = folder.appendingPathComponent("profile/test.sqlite")
            let completedFile = folder.appendingPathComponent("completed.bin")
            let completedBytes = Data([0, 1, 2, 127, 128, 254, 255, 10])
            try completedBytes.write(to: completedFile)
            let terminalRecords = [
                DownloadHistoryRecord(filename: "completed.bin", destinationURL: completedFile,
                    receivedBytes: Int64(completedBytes.count), totalBytes: Int64(completedBytes.count), status: "completed"),
                DownloadHistoryRecord(filename: "cancelled.bin", status: "cancelled"),
                DownloadHistoryRecord(filename: "failed.bin", status: "failed")
            ]
            let terminalIDs = Set(terminalRecords.map(\.id))
            var store: CoreStore? = CoreStore(databaseURL: database)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(terminalRecords))
            let seeded = try await store!.execute(["op": "download_history_save", "downloads": json])
            try require(!seeded.downloadHistoryDamaged && seeded.downloads.count == 3, "Terminal fixture must persist intact")

            let dataStore = WKWebsiteDataStore.nonPersistent()
            let config = WKWebViewConfiguration()
            config.websiteDataStore = dataStore
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFront(nil)
            defer { window.contentView = nil; window.close() }
            let pausedDestination = folder.appendingPathComponent("paused.bin")
            let activeDestination = folder.appendingPathComponent("active.bin")
            var destinations = [pausedDestination, activeDestination]
            manager = DownloadManager(websiteDataStore: dataStore, historyStore: store,
                recoveryDirectory: store!.downloadRecoveryDirectory) { _, _, completion in
                completion(destinations.isEmpty ? nil : destinations.removeFirst())
            }
            manager!.restoreHistory(seeded.downloads, damaged: seeded.downloadHistoryDamaged)
            try require(Set(manager!.items.map { $0.status.rawValue }) == Set(["completed", "cancelled", "failed"]),
                "Mixed list must begin with the three actual terminal statuses")

            view.startDownload(using: URLRequest(url: source)) { manager?.adopt($0, from: view) }
            try await wait("First native download starts receiving bytes") {
                manager?.items.contains { $0.status == .downloading && $0.receivedBytes >= 65536 } == true
            }
            guard let pausedID = manager!.items.first(where: { $0.status == .downloading })?.id else {
                throw TestFailure(description: "Missing first native download")
            }
            manager!.pause(pausedID)
            try await wait("First native download becomes resumable and paused") {
                manager?.items.first(where: { $0.id == pausedID }).map { $0.status == .paused && $0.canResume } == true
                    && manager?.hasPendingTransfers == false
            }
            let pausedBytes = manager!.items.first(where: { $0.id == pausedID })!.receivedBytes
            let pausedSnapshot = try await store!.execute(["op": "snapshot"])
            guard let pausedKey = pausedSnapshot.downloads.first(where: { $0.id == pausedID })?.resumeKey else {
                throw TestFailure(description: "Paused native recovery must have a durable sidecar key")
            }
            view.startDownload(using: URLRequest(url: source)) { manager?.adopt($0, from: view) }
            try await wait("Second native download remains active in the mixed list") {
                manager?.items.contains { $0.id != pausedID && $0.status == .downloading && $0.receivedBytes >= 65536 } == true
            }
            guard let active = manager!.items.first(where: { $0.status == .downloading }) else {
                throw TestFailure(description: "Missing active native download")
            }
            let retainedIDs = Set([pausedID, active.id])
            try require(manager!.items.count == 5 && manager!.activeCount == 1 && manager!.hasPendingTransfers,
                "Clear must exercise terminal, paused, and active rows together")

            // Removing a live/paused row, deleting user files, or omitting the
            // durable clear should each fail a different check below.
            manager!.clearFinished()
            try require(Set(manager!.items.map(\.id)) == retainedIDs, "Clear removes every terminal row and retains both native row IDs")
            try require(manager!.items.first(where: { $0.id == active.id })?.status == .downloading
                && manager!.activeCount == 1 && manager!.hasPendingTransfers, "Clear must retain the active native writer")
            try require(manager!.items.first(where: { $0.id == pausedID }).map {
                $0.status == .paused && $0.canResume && $0.receivedBytes == pausedBytes
            } == true, "Clear preserves paused native recovery and its progress")
            try require(try Data(contentsOf: completedFile) == completedBytes, "Clear must preserve exact completed user file bytes")
            let cleared = try await store!.execute(["op": "snapshot"])
            try require(Set(cleared.downloads.map(\.id)) == retainedIDs && !cleared.downloadHistoryDamaged,
                "Cleared terminal metadata must be absent from SQLite before shutdown")
            try require(cleared.downloads.first(where: { $0.id == pausedID })?.resumeKey == pausedKey,
                "Clear must keep the original paused sidecar reference")
            try await wait("The retained native writer advances after clear") {
                (manager?.items.first(where: { $0.id == active.id })?.receivedBytes ?? 0) > active.receivedBytes
            }
            print("PASS: clear removes completed/cancelled/failed rows while preserving active writer, paused recovery, and exact user file")

            // Quiesce before reopening: an unfinished row restored as failed
            // must never be mistaken for preservation of an active download.
            var stopped = false
            manager!.pauseAll { stopped = true }
            try await wait("Native writer safely pauses or completes before restart") { stopped }
            let settled = try await store!.execute(["op": "snapshot"])
            guard let settledActive = settled.downloads.first(where: { $0.id == active.id }) else {
                throw TestFailure(description: "Retained active row disappeared during shutdown")
            }
            try require(settledActive.status == "paused" || settledActive.status == "completed",
                "Restart fixture must contain no unfinished row that restore would convert to failed")
            try require(settled.downloads.first(where: { $0.id == pausedID })?.status == "paused"
                && settled.downloads.first(where: { $0.id == pausedID })?.resumeKey == pausedKey,
                "Original paused row stays resumable through shutdown")
            weak var previousManager = manager
            manager = nil
            try await wait("Previous manager releases after native quiescence") { previousManager == nil }
            weak var previousStore = store
            store = nil
            try await wait("Previous CoreStore closes before database reopen") { previousStore == nil }

            store = CoreStore(databaseURL: database)
            let reopened = try await store!.execute(["op": "snapshot"])
            try require(!reopened.downloadHistoryDamaged && Set(reopened.downloads.map(\.id)) == retainedIDs
                && terminalIDs.isDisjoint(with: reopened.downloads.map(\.id)), "Cleared metadata must stay gone after actual database reopen")
            manager = DownloadManager(websiteDataStore: WKWebsiteDataStore.nonPersistent(), historyStore: store,
                recoveryDirectory: store!.downloadRecoveryDirectory)
            manager!.restoreHistory(reopened.downloads, damaged: reopened.downloadHistoryDamaged)
            try require(Set(manager!.items.map(\.id)) == retainedIDs && !manager!.hasPendingTransfers,
                "Fresh manager restores exactly the retained rows without network activity")
            try require(manager!.items.first(where: { $0.id == pausedID }).map {
                $0.status == .paused && $0.canResume && $0.receivedBytes == pausedBytes
            } == true, "Original paused recovery must remain usable after clear and restart")
            try require(manager!.items.first(where: { $0.id == active.id })?.status.rawValue == settledActive.status,
                "Quiesced active row must restore its real status without conversion to failed")
            try require(try Data(contentsOf: completedFile) == completedBytes, "Restart must preserve exact completed user file bytes")
            try require(!FileManager.default.fileExists(atPath: pausedDestination.path), "Paused partial must not become a published destination")
            print("PASS: a new CoreStore and DownloadManager retain cleared history and original paused recovery")
            manager!.cancelAll {}
            _ = try await store!.execute(["op": "snapshot"])
            manager = nil
            store = nil
            try FileManager.default.removeItem(at: folder)
            NSApp.terminate(nil)
        } catch {
            if let manager {
                var stopped = false
                manager.cancelAll { stopped = true }
                try? await wait("Failed fixture cleanup waits for native writers") { stopped }
            }
            reportTestFailure(error)
        }
    }

    @MainActor private static func wait(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try require(predicate(), message)
    }
}

@MainActor private final class HistoryClearTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await DownloadHistoryClearTests.runChecks() } }
}
