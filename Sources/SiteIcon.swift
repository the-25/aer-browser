import AppKit
import CryptoKit
import Foundation
import ImageIO
import WebKit

// Only the document's declared icons and its own /favicon.ico are requested,
// without any third-party favicon service.
@MainActor final class SiteIconLoader {
    private var generation = 0
    private var job: Task<Void, Never>?

    func cancel() {
        generation += 1
        job?.cancel()
        job = nil
    }

    func load(from webView: WKWebView, permitsRequest: @escaping (URL, URL) -> Bool,
              completion: @escaping (NSImage?) -> Void) {
        cancel()
        guard let pageURL = webView.url, ["http", "https"].contains(pageURL.scheme?.lowercased() ?? "") else { return }
        let currentGeneration = generation
        job = Task { [weak self, weak webView] in
            guard let self, let webView else { return }
            let script = """
                ({icons: Array.from(document.querySelectorAll('link[rel]'))
                    .filter(link => link.rel.toLowerCase().split(/\\s+/).includes('icon'))
                    .slice(0, 8).map(link => link.href).filter(url => url.length <= 2048), userAgent: navigator.userAgent})
                """
            let metadata = try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? [String: Any]
            // A fragment/history change keeps this document. Actual navigation
            // cancels the generation through WebPage, independently of its URL.
            guard !Task.isCancelled, self.generation == currentGeneration,
                  webView.url.map({ Self.sameOrigin($0, pageURL) }) == true else { return }
            let candidates = Self.candidates(metadata?["icons"] as? [String] ?? [], pageURL: pageURL)
            let userAgent = metadata?["userAgent"] as? String
            for url in candidates {
                guard !Task.isCancelled, self.generation == currentGeneration else { return }
                guard permitsRequest(url, pageURL) else { continue }
                let download = BoundedIconRequest(url: url, userAgent: userAgent)
                if let data = await download.data(), let icon = Self.decode(data) {
                    guard !Task.isCancelled, self.generation == currentGeneration,
                          webView.url.map({ Self.sameOrigin($0, pageURL) }) == true else { return }
                    completion(icon)
                    self.job = nil
                    return
                }
            }
            guard !Task.isCancelled, self.generation == currentGeneration else { return }
            completion(nil)
            self.job = nil
        }
    }

    static func candidates(_ links: [String], pageURL: URL) -> [URL] {
        var urls: [URL] = []
        for link in links {
            guard let url = URL(string: link, relativeTo: pageURL)?.absoluteURL,
                  (url.scheme?.lowercased() == "https" ||
                    (url.scheme?.lowercased() == "http" && pageURL.scheme?.lowercased() == "http")),
                  url.host != nil, url.user == nil, url.password == nil,
                  !urls.contains(url) else { continue }
            urls.append(url)
            if urls.count == 2 { break }
        }
        if let fallback = URL(string: "/favicon.ico", relativeTo: pageURL)?.absoluteURL,
           fallback.user == nil, fallback.password == nil, !urls.contains(fallback) {
            urls.append(fallback)
        }
        return urls
    }

    nonisolated static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return first.scheme?.lowercased() == second.scheme?.lowercased()
            && first.host?.lowercased() == second.host?.lowercased() && port(first) == port(second)
    }

    static func decode(_ data: Data) -> NSImage? {
        thumbnail(data, size: 32, limit: 1024)
    }

    static func loadArtworkThumbnail(_ url: URL) async -> NSImage? {
        guard let data = await BoundedIconRequest(url: url, userAgent: nil).data(), !Task.isCancelled else { return nil }
        return thumbnail(data, size: 160, limit: 4096)
    }

    private static func thumbnail(_ data: Data, size: Int, limit: Int) -> NSImage? {
        guard !data.isEmpty, data.count <= BoundedIconRequest.byteLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...limit).contains(width), (1...limit).contains(height) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: size, kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// A profile-local cache of already fetched tab icons. Reading it never loads
/// a document or starts a request; private/in-memory models never own one.
@MainActor final class SiteIconCache {
    private let directory: URL
    private static let byteLimit = 64 * 1024
    private static let countLimit = 256
    private static let totalByteLimit = 8 * 1024 * 1024

    init(directory: URL) { self.directory = directory }

