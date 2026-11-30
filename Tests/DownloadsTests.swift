import AppKit
import Foundation
import WebKit
import Darwin

@main struct DownloadsTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
            throw TestFailure(description: "Download tests require the local fixture port")
        }
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-download-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dataStore = WKWebsiteDataStore.nonPersistent()
        var nextDestination: URL? = folder.appendingPathComponent("attachment.bin")
        let downloads = DownloadManager(websiteDataStore: dataStore) { _, _, completion in completion(nextDestination) }
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("browser.sqlite3")),
                                 websiteDataStore: dataStore, downloadManager: downloads)
        await model.restore()
        let source = URL(string: "http://127.0.0.1:\(port)/")!
        try require(downloads.lastStartedDownloadID == nil, "No download arrival animates before choosing a save location")
        model.navigate(source)
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Missing source WebView") }
        try await wait { view.title == "Download source" && !model.loading }
        _ = try await view.evaluateJavaScript("document.getElementById('attachment').click()")
        try await wait { downloads.items.first?.status == .completed }
        try require(downloads.lastStartedDownloadID == downloads.items.first?.id, "A chosen destination emits the actual accepted transfer identity, even for immediate completion")
        try require(model.pageError == nil, "An attachment must become a download without replacing the source document with a page error")
        let payload = Data(([UInt8]("aer download fixture".utf8) + [0, 255, 10]).repeated(4096))
        try require(try Data(contentsOf: nextDestination!) == payload, "Attachment bytes arrive unchanged")
        try require(downloads.items.first?.receivedBytes == Int64(payload.count), "Completed download reports its full byte count")
        try require(downloads.activeCount == 0, "Completed downloads leave the active count")
        try await requireSource(view, model: model, source: source)
        print("PASS: attachment saves exact bytes and preserves the source document")

        let automatic = DownloadManager(websiteDataStore: dataStore)
        automatic.downloadDirectory = folder
        automatic.askDownloadLocation = false
        let automaticOriginal = Data("existing file".utf8)
        let existingAutomatic = folder.appendingPathComponent("fixture.bin")
        try automaticOriginal.write(to: existingAutomatic)
        view.startDownload(using: URLRequest(url: source.appendingPathComponent("attachment"))) { automatic.adopt($0, from: view) }
        try await wait { automatic.items.first?.status == .completed }
        guard let automaticURL = automatic.items.first?.destinationURL else { throw TestFailure(description: "Missing automatic destination") }
        try require(automaticURL != existingAutomatic, "Automatic downloads must not overwrite an existing file")
        try require(try Data(contentsOf: existingAutomatic) == automaticOriginal, "The existing file remains unchanged")
        try require(try Data(contentsOf: automaticURL) == payload, "Automatic download saves the complete file")
        view.startDownload(using: URLRequest(url: source.appendingPathComponent("oversized"))) { automatic.adopt($0, from: view) }
        try await wait { automatic.items.first?.status == .failed }
        try require(automatic.items.first?.errorKey?.hasPrefix("Automatic download stopped") == true &&
                    automatic.items.first?.destinationURL == nil && partials(in: folder).isEmpty,
                    "The automatic download budget must reject a large declared size before creating a partial file")

        downloads.clearFinished()
        nextDestination = folder.appendingPathComponent("unsupported.bin")
        view.load(URLRequest(url: source.appendingPathComponent("unsupported")))
        try await wait { downloads.items.first?.status == .completed }
        try require(try Data(contentsOf: nextDestination!) == payload, "Unsupported MIME downloads the actual response")
        try await requireSource(view, model: model, source: source)
        print("PASS: unsupported MIME responses become downloads")

        downloads.clearFinished()
        nextDestination = folder.appendingPathComponent("attribute.bin")
        _ = try await view.evaluateJavaScript("document.getElementById('attribute').click()")
        try await wait { downloads.items.first?.status == .completed }
        try require(try Data(contentsOf: nextDestination!) == payload, "HTML download attribute saves renderable content")
        downloads.clearFinished()
        nextDestination = folder.appendingPathComponent("blob.txt")
        _ = try await view.evaluateJavaScript("blobDownload()")
        try await wait { downloads.items.first?.status == .completed }
        try require(try Data(contentsOf: nextDestination!) == Data("blob contents".utf8), "Blob downloads retain their in-page bytes")
        print("PASS: HTML download attributes and blob downloads")

        downloads.clearFinished()
        nextDestination = folder.appendingPathComponent("cookie.bin")
        view.load(URLRequest(url: source.appendingPathComponent("cookie")))
        try await wait { downloads.items.first?.status == .completed }
        try require(try Data(contentsOf: nextDestination!) == payload, "Downloads keep their authenticated WebKit cookie session")
        downloads.clearFinished()
        nextDestination = folder.appendingPathComponent("post.bin")
        _ = try await view.evaluateJavaScript("document.querySelector('form').submit()")
        try await wait { downloads.items.first?.status == .completed }
        try require(try Data(contentsOf: nextDestination!) == Data("POST body preserved".utf8), "Download conversion preserves the original POST body")
        print("PASS: authenticated cookies and POST download request bodies")

        downloads.clearFinished()
        let lastAccepted = downloads.lastStartedDownloadID
        nextDestination = nil
        _ = try await view.evaluateJavaScript("document.getElementById('attachment').click()")
        try await wait { downloads.items.first?.status == .cancelled }
        try await requireSource(view, model: model, source: source)
        try require(downloads.activeCount == 0, "Cancelling save location leaves no active download")
        try require(downloads.lastStartedDownloadID == lastAccepted, "Cancelling the save dialog never emits a file arrival")
        print("PASS: cancelling the save chooser keeps the usable document and emits no arrival")

        downloads.clearFinished()
        let existing = folder.appendingPathComponent("existing.bin")
        let original = Data("Keep existing target".utf8)
        try original.write(to: existing)
        nextDestination = existing
        view.load(URLRequest(url: source.appendingPathComponent("slow")))
        try await wait { downloads.items.first?.status == .downloading && (downloads.items.first?.receivedBytes ?? 0) > 0 }
        try require(downloads.hasActiveTransfer(from: view), "The source of an active download must stay protected from automatic sleep")
        try require(try Data(contentsOf: existing) == original, "The selected existing file survives while bytes are still downloading")
        guard let cancelID = downloads.items.first?.id else { throw TestFailure(description: "Missing active download") }
        downloads.cancel(cancelID)
        try await wait { downloads.activeCount == 0 && partials(in: folder).isEmpty }
        try require(downloads.items.first?.status == .cancelled, "Active cancel updates status")
        try require(!downloads.hasActiveTransfer(from: view), "A cancelled transfer must release its source's sleep protection")
        try require(try Data(contentsOf: existing) == original, "Cancel never replaces or deletes the selected existing file")
        print("PASS: progress, active cancellation, partial cleanup and existing-file preservation")

        downloads.clearFinished()
        view.load(URLRequest(url: source.appendingPathComponent("broken")))
        try await wait { downloads.items.first?.status == .failed }
        try require(downloads.items.first?.errorKey != nil && downloads.activeCount == 0, "Failed transfers expose an error and leave active state")
        try await wait { partials(in: folder).isEmpty }
        try require(try Data(contentsOf: existing) == original, "A failed transfer preserves the selected existing file")
        try await requireSource(view, model: model, source: source)
        print("PASS: interrupted transfers report failure and clean owned partial files")

        downloads.clearFinished()
        nextDestination = folder.appendingPathComponent("appeared-during-download.bin")
        view.load(URLRequest(url: source.appendingPathComponent("slow")))
        try await wait { downloads.items.first?.status == .downloading && (downloads.items.first?.receivedBytes ?? 0) > 0 }
        try original.write(to: nextDestination!)
        try await wait { downloads.activeCount == 0 }
        try require(downloads.items.first?.status == .failed && (try Data(contentsOf: nextDestination!)) == original,
                    "A target created after save consent must never be overwritten")
        try require(partials(in: folder).isEmpty, "An unexpected destination collision cleans the owned partial")
        print("PASS: a destination created during transfer survives without overwrite consent")

        downloads.clearFinished()
        nextDestination = existing
        view.load(URLRequest(url: source.appendingPathComponent("slow")))
        try await wait { downloads.items.first?.status == .downloading && (downloads.items.first?.receivedBytes ?? 0) > 0 }
        let newer = Data("Changed after overwrite approval".utf8)
        try newer.write(to: existing)
        try await wait { downloads.activeCount == 0 }
        try require(downloads.items.first?.status == .failed && (try Data(contentsOf: existing)) == newer,
                    "A target changed after overwrite approval must be preserved")
        print("PASS: files changed after save consent survive the completed transfer")

        downloads.clearFinished()
        nextDestination = existing
        view.load(URLRequest(url: source.appendingPathComponent("slow")))
        try await wait { downloads.items.first?.status == .downloading && (downloads.items.first?.receivedBytes ?? 0) > 0 }
        guard let quittingID = downloads.items.first?.id else { throw TestFailure(description: "Missing quit cancellation transfer") }
        downloads.cancel(quittingID)
        var allCancelled = false
        downloads.cancelAll { allCancelled = true }
        try await wait { allCancelled }
        try require(downloads.activeCount == 0 && partials(in: folder).isEmpty,
                    "Application shutdown waits for already-cancelling downloads and owned partial cleanup")
        try require(try Data(contentsOf: existing) == newer, "Application cancellation preserves the approved destination")
        print("PASS: shutdown cancellation waits for transfer cleanup")

        downloads.clearFinished()
        try original.write(to: existing)
        view.load(URLRequest(url: source.appendingPathComponent("slow")))
        try await wait { downloads.items.first?.status == .downloading && (downloads.items.first?.receivedBytes ?? 0) > 0 }
        try require(try Data(contentsOf: existing) == original, "Overwrite waits until the complete response has arrived")
        model.closePage(model.activeID)
        try await wait { downloads.items.first?.status == .completed }
        try require(try Data(contentsOf: existing) == payload, "A completed download atomically replaces the approved existing destination")
        try require(partials(in: folder).isEmpty, "Completed downloads leave no partial file")
        print("PASS: downloads continue after closing the source tab and replace approved targets on success")
        downloads.clearFinished()
        try require(downloads.items.isEmpty, "Clear removes finished download history")

        nextDestination = folder.appendingPathComponent("frame.bin")
        let frameSource = source.appendingPathComponent("iframe-source")
        model.navigate(frameSource)
        guard let frameView = model.webView(for: model.activeID) else { throw TestFailure(description: "Missing iframe source WebView") }
        try await wait { downloads.items.first?.status == .completed && !frameView.isLoading }
        try await wait { model.history.contains(where: { $0.url == frameSource.absoluteString }) }
        try require(model.pageError == nil && frameView.url == frameSource, "An iframe download preserves the main document's normal navigation lifecycle")
        print("PASS: iframe downloads preserve the main document navigation and history")
    }

    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw TestFailure(description: "Timed out waiting for download state")
    }

    @MainActor static func requireSource(_ view: WKWebView, model: BrowserModel, source: URL) async throws {
        try await wait { !model.loading }
        try require(view.url == source && view.title == "Download source", "Downloads retain the existing document and URL")
        try require(model.activePage?.url == source.absoluteString && model.pageError == nil,
                    "Download conversion clears loading without a browser page error or stale attempted URL (url=\(model.activePage?.url ?? "nil"), error=\(model.pageError ?? "nil"))")
    }

    static func partials(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".aer-download-") }
    }
}

private extension Array where Element == UInt8 {
    func repeated(_ count: Int) -> [UInt8] { [[UInt8]](repeating: self, count: count).flatMap { $0 } }
}
