import SwiftUI
import AppKit
import ImageIO

enum HomeImageContrast {
    static func usesDarkControls(_ image: NSImage?) -> Bool {
        guard let image, let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let top = source.cropping(to: CGRect(x: 0, y: 0, width: source.width, height: max(1, source.height / 4))) else { return false }
        var pixels = [UInt8](repeating: 0, count: 4 * 4 * 4)
        guard let context = CGContext(data: &pixels, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.interpolationQuality = .high
        context.draw(top, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        let average = stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { result, offset in
            result + (0.2126 * Double(pixels[offset]) + 0.7152 * Double(pixels[offset + 1]) + 0.0722 * Double(pixels[offset + 2])) / 255
        } / 16
        return average >= 0.55
    }
}

enum HomeBackground: String, CaseIterable, Identifiable {
    case none, dune, mist, twilight, sunrise, coast, solid, gradient, custom
    var id: String { rawValue }
    var colorMode: HomeBackgroundColors.Mode {
        switch self {
        case .solid: return .solid
        case .gradient: return .gradient
        default: return .preset
        }
    }

    static func selected(in preferences: Preferences) -> Self {
        switch preferences.appearance.homeColors.mode {
        case .solid: return .solid
        case .gradient: return .gradient
        case .preset: return Self(rawValue: preferences.homeBackground) ?? .none
        }
    }

    func colorScheme(for colors: HomeBackgroundColors, at fraction: CGFloat) -> ColorScheme? {
        switch self {
        case .solid:
            return SearchPageColor.isDark(NSColor(Color(hex: colors.solid))) ? .dark : .light
        case .gradient:
            let start = NSColor(Color(hex: colors.start))
            let end = NSColor(Color(hex: colors.end))
            let sample = start.blended(withFraction: fraction, of: end) ?? start
            return SearchPageColor.isDark(sample) ? .dark : .light
        default:
            return nil
        }
    }
    var title: String {
        switch self {
        case .none: return AerL10n.string("Plain")
        case .dune: return AerL10n.string("Dune")
        case .mist: return AerL10n.string("Mist")
        case .twilight: return AerL10n.string("Twilight")
        case .sunrise: return AerL10n.string("Sunrise")
        case .coast: return AerL10n.string("Coast")
        case .solid: return AerL10n.string("Custom color")
        case .gradient: return AerL10n.string("Custom gradient")
        case .custom: return AerL10n.string("Your image")
        }
    }
}

/// Native shapes stay sharp at every window size and need no network or image cache.
struct HomeBackgroundView: View {
    let background: HomeBackground
    let palette: AerPalette
    let dark: Bool
    var customImage: NSImage? = nil
    var customColors = HomeBackgroundColors()

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                palette.canvas
                if background == .custom, let image = customImage {
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: size.width, height: size.height).clipped()
                } else if background == .solid {
                    Color(hex: customColors.solid)
                } else if background == .gradient {
                    let points = gradientPoints
                    LinearGradient(colors: [Color(hex: customColors.start), Color(hex: customColors.end)],
                                   startPoint: points.0, endPoint: points.1)
                } else if background != .none && background != .custom {
                    let colors = colorsForBackground
                    LinearGradient(colors: [colors.0, colors.1, colors.2], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Ellipse().fill(colors.3.opacity(dark ? 0.32 : 0.5))
                        .frame(width: size.width * 1.25, height: size.height * 0.8)
                        .rotationEffect(.degrees(-12))
                        .offset(x: -size.width * 0.43, y: size.height * 0.45)
                    Ellipse().fill(colors.4.opacity(dark ? 0.30 : 0.45))
                        .frame(width: size.width * 1.15, height: size.height * 0.85)
                        .rotationEffect(.degrees(-15))
                        .offset(x: size.width * 0.58, y: -size.height * 0.50)
                    // A quiet centre keeps the aer. wordmark readable.
                    RadialGradient(colors: [palette.canvas.opacity(dark ? 0.48 : 0.58), .clear],
                                   center: .center, startRadius: 0, endRadius: max(size.width, size.height) * 0.55)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }.accessibilityHidden(true)
    }

    private var gradientPoints: (UnitPoint, UnitPoint) {
        switch customColors.direction {
        case .diagonal: return (.topLeading, .bottomTrailing)
        case .horizontal: return (.leading, .trailing)
        case .vertical: return (.top, .bottom)
        }
    }

    private var colorsForBackground: (Color, Color, Color, Color, Color) {
        switch (background, dark) {
        case (.dune, false): return (Color(aerBackgroundHex: 0xF4E6D8), Color(aerBackgroundHex: 0xEBD9C9), Color(aerBackgroundHex: 0xE7CBB9), Color(aerBackgroundHex: 0xDAAD93), Color(aerBackgroundHex: 0xF7ECE1))
        case (.mist, false): return (Color(aerBackgroundHex: 0xDDE9E1), Color(aerBackgroundHex: 0xD2E3DF), Color(aerBackgroundHex: 0xC8D9D5), Color(aerBackgroundHex: 0xA5C7BC), Color(aerBackgroundHex: 0xEAF3EB))
        case (.twilight, false): return (Color(aerBackgroundHex: 0xE8E1EF), Color(aerBackgroundHex: 0xE2D8E8), Color(aerBackgroundHex: 0xD5D9ED), Color(aerBackgroundHex: 0xC3B3D7), Color(aerBackgroundHex: 0xF3E5EA))
        case (.dune, true): return (Color(aerBackgroundHex: 0x342720), Color(aerBackgroundHex: 0x463126), Color(aerBackgroundHex: 0x2D2926), Color(aerBackgroundHex: 0x9D6549), Color(aerBackgroundHex: 0x8A6047))
        case (.mist, true): return (Color(aerBackgroundHex: 0x1C302D), Color(aerBackgroundHex: 0x273E3A), Color(aerBackgroundHex: 0x1E292A), Color(aerBackgroundHex: 0x46776B), Color(aerBackgroundHex: 0x3F665D))
        case (.twilight, true): return (Color(aerBackgroundHex: 0x282532), Color(aerBackgroundHex: 0x393044), Color(aerBackgroundHex: 0x252A39), Color(aerBackgroundHex: 0x705B8B), Color(aerBackgroundHex: 0x735568))
        case (.sunrise, false): return (Color(aerBackgroundHex: 0xF8D9DC), Color(aerBackgroundHex: 0xF3C9D8), Color(aerBackgroundHex: 0xE0D4F2), Color(aerBackgroundHex: 0xEBA6BB), Color(aerBackgroundHex: 0xFFF1DE))
        case (.sunrise, true): return (Color(aerBackgroundHex: 0x432E40), Color(aerBackgroundHex: 0x543345), Color(aerBackgroundHex: 0x333047), Color(aerBackgroundHex: 0xA65E79), Color(aerBackgroundHex: 0x856070))
        case (.coast, false): return (Color(aerBackgroundHex: 0xD7E5F4), Color(aerBackgroundHex: 0xBCD3E8), Color(aerBackgroundHex: 0xB9DCD7), Color(aerBackgroundHex: 0x8DB4D0), Color(aerBackgroundHex: 0xE7F0F5))
        case (.coast, true): return (Color(aerBackgroundHex: 0x23344B), Color(aerBackgroundHex: 0x29445A), Color(aerBackgroundHex: 0x253F40), Color(aerBackgroundHex: 0x477493), Color(aerBackgroundHex: 0x516C83))
        case (.none, _), (.custom, _), (.solid, _), (.gradient, _):
            return (palette.canvas, palette.canvas, palette.canvas, .clear, .clear)
        }
    }
}

struct HomeWallpaper: Identifiable {
    let id: UUID?
    let url: URL
    let thumbnail: NSImage

