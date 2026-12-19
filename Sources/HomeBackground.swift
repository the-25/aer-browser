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

/// Shared sRGB math for the editor, rendered wallpaper, and readable ink.
struct HomeColorRGB {
    let red: Double
    let green: Double
    let blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = Self.unit(red)
        self.green = Self.unit(green)
        self.blue = Self.unit(blue)
    }

    init(_ rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    var hex: UInt32 {
        UInt32((red * 255).rounded()) << 16 | UInt32((green * 255).rounded()) << 8 | UInt32((blue * 255).rounded())
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    static func unit(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    static func parseHex(_ input: String) -> UInt32? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        let digits = Array(text.utf8)
        guard digits.count == 3 || digits.count == 6,
              digits.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        if digits.count == 3 {
            return UInt32(String(decoding: digits.flatMap { [$0, $0] }, as: UTF8.self), radix: 16)
        }
        return UInt32(text, radix: 16)
    }

    func mixed(with end: Self, by fraction: Double) -> Self {
        Self(red: red + (end.red - red) * fraction,
             green: green + (end.green - green) * fraction,
             blue: blue + (end.blue - blue) * fraction)
    }

    var luminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func prefersLightInk(light: UInt32 = 0xFFFFFF, dark: UInt32 = 0x000000) -> Bool {
        func contrast(_ other: Double, _ current: Double) -> Double {
            (max(other, current) + 0.05) / (min(other, current) + 0.05)
        }
        let current = luminance
        return contrast(Self(light).luminance, current) > contrast(Self(dark).luminance, current)
    }

    var hue: Double? {
        let high = max(red, green, blue)
        let delta = high - min(red, green, blue)
        guard delta > 0 else { return nil }
        let sector = high == red ? (green - blue) / delta :
            high == green ? (blue - red) / delta + 2 : (red - green) / delta + 4
        return (sector + 6).truncatingRemainder(dividingBy: 6) / 6
    }

    static func fromHue(_ hue: Double, chroma: Double, minimum: Double) -> Self {
        let sector = unit(hue) * 6
        let intermediate = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let rgb: (Double, Double, Double)
        switch Int(sector) % 6 {
        case 0: rgb = (chroma, intermediate, 0)
        case 1: rgb = (intermediate, chroma, 0)
        case 2: rgb = (0, chroma, intermediate)
        case 3: rgb = (0, intermediate, chroma)
        case 4: rgb = (intermediate, 0, chroma)
        default: rgb = (chroma, 0, intermediate)
        }
        return Self(red: rgb.0 + minimum, green: rgb.1 + minimum, blue: rgb.2 + minimum)
    }

    func adjusted(brightness: Int, saturation: Int) -> Self {
        guard brightness != 0 || saturation != 0 else { return self }
        let high = max(red, green, blue)
        let low = min(red, green, blue)
        let originalLightness = (high + low) / 2
        func move(_ value: Double, _ adjustment: Int) -> Double {
            let amount = Double(min(100, max(-100, adjustment))) / 100
            return value + amount * (amount < 0 ? value : 1 - value)
        }
        let lightness = move(originalLightness, brightness)
        guard let hue else { return Self(red: lightness, green: lightness, blue: lightness) }
        let sourceSaturation = (high - low) / (1 - abs(2 * originalLightness - 1))
        let chroma = (1 - abs(2 * lightness - 1)) * move(sourceSaturation, saturation)
        return Self.fromHue(hue, chroma: chroma, minimum: lightness - chroma / 2)
    }
}

extension HomeBackgroundColors {
    var resolvedSolid: UInt32 {
        HomeColorRGB(solid).adjusted(brightness: brightness, saturation: saturation).hex
    }

    var resolvedGradient: (start: UInt32, end: UInt32) {
        let first = HomeColorRGB(start).adjusted(brightness: brightness, saturation: saturation)
        let last = HomeColorRGB(end).adjusted(brightness: brightness, saturation: saturation)
        guard contrast != 0 else { return (first.hex, last.hex) }
        let middle = first.mixed(with: last, by: 0.5)
        let separation = 1 + Double(min(100, max(-100, contrast))) / 100
        return (middle.mixed(with: first, by: separation).hex, middle.mixed(with: last, by: separation).hex)
    }

    func resolvedColor(for background: HomeBackground, at fraction: CGFloat) -> HomeColorRGB? {
        switch background {
        case .solid: return HomeColorRGB(resolvedSolid)
        case .gradient:
            let endpoints = resolvedGradient
            return HomeColorRGB(endpoints.start).mixed(with: HomeColorRGB(endpoints.end),
                                                        by: HomeColorRGB.unit(Double(fraction)))
        default: return nil
        }
    }
}

enum HomeBackground: String, CaseIterable, Identifiable {
    case none, dune, mist, twilight, sunrise, coast, polarNight, satinRibbon, pearl, solid, gradient, custom
    var isWinter: Bool { self == .polarNight || self == .satinRibbon || self == .pearl }

    func select(in preferences: inout Preferences) {
        preferences.appearance.homeColors.mode = colorMode
        // Keep the legacy SQLite preset valid for versions without seasonal artwork.
        preferences.appearance.winterWallpaper = isWinter ? rawValue : nil
        if colorMode == .preset { preferences.homeBackground = isWinter ? Self.none.rawValue : rawValue }
    }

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
        case .preset:
            if preferences.homeBackground == Self.none.rawValue,
               let name = preferences.appearance.winterWallpaper,
               let winter = Self(rawValue: name), winter.isWinter { return winter }
            return Self(rawValue: preferences.homeBackground) ?? .none
        }
    }

    func colorScheme(for colors: HomeBackgroundColors, at fraction: CGFloat) -> ColorScheme? {
        if isWinter { return self == .pearl ? .light : .dark }
        guard let sample = colors.resolvedColor(for: self, at: fraction) else { return nil }
        return sample.prefersLightInk(light: 0xF1F1F1, dark: 0x292929) ? .dark : .light
    }
    var title: String {
        switch self {
        case .none: return AerL10n.string("Plain")
        case .dune: return AerL10n.string("Dune")
        case .mist: return AerL10n.string("Mist")
        case .twilight: return AerL10n.string("Twilight")
        case .sunrise: return AerL10n.string("Sunrise")
        case .polarNight: return AerL10n.string("Polar night")
        case .satinRibbon: return AerL10n.string("Scarlet ribbon")
        case .pearl: return AerL10n.string("Pearl")
        case .coast: return AerL10n.string("Coast")
        case .solid: return AerL10n.string("Custom color")
        case .gradient: return AerL10n.string("Custom gradient")
        case .custom: return AerL10n.string("Your image")
        }
    }
}

