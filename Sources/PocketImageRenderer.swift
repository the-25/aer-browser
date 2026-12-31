#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PocketEdits: Equatable, Sendable {
    var turns: Int = 0
    var flipped = false
    // Top-left unit coordinates in the image after mirroring and rotation.
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var brightness: Double = 0
    var contrast: Double = 1
    var saturation: Double = 1
}

enum PocketImageRenderer {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func preview(_ image: CGImage, edits: PocketEdits) throws -> CGImage {
        try render(CIImage(cgImage: image), edits: edits, flatten: false)
    }

    static func encode(_ file: URL, edits: PocketEdits, jpeg: Bool, quality: Double) throws -> Data {
        // Preview thumbnails already include orientation. Apply it once to the original too.
        guard let input = CIImage(contentsOf: file, options: [.applyOrientationProperty: true]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let output = try render(input, edits: edits, flatten: jpeg)
        let data = NSMutableData()
        let type = jpeg ? UTType.jpeg : UTType.png
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let options: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: min(1, max(0, quality))] : [:]
        CGImageDestinationAddImage(destination, output, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    private static func render(_ input: CIImage, edits: PocketEdits, flatten: Bool) throws -> CGImage {
        var image = edits.flipped ? input.oriented(.upMirrored) : input
        switch (edits.turns % 4 + 4) % 4 {
        case 1: image = image.oriented(.right)
        case 2: image = image.oriented(.down)
        case 3: image = image.oriented(.left)
        default: break
        }

        let bounds = image.extent
        let crop = edits.crop.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !crop.isEmpty, !bounds.isEmpty, !bounds.isInfinite else { throw CocoaError(.fileReadCorruptFile) }
        // Core Image counts rows from the bottom. Round edges to avoid introducing
        // an extra row when a normalized coordinate falls just past a pixel.
        let left = min(bounds.width - 1, (crop.minX * bounds.width).rounded())
        let top = min(bounds.height - 1, (crop.minY * bounds.height).rounded())
        let right = max(left + 1, (crop.maxX * bounds.width).rounded())
        let bottom = max(top + 1, (crop.maxY * bounds.height).rounded())
        let region = CGRect(x: bounds.minX + left, y: bounds.maxY - bottom,
                            width: right - left, height: bottom - top)
        image = image.cropped(to: region)
        if edits.brightness != 0 || edits.contrast != 1 || edits.saturation != 1 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: edits.brightness,
                kCIInputContrastKey: edits.contrast,
                kCIInputSaturationKey: edits.saturation
            ])
        }
        if flatten {
            image = image.composited(over: CIImage(color: .white).cropped(to: region))
        }
        guard let result = context.createCGImage(image, from: region) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
}
#endif