    func image(for url: URL) -> NSImage? {
        guard let file = file(for: url),
              let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, (1...Self.byteLimit).contains(size),
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        // Bound the actual read too, in case another process replaces a file
        // between reading its attributes and opening it.
        guard let data = try? handle.read(upToCount: Self.byteLimit + 1),
              !data.isEmpty, data.count <= Self.byteLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32).contains(width), (1...32).contains(height),
              let image = SiteIconLoader.decode(data) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return image
    }

    func store(_ image: NSImage, for url: URL) {
        guard let file = file(for: url), let data = Self.png(image) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            trim()
        } catch {
            // Icons are disposable chrome; cache failures must never block a
            // session restore or turn a usable page into a storage error.
        }
    }

    private func file(for url: URL) -> URL? {
        guard var key = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = key.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = key.host?.lowercased(), !host.isEmpty,
              key.user == nil, key.password == nil else { return nil }
        key.scheme = scheme
        key.host = host
        key.fragment = nil
        if key.port == (scheme == "https" ? 443 : 80) { key.port = nil }
        if key.path.isEmpty { key.path = "/" }
        guard let value = key.string else { return nil }
        // Filenames contain no URL, query parameters, credentials or icon URL.
        let digest = SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".png")
    }

    private static func png(_ image: NSImage) -> Data? {
        guard let original = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              (1...1024).contains(original.width), (1...1024).contains(original.height) else { return nil }
        let scale = min(1, 32 / Double(max(original.width, original.height)))
        let width = max(1, Int((Double(original.width) * scale).rounded()))
        let height = max(1, Int((Double(original.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let normalized = context.makeImage(),
              let data = NSBitmapImageRep(cgImage: normalized).representation(using: .png, properties: [:]),
              data.count <= byteLimit else { return nil }
        return data
    }

    private func trim() {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var entries: [(url: URL, size: Int, date: Date)] = []
        for file in files where file.lastPathComponent.range(of: "^[a-f0-9]{64}\\.png$", options: .regularExpression) != nil {
            guard let attributes = try? file.resourceValues(forKeys: keys), attributes.isRegularFile == true,
                  attributes.isSymbolicLink != true, let size = attributes.fileSize,
                  (1...Self.byteLimit).contains(size) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            entries.append((file, size, attributes.contentModificationDate ?? .distantPast))
        }
        entries.sort { $0.date == $1.date ? $0.url.path < $1.url.path : $0.date < $1.date }
        var count = entries.count
        var total = entries.reduce(0) { $0 + $1.size }
        for entry in entries {
            guard count > Self.countLimit || total > Self.totalByteLimit else { break }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                count -= 1
                total -= entry.size
            }
        }
    }
}

private final class BoundedIconRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let byteLimit = 512 * 1024
    private let url: URL
    private let userAgent: String?
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var bytes = Data()
    private var validResponse = false
    private var redirects = 0
    private var continuation: CheckedContinuation<Data?, Never>?

    init(url: URL, userAgent: String?) {
        self.url = url; self.userAgent = userAgent
    }

    func data() async -> Data? {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                lock.lock()
                if cancelled || Task.isCancelled { lock.unlock(); continuation.resume(returning: nil); return }
                self.continuation = continuation
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 4
                configuration.timeoutIntervalForResource = 6
                configuration.urlCache = nil
                configuration.httpShouldSetCookies = false
                configuration.httpCookieStorage = nil
                configuration.urlCredentialStorage = nil
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                var request = URLRequest(url: url)
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("image/*", forHTTPHeaderField: "Accept")
                let task = session.dataTask(with: request)
                self.task = task
                task.resume()
                lock.unlock()
            }
        }, onCancel: {
            self.lock.lock(); self.cancelled = true; let task = self.task; self.lock.unlock()
            task?.cancel()
        })
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let mime = response.mimeType?.lowercased() ?? ""
        validResponse = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
        validResponse = validResponse && (mime.hasPrefix("image/") || mime == "application/octet-stream")
            && response.expectedContentLength <= Int64(Self.byteLimit)
        completionHandler(validResponse ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard bytes.count + data.count <= Self.byteLimit else { validResponse = false; dataTask.cancel(); return }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard redirects < 2, let target = request.url, SiteIconLoader.sameOrigin(target, url), target.user == nil, target.password == nil else {
            validResponse = false; completionHandler(nil); task.cancel(); return
        }
        redirects += 1
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let result = error == nil && validResponse && !cancelled ? bytes : nil
        self.task = nil; self.session = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        continuation?.resume(returning: result)
    }
}
