import Foundation

/// Durable metadata only. WebKit resume data lives in an owned sidecar file
/// addressed by resumeKey, and is never encoded into the browser database.
struct DownloadHistoryRecord: Codable, Equatable {
    var id: String
    var filename: String
    var destinationURL: URL?
    /// Set only for an initiating request that is safe to replay as HTTP(S) GET.
    var sourceURL: URL?
    var receivedBytes: Int64
    var totalBytes: Int64?
    var status: String
    var resumeKey: String?
    var updatedAt: Double

    init(
        id: String = UUID().uuidString,
        filename: String,
        destinationURL: URL? = nil,
        sourceURL: URL? = nil,
        receivedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        status: String,
        resumeKey: String? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.filename = filename
        self.destinationURL = destinationURL
        self.sourceURL = sourceURL
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.status = status
        self.resumeKey = resumeKey
        self.updatedAt = updatedAt
    }
}
