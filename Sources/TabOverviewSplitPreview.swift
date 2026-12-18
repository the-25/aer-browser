#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
import AppKit

/// Composes already-cached pane thumbnails without mounting or loading a page.
@MainActor enum TabOverviewSplitPreview {
    static func make(layout: SplitLayout, imageFor: (String) -> NSImage?,
                     titleFor: (String) -> String, canvas: CGSize) -> NSImage? {
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width >= 1, canvas.height >= 1 else { return nil }
        let geometry = layout.geometry(in: CGRect(origin: .zero, size: canvas))
        guard geometry.pages.count > 1 else { return nil }

        let scale = min(1, 720 / max(canvas.width, canvas.height))
        let width = max(1, Int((canvas.width * scale).rounded()))
        let height = max(1, Int((canvas.height * scale).rounded()))
        let size = CGSize(width: width, height: height)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.imageInterpolation = .high
        NSColor(calibratedWhite: 0.14, alpha: 1).setFill()
        NSBezierPath(rect: CGRect(origin: .zero, size: size)).fill()

        let scaleX = size.width / canvas.width
        let scaleY = size.height / canvas.height
        for pane in geometry.pages where !pane.frame.isEmpty {
            // SplitLayout uses SwiftUI's top-left origin. The bitmap draws in AppKit coordinates.
            let frame = CGRect(x: pane.frame.minX * scaleX, y: (canvas.height - pane.frame.maxY) * scaleY,
                               width: pane.frame.width * scaleX, height: pane.frame.height * scaleY)
            if let image = imageFor(pane.id), image.size.width.isFinite, image.size.height.isFinite,
               image.size.width >= 1, image.size.height >= 1 {
                let fit = max(frame.width / image.size.width, frame.height / image.size.height)
                let imageSize = CGSize(width: image.size.width * fit, height: image.size.height * fit)
                let destination = CGRect(x: frame.midX - imageSize.width / 2, y: frame.maxY - imageSize.height,
                                         width: imageSize.width, height: imageSize.height)
                context.cgContext.saveGState()
                context.cgContext.clip(to: frame)
                image.draw(in: destination, from: .zero, operation: .sourceOver, fraction: 1,
                           respectFlipped: false, hints: nil)
                context.cgContext.restoreGState()
            } else {
                drawFallback(titleFor(pane.id), in: frame)
            }
        }

        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    private static func drawFallback(_ title: String, in frame: CGRect) {
        NSColor(calibratedWhite: 0.23, alpha: 1).setFill()
        NSBezierPath(rect: frame).fill()
        guard frame.width >= 25, frame.height >= 16 else { return }
        let font = NSFont.systemFont(ofSize: min(18, max(9, frame.height / 9)), weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingMiddle
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let label = NSAttributedString(string: String(title.prefix(96)), attributes: [
            .font: font, .foregroundColor: NSColor(calibratedWhite: 0.85, alpha: 1), .paragraphStyle: paragraph
        ])
        label.draw(with: CGRect(x: frame.minX + 5, y: frame.midY - lineHeight / 2,
                                width: frame.width - 10, height: lineHeight),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}
#endif