    static func load(directory: URL?, legacy: URL?) -> [Self] {
        let legacyWallpaper = legacy.flatMap { url in
            HomeImageImport.thumbnail(from: url).map { Self(id: nil, url: url, thumbnail: $0) }
        }
        guard let directory,
              let urls = try? FileManager.default.contentsOfDirectory(at: directory,
                  includingPropertiesForKeys: [.creationDateKey, .isRegularFileKey], options: .skipsHiddenFiles) else {
            return [legacyWallpaper].compactMap { $0 }
        }
        let saved = urls.compactMap { url -> (wallpaper: Self, date: Date)? in
            guard url.pathExtension == "jpg", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let properties = try? url.resourceValues(forKeys: [.creationDateKey, .isRegularFileKey]),
                  properties.isRegularFile == true, let thumbnail = HomeImageImport.thumbnail(from: url) else { return nil }
            return (Self(id: id, url: url, thumbnail: thumbnail), properties.creationDate ?? .distantPast)
        }
        .sorted { ($0.date, $0.wallpaper.url.lastPathComponent) < ($1.date, $1.wallpaper.url.lastPathComponent) }
        .map(\.wallpaper)
        return [legacyWallpaper].compactMap { $0 } + saved
    }
}

enum HomeImageImport {
    static func thumbnail(from url: URL) -> NSImage? {
        downsample(url, maximumSize: 480).map { NSImage(cgImage: $0, size: .zero) }
    }

    static func save(from sourceURL: URL, to destination: URL) throws -> NSImage {
        let size = try sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 50_000_000,
              let image = downsample(sourceURL, maximumSize: 2560),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.88])
        else { throw CoreStoreError(message: "Could not import this image.") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        return NSImage(cgImage: image, size: .zero)
    }

    private static func downsample(_ url: URL, maximumSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumSize
        ] as CFDictionary)
    }
}

private extension Color {
    init(aerBackgroundHex value: UInt32) {
        self.init(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
}
