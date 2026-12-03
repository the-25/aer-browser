import CryptoKit
import Foundation

enum UpdateError: String, LocalizedError {
    case invalidManifest = "The update manifest is invalid."
    case serverResponse = "The update server returned an unexpected response."
    case architecture = "This update is for a different processor architecture."
    case minimumMacOS = "This update requires a newer version of macOS."
    case imageSize = "The downloaded disk image has an unexpected size."
    case imageChecksum = "The downloaded disk image failed SHA-256 verification."
    case appIdentity = "The disk image does not contain the expected version of aer."
    case imageMount = "The disk image could not be mounted."
    case imageUnmount = "The disk image could not be ejected."
    case appCopy = "The new version could not be copied."
    case appSignature = "The new version has an invalid code signature."
    case appChanged = "The installed app changed. Reopen aer. and check again."
    case appRelaunch = "The new version could not be opened. The previous version was restored."
    case appRollback = "The new version could not be opened. The previous version is in the backup folder next to aer."
    case installationInProgress = "An update is already being installed."
    case privateDownloads = "Finish your private downloads before updating aer."
    case readOnlyLocation = "The application is in a location that cannot be changed."

    var errorDescription: String? { AerL10n.string(rawValue) }
}

struct UpdateManifest: Decodable, Sendable {
    let version: String
    let date: String
    let dmgUrl: URL
    let sha256: String
    let size: Int64
    let minimumMacOS: String
    let architecture: String

    func validateCompatibility(architecture currentArchitecture: String, macOS: String) throws {
        guard architecture == currentArchitecture else { throw UpdateError.architecture }
        guard let comparison = UpdateCheck.compareVersions(minimumMacOS, macOS) else {
            throw UpdateError.invalidManifest
        }
        guard comparison != .orderedDescending else { throw UpdateError.minimumMacOS }
    }

    func validateImage(at url: URL) throws {
        let image = try FileHandle(forReadingFrom: url)
        defer { try? image.close() }
        guard try image.seekToEnd() == UInt64(size) else { throw UpdateError.imageSize }
        try image.seek(toOffset: 0)
        var digest = SHA256()
        while let chunk = try image.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == sha256.lowercased() else { throw UpdateError.imageChecksum }
    }
}

struct UpdateCheck {
    private static let defaultManifestURL = "https://aer-browser.pages.dev/version.json"
    private static let lastCheckKey = "AerLastAutomaticUpdateCheck"
    static let releasePage = URL(string: "https://aer-browser.pages.dev/releases.html")

    let currentVersion: String
    #if AER_BUILD_PREVIEW
    private let manifestURLOverride = ProcessInfo.processInfo.environment["AER_UPDATE_MANIFEST_URL"]
    #else
    private let manifestURLOverride: String? = nil
    #endif

    var allowsLoopbackHTTP: Bool {
        guard let override = manifestURLOverride, let url = URL(string: override) else { return false }
        return Self.isLoopback(url)
    }

    static func beginAutomaticCheck(defaults: UserDefaults, now: Date = Date()) -> Bool {
        if let last = defaults.object(forKey: lastCheckKey) as? Date,
           now.timeIntervalSince(last) < 24 * 60 * 60 {
            return false
        }
        defaults.set(now, forKey: lastCheckKey)
        return true
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let left = versionComponents(lhs), let right = versionComponents(rhs) else { return nil }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func versionComponents(_ version: String) -> [Int]? {
        var result: [Int] = []
        for part in version.split(separator: ".", omittingEmptySubsequences: false) {
            guard part.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(part) else { return nil }
            result.append(number)
        }
        return result.isEmpty ? nil : result
    }

    static func decodeManifest(_ data: Data, allowsLoopbackHTTP: Bool) throws -> UpdateManifest {
        guard let manifest = try? JSONDecoder().decode(UpdateManifest.self, from: data),
              versionComponents(manifest.version) != nil, versionComponents(manifest.minimumMacOS) != nil,
              manifest.size > 0, canRequest(manifest.dmgUrl, allowsLoopbackHTTP: allowsLoopbackHTTP),
              manifest.sha256.utf8.count == 64,
              manifest.sha256.lowercased().utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw UpdateError.invalidManifest }
        return manifest
    }

