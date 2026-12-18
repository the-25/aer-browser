import Foundation
import Darwin

/// URLSession's serial delegate queue owns the sink. Enforce bounds on each
/// delivered chunk, even for unknown lengths. Once mapped the file is unlinked.
final class StoreTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: URL
    private let results: AsyncThrowingStream<Data, Error>.Continuation
    private var writer: FileHandle?
    private var count = 0
    private var failure: Error?
    private var expected: Int64 = -1

    private init(result: AsyncThrowingStream<Data, Error>.Continuation) throws {
        results = result
        output = FileManager.default.temporaryDirectory.appendingPathComponent("aer-store-" + UUID().uuidString)
        let fd = Darwin.open(output.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw StoreFailure.storage }
        writer = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        super.init()
    }

    private func cleanUp() {
        try? writer?.close()
        writer = nil
        try? FileManager.default.removeItem(at:output)
    }

    deinit { if writer != nil { cleanUp() } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              StoreSite.allowsPayload(http.url), count == 0 else {
            failure = StoreFailure.download; completionHandler(.cancel); return
        }
        expected = http.expectedContentLength
        guard expected <= StorePackage.transferLimit else {
            failure = StoreFailure.size; completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let writer else { return }
        guard data.count <= StorePackage.transferLimit - count else {
            failure = StoreFailure.size; dataTask.cancel(); return
        }
        do {
            try writer.write(contentsOf:data)
            count += data.count
        } catch {
            failure = StoreFailure.storage
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { cleanUp() }
        do {
            if let issue = failure ?? error { throw issue }
            guard count > 0, expected < 0 || expected == count,
                  let http = task.response as? HTTPURLResponse, http.statusCode == 200,
                  StoreSite.allowsPayload(http.url) else { throw StoreFailure.download }
            try writer?.close()
            writer = nil
            let bytes = try Data(contentsOf:output,options:.alwaysMapped)
            guard bytes.count == count else { throw StoreFailure.storage }
            results.yield(bytes)
            results.finish()
        } catch { results.finish(throwing:error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(StoreSite.allowsPayload(request.url) && request.httpMethod == "GET" ? request : nil)
    }

    static func download(id: String) async throws -> Data {
        guard StoreSite.validID(id), let source = URL(string:
            "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=145.0.0.0&acceptformat=crx3&x=id%3D\(id)%26uc")
        else { throw StoreFailure.wrongSite }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 75
        try Task.checkCancellation()
        let (stream,result) = AsyncThrowingStream<Data, Error>.makeStream()
        let delegate = try StoreTransfer(result:result)
        let session = URLSession(configuration:config, delegate:delegate, delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url:source)
        request.setValue("identity", forHTTPHeaderField:"Accept-Encoding")
        session.dataTask(with:request).resume()
        for try await bytes in stream {
            try Task.checkCancellation()
            return bytes
        }
        try Task.checkCancellation()
        throw StoreFailure.download
    }
}
