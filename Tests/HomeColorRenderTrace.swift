import AppKit
import CoreMedia
import CoreImage
import CoreVideo
import ScreenCaptureKit

/// Diagnostic only. Captures the exact synthetic fixture window, never a
/// display. Retains three small pixel measurements per frame, not images.
final class HomeColorRenderTrace: NSObject, SCStreamOutput {
    struct Frame {
        let time: Double
        let whiteX: Double?
        let light: Double?
        let accentPixels: Int?
    }

    private let lock = NSLock()
    private var frames: [Frame] = []
    private let row: CGRect?
    private let patch: CGRect?
    private let focusArea: CGRect?
    private let span: CGSize
    private let destination: URL?
    private var dumped = false

    private init(row: CGRect?, patch: CGRect?, focusArea: CGRect?, span: CGSize, destination: URL?) {
        self.row = row
        self.patch = patch
        self.focusArea = focusArea
        self.span = span
        self.destination = destination
    }

    @MainActor static func start(window: NSWindow, markerRow: CGRect?, previewPatch: CGRect?, label: String, focusArea: CGRect? = nil) async throws -> (SCStream, HomeColorRenderTrace) {
        guard CGPreflightScreenCaptureAccess() else {
            throw TestFailure(description: "Screen capture is not permitted; capture was not requested")
        }
        let id = CGWindowID(window.windowNumber)
        let contents = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let own = contents.windows.first(where: { $0.windowID == id }),
              own.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier else {
            throw TestFailure(description: "The diagnostic window itself must be visible and owned by this process")
        }
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let config = SCStreamConfiguration()
        config.width = max(1, Int(own.frame.width.rounded()))
        config.height = max(1, Int(own.frame.height.rounded()))
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.queueDepth = 6
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = false
        let image = ProcessInfo.processInfo.environment["AER_COLOR_TRACE_PNG_DIR"].map {
            URL(fileURLWithPath: $0).appendingPathComponent(label + ".png")
        }
        print("CAPTURE \(label) appFrame=\(window.frame) captureFrame=\(own.frame) filter=\(filter.contentRect) nominal=\(config.width)x\(config.height)")
        let fixture = HomeColorRenderTrace(row: markerRow, patch: previewPatch, focusArea: focusArea, span: window.frame.size, destination: image)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(fixture, type: .screen, sampleHandlerQueue: DispatchQueue(label: "aer.color-render-trace"))
        try await stream.startCapture()
        return (stream, fixture)
    }

    func read() -> [Frame] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen, let image = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let data = attachments.first, let status = data[.status] as? Int,
              status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue else { return }
        let timestamp = sample.presentationTimeStamp.seconds
        guard timestamp.isFinite, timestamp > 0 else { return }
        if let destination, !dumped, status == SCFrameStatus.complete.rawValue {
            dumped = true
            let ci = CIImage(cvPixelBuffer: image)
            if let shot = CIContext().createCGImage(ci, from: ci.extent),
               let png = NSBitmapImageRep(cgImage: shot).representation(using: .png, properties: [:]) {
                try? png.write(to: destination)
            }
        }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image), bytes = CVPixelBufferGetBytesPerRow(image)
        let sx = Double(width) / span.width, sy = Double(height) / span.height
        let buffer = base.assumingMemoryBound(to: UInt8.self)
        func pixel(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let offset = y * bytes + x * 4
            return (buffer[offset + 2], buffer[offset + 1], buffer[offset])
        }
        var sum = 0.0, count = 0
        if let row {
            let y = min(height - 1, max(0, Int((row.midY * sy).rounded())))
            let first = max(0, Int(row.minX * sx)), last = min(width, Int(row.maxX * sx))
            if first < last {
                for x in first..<last {
                    let (r,g,b) = pixel(x, y)
                    if min(r,g,b) > 225 {
                        count += 1
                        sum += Double(x) / sx
                    }
                }
            }
        }
        var light: Double?
        if let patch {
            var l = 0.0, n = 0
            let xs = max(0, Int(patch.minX * sx))..<max(0, min(width, Int(patch.maxX * sx)))
            let ys = max(0, Int(patch.minY * sy))..<max(0, min(height, Int(patch.maxY * sy)))
            for y in ys { for x in xs {
                let (r,g,b) = pixel(x, y)
                l += 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
                n += 1
            } }
            if n > 0 { light = l / Double(n) }
        }
        let accentPixels = focusArea.map { area -> Int in
            var n = 0
            let xs = max(0, Int(area.minX * sx))..<max(0, min(width, Int(area.maxX * sx)))
            let ys = max(0, Int(area.minY * sy))..<max(0, min(height, Int(area.maxY * sy)))
            for y in ys { for x in xs {
                let (r, g, b) = pixel(x, y)
                if Int(b) - Int(r) > 35 && Int(b) - Int(g) > 18 { n += 1 }
            } }
            return n
        }
        let frame = Frame(time: timestamp, whiteX: count >= 2 && count < 28 ? sum / Double(count) : nil,
                          light: light, accentPixels: accentPixels)
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    static func milliseconds(_ seconds: Double?) -> String {
        seconds.map { String(format: "%.1f", $0 * 1_000) } ?? "none"
    }

    static func quantile(_ values: [Double], _ fraction: Double) -> Double? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        return sorted[Int(Double(sorted.count - 1) * fraction)]
    }
}