    func latestVersion() async throws -> UpdateManifest? {
        guard let url = URL(string: manifestURLOverride ?? Self.defaultManifestURL),
              Self.canRequest(url, allowsLoopbackHTTP: allowsLoopbackHTTP) else { throw UpdateError.invalidManifest }
        let session = makeSession(resourceTimeout: 10, delegate: TransferDelegate(allowsLoopbackHTTP: allowsLoopbackHTTP))
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        try Self.validateResponse(response)
        let manifest = try Self.decodeManifest(data, allowsLoopbackHTTP: allowsLoopbackHTTP)
        guard Self.compareVersions(manifest.version, currentVersion) == .orderedDescending else { return nil }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let macOS = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        try manifest.validateCompatibility(architecture: architecture, macOS: macOS)
        return manifest
    }

    func download(_ manifest: UpdateManifest, to destination: URL,
                  onProgress: @escaping @Sendable (Int) -> Void) async throws {
        let transfer = ImageTransfer(allowsLoopbackHTTP: allowsLoopbackHTTP, destination: destination) { completed in
            let percent = Double(completed) / Double(manifest.size) * 100
            onProgress(Int(min(100, max(0, percent))))
        }
        let session = makeSession(resourceTimeout: 60 * 60, delegate: transfer)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: manifest.dmgUrl)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(task, continuation: continuation)
            }
        } onCancel: {
            transfer.cancel(task)
        }
        try Task.checkCancellation()
    }

    private func makeSession(resourceTimeout: TimeInterval, delegate: TransferDelegate) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "aer/\(currentVersion)"]
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private static func validateResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw UpdateError.serverResponse
        }
    }

    private static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    private static func canRequest(_ url: URL, allowsLoopbackHTTP: Bool) -> Bool {
        guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return url.scheme == "https" || (allowsLoopbackHTTP && url.scheme == "http" && isLoopback(url))
    }

    private class TransferDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let allowsLoopbackHTTP: Bool

        init(allowsLoopbackHTTP: Bool) {
            self.allowsLoopbackHTTP = allowsLoopbackHTTP
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let allowed = request.url.map { UpdateCheck.canRequest($0, allowsLoopbackHTTP: allowsLoopbackHTTP) } ?? false
            completionHandler(allowed ? request : nil)
        }
    }

    private final class ImageTransfer: TransferDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let onBytes: @Sendable (Int64) -> Void
        private let lock = NSLock()
        private var completion: CheckedContinuation<Void, Error>?
        private var cancelled = false
        // URLSession delivers the file and completion on the same serial delegate queue.
        private var fileResult: Result<Void, Error> = .failure(UpdateError.serverResponse)

        init(allowsLoopbackHTTP: Bool, destination: URL, onBytes: @escaping @Sendable (Int64) -> Void) {
            self.destination = destination
            self.onBytes = onBytes
            super.init(allowsLoopbackHTTP: allowsLoopbackHTTP)
        }

        func start(_ task: URLSessionDownloadTask, continuation: CheckedContinuation<Void, Error>) {
            lock.withLock {
                completion = continuation
                if cancelled { task.cancel() } else { task.resume() }
            }
        }

        func cancel(_ task: URLSessionDownloadTask) {
            lock.withLock {
                cancelled = true
                if completion != nil { task.cancel() }
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            onBytes(totalBytesWritten)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            fileResult = Result {
                guard let response = downloadTask.response else { throw UpdateError.serverResponse }
                try UpdateCheck.validateResponse(response)
                try FileManager.default.moveItem(at: location, to: destination)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let continuation = lock.withLock {
                defer { completion = nil }
                return completion
            }
            if let error { continuation?.resume(throwing: error) }
            else { continuation?.resume(with: fileResult) }
        }
    }
}
