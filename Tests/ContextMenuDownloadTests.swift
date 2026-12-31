import AppKit
import Foundation
import WebKit

@main enum ContextMenuDownloadTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = ContextDownloadTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
                throw TestFailure(description: "Local download fixture port required")
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-context-download-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let websiteStore = WKWebsiteDataStore.nonPersistent()
            var destination = folder.appendingPathComponent("image.png")
            var chooserCalls = 0
            let downloads = DownloadManager(websiteDataStore: websiteStore) { _, _, completion in
                chooserCalls += 1
                completion(destination)
            }
            let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3")),
                websiteDataStore: websiteStore, automaticallyShowWelcome: false, downloadManager: downloads)
            await model.restore()
            let source = URL(string: "http://127.0.0.1:\(port)/context-source")!
            model.navigate(source)
            guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Source view missing") }
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 600, height: 400),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            defer { model.shutdown(); window.contentView = nil; window.close() }
            try await wait("Context source must finish loading") { view.title == "Context downloads" && !model.loading }
            try require(try await view.evaluateJavaScript("document.getElementById('picture').naturalWidth") as? Int == 1,
                "Authenticated inline image fixture must render")
            let tracker = MenuDownloadSelection(kind: "image")
            try await tracker.select(in: view, point: CGPoint(x: 110, y: 110), window: window)
            try await wait("Download Image must enter the browser's download list and save bytes") {
                downloads.items.first?.status == .completed
            }
            let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aS9sAAAAASUVORK5CYII=")!
            try require(try Data(contentsOf: destination) == png, "Context-menu image must save exact original bytes with WebKit cookies")
            try require(chooserCalls == 1 && downloads.items.count == 1, "Native context image must be adopted exactly once")
            try require(view.url == source && model.pageError == nil, "Context download must preserve the visible page")
            print("PASS: actual native Download Image saves authenticated original bytes in one download row")
            for embeddedKind in ["data", "blob"] {
                downloads.clearFinished()
                destination = folder.appendingPathComponent(embeddedKind + "-image.png")
                let dataURL = "data:image/png;base64," + png.base64EncodedString()
                let expression = embeddedKind == "data"
                    ? "document.getElementById('picture').src = '\(dataURL)'"
                    : "document.getElementById('picture').src = URL.createObjectURL(new Blob([Uint8Array.from(atob('\(png.base64EncodedString())'), c => c.charCodeAt(0))], {type: 'image/png'}))"
                _ = try await view.evaluateJavaScript(expression)
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    view.callAsyncJavaScript("await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))",
                        arguments: [:], in: nil, in: .defaultClient) { result in
                        continuation.resume(with: result.map { _ in () })
                    }
                }
                let embeddedTracker = MenuDownloadSelection(kind: "image")
                try await embeddedTracker.select(in: view, point: CGPoint(x: 110, y: 110), window: window)
                try await wait("Embedded \(embeddedKind) image must download") { downloads.items.first?.status == .completed }
                try require(try Data(contentsOf: destination) == png, "Embedded image must retain original bytes")
                try require(downloads.items.count == 1 && downloads.items[0].canRetry == false,
                    "Embedded image must produce one row without advertising unsafe fresh replay")
                print("PASS: actual native Download Image saves \(embeddedKind) image without replaying a temporary address")
            }
            downloads.clearFinished()
            destination = folder.appendingPathComponent("linked-file.txt")
            let peek = MenuDownloadSelection(kind: "peek")
            try await peek.select(in: view, point: CGPoint(x: 80, y: 260), window: window)
            try await wait("Peek menu action must target the clicked link") { model.linkPeekURL?.path == "/plain" }
            try require(view.url == source && downloads.items.isEmpty && model.pages.count == 1,
                        "Peek must preserve its source without starting a download")
            model.linkPeekURL = nil
            print("PASS: native Peek Link targets the clicked link")
            let fileTracker = MenuDownloadSelection(kind: "link")
            try await fileTracker.select(in: view, point: CGPoint(x: 80, y: 260), window: window)
            try await wait("Download Linked File must enter the same manager") { downloads.items.first?.status == .completed }
            let payload = Data(([UInt8]("aer download fixture".utf8) + [0, 255, 10]).repeatedContext(4096))
            try require(try Data(contentsOf: destination) == payload && chooserCalls == 4,
                "Native linked-file save must use the same chooser and exact original payload")
            try require(view.url == source && model.pageError == nil && downloads.items.count == 1,
                "Context link download must not navigate or duplicate its row")
            print("PASS: actual native Download Linked File uses normal chooser and preserves page")
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func wait(_ message: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(condition(), message)
    }
}

@MainActor private final class MenuDownloadSelection {
    let kind: String
    var observedMenu = false
    var selected = false
    var observer: NSObjectProtocol?
    init(kind: String) { self.kind = kind }
    func select(in view: WKWebView, point: CGPoint, window: NSWindow) async throws {
        observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let menu = notification.object as? NSMenu else { return }
                self.observedMenu = true
                RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                    MainActor.assumeIsolated {
                        guard let index = menu.items.firstIndex(where: { item in
                            let id = item.identifier?.rawValue ?? ""
                            if self.kind == "peek" { return id == "aer-peek-link" }
                            return self.kind == "image" ? id.contains("DownloadImage") : id.contains("DownloadLinkedFile")
                        }) else {
                            print("Missing menu item", self.kind, menu.items.compactMap { $0.identifier?.rawValue })
                            menu.cancelTrackingWithoutAnimation()
                            return
                        }
                        self.selected = true
                        menu.performActionForItem(at: index)
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
            }
        }
        defer { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil }
        let local = view.convert(CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y), to: nil)
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: local, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1) else { throw TestFailure(description: "Could not create context click") }
        NSApp.postEvent(event, atStart: false)
        let deadline = ContinuousClock.now + .seconds(5)
        while !selected && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(observedMenu && selected, "Actual native context menu must expose the requested \(kind) item")
    }
}
private extension Array where Element == UInt8 {
    func repeatedContext(_ count: Int) -> [UInt8] { [[UInt8]](repeating: self, count: count).flatMap { $0 } }
}
@MainActor private final class ContextDownloadTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await ContextMenuDownloadTests.runChecks() } }
}
