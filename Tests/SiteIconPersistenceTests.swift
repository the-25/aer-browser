import AppKit
import Darwin
import Foundation
import ImageIO
import WebKit

/// Removing durable icon writes or restore hydration must lose these real,
/// previously fetched icons while the page metadata itself still restores.
@main struct SiteIconPersistenceTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
                        throw TestFailure(description: "Local icon persistence fixture port required")
                    }
                    try await run(port: port)
                    try cacheSafety()
                    print("PASS: fetched ordinary and pinned icons restore immediately without waking dormant pages; private profiles and invalid cache data remain isolated")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    private struct Requests: Decodable { let paths: [String: Int] }

    @MainActor private static func run(port: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-icon-persistence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("profile.sqlite3")
        let base = "http://127.0.0.1:\(port)"
        let firstStore = CoreStore(databaseURL: database)
        var first: BrowserModel? = BrowserModel(store: firstStore, websiteDataStore: .nonPersistent())
        await first!.restore()
        first!.navigate(try url(base + "/ordinary?secret=ordinary#section"))
        let ordinary = first!.activeID
        try await ready(first!, id: ordinary, title: "Icon ordinary", needsIcon: true)
        guard let ordinaryView = first!.webView(for: ordinary) else { throw TestFailure(description: "Real ordinary document required") }
        _ = try await ordinaryView.evaluateJavaScript("history.pushState({}, '', '/ordinary-current?secret=ordinary#restored')")
        let changedURL = base + "/ordinary-current?secret=ordinary#restored"
        let changedDeadline = Date().addingTimeInterval(5)
        while first!.pages.first(where: { $0.id == ordinary })?.url != changedURL && Date() < changedDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(first!.pages.first(where: { $0.id == ordinary })?.url == changedURL,
                    "Native history.pushState must persist its updated path/query before restart")
        first!.newPage()
        first!.navigate(try url(base + "/pinned?secret=pinned"))
        let pinned = first!.activeID
        try await ready(first!, id: pinned, title: "Icon pinned", needsIcon: true)
        first!.togglePagePin(pinned)
        first!.newPage()
        first!.navigate(try url(base + "/keeper"))
        let keeper = first!.activeID
        try await ready(first!, id: keeper, title: "Icon keeper")
        first!.shutdown()
        first = nil
        await flush(firstStore)
        let beforeRestart = try await requests(base)

        let secondStore = CoreStore(databaseURL: database)
        let restored = BrowserModel(store: secondStore, websiteDataStore: .nonPersistent())
        await restored.restore()
        try require(restored.activeID == keeper && restored.pages.first(where: { $0.id == pinned })?.pinned == true,
                    "A fresh model must restore ordinary/pinned metadata and the active keeper")
        try require(restored.pageIcons[ordinary] != nil,
                    "A previously fetched icon must restore immediately for its same-document pushState URL, before activating the dormant tab")
        try require(restored.pageIcons[pinned] != nil,
                    "A previously fetched pinned icon must be available immediately after restore")
        try require(restored.livePageCount == 1 && restored.pageResourceState(ordinary) == .unloaded && restored.pageResourceState(pinned) == .unloaded,
                    "Hydrating saved icons must create only the active WKWebView")
        try require(restored.webView(for: ordinary) == nil && restored.webView(for: pinned) == nil,
                    "Reading dormant tabs must not instantiate their WebViews")
        try await ready(restored, id: keeper, title: "Icon keeper")
        for _ in 0..<5 {
            _ = restored.pageResourceState(ordinary)
            _ = restored.pageResourceState(pinned)
            _ = restored.pageMemorySample(ordinary)
            _ = restored.pageMemorySample(pinned)
            _ = restored.pageIcons[ordinary]
            _ = restored.pageIcons[pinned]
        }
        try await Task.sleep(for: .milliseconds(350))
        let afterHover = try await requests(base)
        for path in ["/ordinary?secret=ordinary", "/ordinary-current?secret=ordinary", "/pinned?secret=pinned", "/ordinary.png", "/pinned.png"] {
            try require(afterHover.paths[path] == beforeRestart.paths[path],
                        "Restoring and inspecting dormant icons must not request \(path)")
        }
        try require(restored.livePageCount == 1, "Hover inspection must keep inactive ordinary and pinned tabs lazy")
        restored.shutdown()
        await flush(secondStore)

        let iconFiles = try cacheFiles(in: folder)
        try require((2...3).contains(iconFiles.count), "Fetched ordinary/pinned icons and their same-document address may be cached locally")
        for file in iconFiles {
            let data = try Data(contentsOf: file)
            try require(data.count <= 64 * 1024 && file.lastPathComponent.range(of: "^[a-f0-9]{64}\\.png$", options: .regularExpression) != nil,
                        "Persisted icons must be small PNGs under opaque hashed names")
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else {
                throw TestFailure(description: "Durable icon must be a decodable image")
            }
            try require(width <= 32 && height <= 32 && CGImageSourceGetType(source) as String? == "public.png",
                        "Cache must persist normalized tab-size PNGs")
        }
        let normalBytes = try Dictionary(uniqueKeysWithValues: iconFiles.map { ($0.path, try Data(contentsOf: $0)) })
        let privateModel = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent(), isPrivate: true)
        await privateModel.restore()
        try require(privateModel.pageIcons.isEmpty && privateModel.pages.count == 1 && privateModel.isNewPage,
                    "Private windows must not read durable normal icons or sessions")
        privateModel.navigate(try url(base + "/private"))
        try await ready(privateModel, id: privateModel.activeID, title: "Icon private", needsIcon: true)
        privateModel.shutdown()
        let afterPrivate = try cacheFiles(in: folder)
        try require(Set(afterPrivate.map(\.path)) == Set(normalBytes.keys), "Private icons must never create persistent cache entries")
        for file in afterPrivate {
            try require(try Data(contentsOf: file) == normalBytes[file.path], "Private browsing must not overwrite normal cached icons")
        }

        let otherStore = CoreStore(databaseURL: folder.appendingPathComponent("other.sqlite3"))
        let otherPages = [PageRecord(id: ordinary, title: "Other profile", url: base + "/ordinary?secret=ordinary"),
                          PageRecord(id: "other-blank", title: "New Tab", url: "")]
        _ = try await otherStore.execute(["op": "save_session", "pages": try JSONSerialization.jsonObject(with: JSONEncoder().encode(otherPages)),
                                          "activeID": "other-blank"])
        let other = BrowserModel(store: otherStore, websiteDataStore: .nonPersistent())
        await other.restore()
        try require(other.pageIcons[ordinary] == nil, "A different database profile must not inherit another profile's cached icon")
        other.shutdown()

        // A late delivery for a closed/shut-down tab must not resurrect its
        // in-memory icon or write a previously absent URL into the disk cache.
        let lateStore = CoreStore(databaseURL: folder.appendingPathComponent("late.sqlite3"))
        let late = BrowserModel(store: lateStore, websiteDataStore: .nonPersistent())
        await late.restore()
        late.navigate(try url(base + "/late"))
        let lateID = late.activeID
        try await ready(late, id: lateID, title: "Icon late")
        late.closePage(lateID)
        late.setPageIcon(lateID, image: NSImage(size: NSSize(width: 16, height: 16)))
        try await Task.sleep(for: .milliseconds(500))
        try require(late.pageIcons[lateID] == nil && !late.pages.contains(where: { $0.id == lateID }),
                    "Closing during icon work must not resurrect the closed page or its icon")
        late.shutdown()
        late.setPageIcon(lateID, image: NSImage(size: NSSize(width: 16, height: 16)))
        await flush(lateStore)
        try require(try cacheFiles(in: folder).count == iconFiles.count,
                    "Cancelled or late callbacks must not add persistent icon files")

        // Corrupt and oversized files must be discarded locally, with no
        // attempt to refetch icons for the still-dormant restored tabs.
        for (index, file) in iconFiles.enumerated() {
            let invalid = index.isMultiple(of: 2) ? Data("not an image".utf8) : Data(repeating: 0, count: 65 * 1024)
            try invalid.write(to: file)
        }
        let beforeCorrupt = try await requests(base)
        let corrupted = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent())
        await corrupted.restore()
        try require(corrupted.pageIcons[ordinary] == nil && corrupted.pageIcons[pinned] == nil && corrupted.livePageCount == 1,
                    "Corrupt or oversized disk icons must be ignored without waking their tabs")
        try await ready(corrupted, id: keeper, title: "Icon keeper")
        let afterCorrupt = try await requests(base)
        for path in ["/ordinary.png", "/pinned.png"] {
            try require(afterCorrupt.paths[path] == beforeCorrupt.paths[path], "Invalid cache files must not trigger dormant favicon network requests")
        }
        corrupted.shutdown()
    }

    /// Missing validation, URL isolation, or eviction makes these previously
    /// written image files appear under the wrong page or grow without bound.
    @MainActor private static func cacheSafety() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-icon-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("cache")
        let cache = SiteIconCache(directory: directory)
        let blue = try image(width: 64, height: 48)
        let first = try url("https://EXAMPLE.test:443/page?user=one#first")
        cache.store(blue, for: first)
        let normalized = try url("https://example.test/page?user=one#second")
        try require(cache.image(for: normalized)?.size == NSSize(width: 32, height: 24),
                    "Page URL normalization must retain a real icon across fragment, host-case and default-port differences")
        for absent in ["http://example.test/page?user=one", "https://example.test/other?user=one",
                       "https://example.test/page?user=two", "https://user:password@example.test/page?user=one"] {
            try require(cache.image(for: try url(absent)) == nil,
                        "Cached icons must not cross scheme, page, query or credential boundaries")
        }
        let originalFiles = try cacheFiles(in: folder)
        try require(originalFiles.count == 1, "One successfully cached icon creates one local image")
        cache.store(blue, for: try url("https://user:password@example.test/secret"))
        cache.store(blue, for: try url("file:///private-document"))
        try require(try cacheFiles(in: folder).count == 1, "Unsupported or credential-bearing pages must not persist icons")

        guard let file = originalFiles.first, let pixels = blue.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let oversizedDimensions = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Cache safety needs a valid oversized PNG fixture")
        }
        try oversizedDimensions.write(to: file)
        try require(cache.image(for: first) == nil, "Even small valid PNG files must be ignored if their dimensions exceed the normalized cache size")
        let target = folder.appendingPathComponent("outside.png")
        try oversizedDimensions.write(to: target)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        try require(cache.image(for: first) == nil, "Cache reads must ignore symbolic links")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: target)

        for index in 0..<270 {
            cache.store(blue, for: try url("https://bounded.example/page/\(index)"))
        }
        let files = try cacheFiles(in: folder)
        try require(files.count <= 256 && cache.image(for: try url("https://bounded.example/page/269")) != nil,
                    "A cache larger than its entry budget must evict old files while retaining the newest fetched icon")
        try require(cache.image(for: try url("https://bounded.example/page/0")) == nil,
                    "The oldest unused cache entry must be evicted rather than allowing unbounded growth")
        try require(try files.reduce(0) { $0 + (try Data(contentsOf: $1)).count } <= 8 * 1024 * 1024,
                    "Durable cache data must stay within its total byte budget")
    }

    @MainActor private static func image(width: Int, height: Int) throws -> NSImage {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw TestFailure(description: "Create local icon pixels")
        }
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let pixels = context.makeImage() else { throw TestFailure(description: "Render local icon pixels") }
        return NSImage(cgImage: pixels, size: NSSize(width: CGFloat(width), height: CGFloat(height)))
    }

    private static func url(_ string: String) throws -> URL {
        guard let value = URL(string: string) else { throw TestFailure(description: "Malformed fixture URL") }
        return value
    }
    @MainActor private static func ready(_ model: BrowserModel, id: String, title: String, needsIcon: Bool = false) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let view = model.webView(for: id), !view.isLoading, view.title == title,
               !needsIcon || model.pageIcons[id] != nil { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Local fixture did not become ready: \(title), icon required=\(needsIcon)")
    }
    private static func cacheFiles(in folder: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "png" }.sorted { $0.path < $1.path }
    }
    private static func requests(_ base: String) async throws -> Requests {
        let (data, _) = try await URLSession.shared.data(from: url(base + "/requests"))
        return try JSONDecoder().decode(Requests.self, from: data)
    }
    private static func flush(_ store: CoreStore) async {
        await withCheckedContinuation { continuation in store.flush { continuation.resume() } }
    }
}