/// Pointer-rate edits belong to the color surfaces, not BrowserModel's
/// publisher (which also drives the entire browser and Settings).
@MainActor final class HomeColorPreviewState: ObservableObject {
    @Published private(set) var draft: HomeBackgroundColors?

    func update(_ next: HomeBackgroundColors?) {
        if draft != next { draft = next }
    }

    func colors(stored: HomeBackgroundColors) -> HomeBackgroundColors {
        if let draft, draft.mode == stored.mode { return draft }
        return stored
    }
}

@MainActor struct HomeColorPreviewLayer<Content: View>: View {
    @ObservedObject var preview: HomeColorPreviewState
    let stored: HomeBackgroundColors
    @ViewBuilder let content: (HomeBackgroundColors) -> Content

    var body: some View { content(preview.colors(stored: stored)) }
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
                } else if background.isWinter {
                    Canvas(opaque: true) { context, size in
                        guard size.width > 0, size.height > 0 else { return }
                        context.withCGContext { c in
                            c.scaleBy(x: size.width / 1920, y: size.height / 1080)
                            switch background {
                            case .polarNight: drawPolarNight(c)
                            case .satinRibbon: drawSatinRibbon(c)
                            case .pearl: drawPearl(c, aspect: size.width / size.height)
                            default: break
                            }
                        }
                    }
                } else if background == .solid {
                    Color(hex: customColors.resolvedSolid)
                } else if background == .gradient {
                    let points = gradientPoints
                    let endpoints = customColors.resolvedGradient
                    LinearGradient(colors: [Color(hex: endpoints.start), Color(hex: endpoints.end)],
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
        case (.polarNight, _), (.satinRibbon, _), (.pearl, _), (.none, _), (.custom, _), (.solid, _), (.gradient, _):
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
