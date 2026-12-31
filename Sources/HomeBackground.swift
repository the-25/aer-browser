import SwiftUI
import AppKit
import ImageIO
import AVFoundation
import Darwin

/// A small summed-area table lets each panel sample the visible part of a
/// scaled-to-fill photo in constant time, even while the window is resized.
struct HomePhotoContrast {
    struct Region {
        let luminance: Double
        let deviation: Double

        // The two neutral browser inks have equal contrast near this luminance.
        var usesDarkControls: Bool { luminance >= 0.21 }
        var scheme: ColorScheme { usesDarkControls ? .light : .dark }

        // Toolbar glyphs sit directly on the photo, even with Liquid Glass enabled.
        func headerOpacity(transmission: Double) -> Double {
            let base = tintOpacity(transmission: transmission, liquid: false)
            return base + (1 - base) * min(0.24, deviation * 1.6)
        }

        // Give mid-tones and busy textures more backing. A material already
        // diffuses fine detail, so it needs less tint than a transparent rail.
        func tintOpacity(transmission: Double, liquid: Bool) -> Double {
            let midtone = max(0, 1 - abs(luminance - 0.21) / 0.21)
            let need = min(1, 0.65 * midtone + 2 * deviation)
            let tint = liquid ? 0.03 + 0.18 * need : 0.08 + 0.30 * need
            return 1 - HomeColorRGB.unit(transmission) * (1 - tint)
        }
    }

    private static let resolution = 32
    private let aspect: CGFloat
    private let sums: [SIMD2<Double>]

    init(_ image: NSImage?) {
        let n = Self.resolution
        guard let source = image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let rgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else {
            aspect = 1
            sums = []
            return
        }
        aspect = CGFloat(source.width) / CGFloat(source.height)
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: n, height: n))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var table = [SIMD2<Double>](repeating: .zero, count: (n + 1) * (n + 1))
        for y in 0..<n {
            var row = SIMD2<Double>.zero
            for x in 0..<n {
                let i = 4 * (y * n + x)
                let value = HomeColorRGB(red: Double(pixels[i]) / 255, green: Double(pixels[i + 1]) / 255,
                                         blue: Double(pixels[i + 2]) / 255).luminance
                row += SIMD2(value, value * value)
                let index = y * (n + 1) + x + 1
                table[index + n + 1] = table[index] + row
            }
        }
        withExtendedLifetime(context) {}
        sums = table
    }

    func sample(_ rect: CGRect, in size: CGSize, zoom: Int = 100) -> Region {
        guard !sums.isEmpty, size.width > 0, size.height > 0 else {
            return Region(luminance: 0, deviation: 0)
        }
        let n = Self.resolution
        let height = max(size.height, size.width / aspect) * HomeWallpaper.scale(zoom)
        let width = height * aspect
        func coordinate(_ offset: CGFloat, _ extent: CGFloat) -> Int {
            min(n, max(0, Int(((offset / extent + 0.5) * CGFloat(n)).rounded())))
        }
        let x0 = min(n - 1, coordinate(rect.minX - size.width / 2, width))
        let y0 = min(n - 1, coordinate(rect.minY - size.height / 2, height))
        let x1 = max(x0 + 1, coordinate(rect.maxX - size.width / 2, width))
        let y1 = max(y0 + 1, coordinate(rect.maxY - size.height / 2, height))
        func sum(_ x: Int, _ y: Int) -> SIMD2<Double> { sums[y * (n + 1) + x] }
        let total = sum(x1, y1) - sum(x0, y1) - sum(x1, y0) + sum(x0, y0)
        let average = total / Double((x1 - x0) * (y1 - y0))
        return Region(luminance: average.x, deviation: sqrt(max(0, average.y - average.x * average.x)))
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
    case none, aer, opal, frost, dune, mist, twilight, sunrise, coast, polarNight, satinRibbon, pearl, solid, gradient, custom
    static let presets: [Self] = [.aer, .opal, .frost]
    // Resolve at display time so changing palettes never overwrites the previous style.
    static func presets(for palette: AppBrand.Palette) -> [Self] {
        palette == .silver ? [.opal] : presets
    }

    func displayed(for palette: AppBrand.Palette) -> Self {
        isBrand && palette == .silver ? .opal : self
    }

    var isBrand: Bool { Self.presets.contains(self) }
    var isWinter: Bool { self == .polarNight || self == .satinRibbon || self == .pearl }

    func select(in preferences: inout Preferences) {
        preferences.appearance.homeColors.mode = colorMode
        // The SQLite preset column only accepts the original built-in names.
        preferences.appearance.brandWallpaper = isBrand ? rawValue : nil
        preferences.appearance.winterWallpaper = isWinter ? rawValue : nil
        if colorMode == .preset { preferences.homeBackground = (isBrand || isWinter) ? Self.none.rawValue : rawValue }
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
            // Plain was the old default. Only replace built-ins, never a photo or custom color.
            if preferences.homeBackground == Self.none.rawValue {
                if let name = preferences.appearance.brandWallpaper,
                   let brand = Self(rawValue: name), brand.isBrand { return brand }
                if let name = preferences.appearance.winterWallpaper,
                   let winter = Self(rawValue: name), winter.isWinter { return .frost }
                // The discontinued "glass" preset also falls back to the subtle bird.
                return .aer
            }
            return Self(rawValue: preferences.homeBackground) ?? .aer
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
        case .aer: return AerL10n.string("Subtle")
        case .opal: return AerL10n.string("Colorful")
        case .frost: return AerL10n.string("Snowflake")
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
    @Published var transparencyDraft: Int?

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
    var artwork: WallpaperArtwork? = nil
    var fixedBirdOnRight: Bool? = nil
    // Only the live window supplies a backdrop. Tiles and overview renders stay opaque.
    var windowTransmission: Double = 0

    struct DepartingPhoto: Identifiable {
        let id: Int
        let image: NSImage
        let direction: CGFloat
        var zoom = 100
        var fading = false
    }
    var departingPhotos: [DepartingPhoto] = []
    var videoURL: URL?
    var zoom = 100

    private var artworkOpacity: Double {
        let amount = min(1, max(0, windowTransmission))
        // A global transparency setting tuned for illustrations can wash out photographs.
        if background == .custom { return 1 - amount * 0.08 }
        if background.isBrand { return 1 - amount * (dark ? 0.65 : 0.74) }
        return 1 - amount * (dark ? 0.40 : 0.46)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                if !background.isBrand { palette.canvas }
                if background == .custom, let image = customImage {
                    // The new photo stays opaque under every outgoing frame. Apply window
                    // transmission once to the whole stack, even during a quick reversal.
                    ZStack {
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: size.width, height: size.height).clipped()
                        if let videoURL {
                            WallpaperVideoView(url: videoURL)
                                .id(videoURL)
                                .frame(width: size.width, height: size.height)
                                .allowsHitTesting(false)
                        }
                    }
                    .scaleEffect(HomeWallpaper.scale(zoom))
                    ForEach(departingPhotos) { photo in
                        Image(nsImage: photo.image).resizable().scaledToFill()
                            .frame(width: size.width, height: size.height).clipped()
                            .scaleEffect(HomeWallpaper.scale(photo.zoom))
                            .clipped()
                            .scaleEffect(photo.fading ? 1.045 : 1,
                                         anchor: photo.direction > 0 ? .trailing : .leading)
                            .opacity(photo.fading ? 0 : 1)
                            .transition(.identity)
                    }
                } else if background.isBrand {
                    BirdWallpaper(artwork: artwork, style: background, dark: dark, fixedBirdOnRight: fixedBirdOnRight, paperOpacity: artworkOpacity)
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
            // Bird wallpapers tint only the paper so the silhouette retains its contrast.
            .compositingGroup()
            .opacity(background.isBrand ? 1 : artworkOpacity)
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
        case (.aer, _), (.opal, _), (.frost, _), (.polarNight, _), (.satinRibbon, _), (.pearl, _), (.none, _), (.custom, _), (.solid, _), (.gradient, _):
            return (palette.canvas, palette.canvas, palette.canvas, .clear, .clear)
        }
    }
}

struct HomeWallpaper: Identifiable {
    let id: UUID?
    let url: URL
    let thumbnail: NSImage
    var videoURL: URL?
    private(set) var zoom = 100

    // Keep one percentage on the profile's JPEG (also the poster for movies).
    // Removing an item removes its setting, including for the legacy file without an ID.
    private static let zoomAttribute = "dev.aer.wallpaperZoom"
    static let zoomRange = 100...200

    init(id: UUID?, url: URL, thumbnail: NSImage, videoURL: URL? = nil) {
        self.id = id
        self.url = url
        self.thumbnail = thumbnail
        self.videoURL = videoURL
        var byte: UInt8 = 0
        if getxattr(url.path, Self.zoomAttribute, &byte, 1, 0, XATTR_NOFOLLOW) == 1,
           Self.zoomRange.contains(Int(byte)) {
            zoom = Int(byte)
        }
    }

    static func scale(_ percent: Int) -> CGFloat {
        CGFloat(min(zoomRange.upperBound, max(zoomRange.lowerBound, percent))) / 100
    }

    mutating func setZoom(_ percent: Int) throws {
        let value = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, percent))
        guard value != zoom else { return }
        var byte = UInt8(value)
        guard setxattr(url.path, Self.zoomAttribute, &byte, 1, 0, XATTR_NOFOLLOW) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        zoom = value
    }

    static func load(directory: URL?, legacy: URL?) -> [Self] {
        let legacyWallpaper = legacy.flatMap { url in
            HomeImageImport.thumbnail(from: url).map { Self(id: nil, url: url, thumbnail: $0) }
        }
        guard let directory,
              let urls = try? FileManager.default.contentsOfDirectory(at: directory,
                  includingPropertiesForKeys: [.creationDateKey, .isRegularFileKey], options: .skipsHiddenFiles) else {
            return [legacyWallpaper].compactMap { $0 }
        }
        let files = Set(urls)
        // 1.3.4 only knows the poster. It can remove it while the movie remains.
        for url in urls where ["mp4", "mov"].contains(url.pathExtension) {
            let stem = url.deletingPathExtension()
            guard !files.contains(stem.appendingPathExtension("jpg")),
                  let id = UUID(uuidString: stem.lastPathComponent),
                  HomeVideoImport.ownsCopy(url, id: id) else { continue }
            // Recheck the poster on disk. Never recurse into folders.
            var info = stat()
            if lstat(stem.appendingPathExtension("jpg").path, &info) == -1 && errno == ENOENT {
                _ = unlink(url.path)
            }
        }
        let saved = urls.compactMap { url -> (wallpaper: Self, date: Date)? in
            guard url.pathExtension == "jpg", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let properties = try? url.resourceValues(forKeys: [.creationDateKey, .isRegularFileKey]),
                  properties.isRegularFile == true, let thumbnail = HomeImageImport.thumbnail(from: url) else { return nil }
            let video = ["mp4", "mov"].map { url.deletingPathExtension().appendingPathExtension($0) }
                .first { files.contains($0) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            return (Self(id: id, url: url, thumbnail: thumbnail, videoURL: video), properties.creationDate ?? .distantPast)
        }
        .sorted { ($0.date, $0.wallpaper.url.lastPathComponent) < ($1.date, $1.wallpaper.url.lastPathComponent) }
        .map(\.wallpaper)
        return [legacyWallpaper].compactMap { $0 } + saved
    }
}

// The JPEG stays authoritative for the library, contrast, overview and static fallback.
// Store a self-contained movie alongside it, never a reference to the original file.
enum HomeVideoImport {
    private static let ownerAttribute = "dev.aer.wallpaperCopy"

    static func ownsCopy(_ url: URL, id: UUID) -> Bool {
        var bytes = UUID().uuid
        let size = MemoryLayout<uuid_t>.size
        return getxattr(url.path, ownerAttribute, &bytes, size, 0, XATTR_NOFOLLOW) == size &&
            UUID(uuid: bytes) == id
    }

    static func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    static func save(from source: URL, to poster: URL) async throws -> URL {
        let ext = source.pathExtension.lowercased()
        let error = CoreStoreError(message: "Could not import this video.")
        guard source.isFileURL, ["mp4", "mov"].contains(ext) else { throw error }
        let properties = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let size = properties.fileSize, (1...500_000_000).contains(size) else { throw error }
        let movie = poster.deletingPathExtension().appendingPathExtension(ext)
        try FileManager.default.createDirectory(at: poster.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: movie)
        do {
            let asset = Self.asset(movie)
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            guard playable, duration.seconds.isFinite, duration.seconds > 0 else { throw error }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 2560, height: 2560)
            let frame = try await generator.image(at: .zero).image
            try Task.checkCancellation()
            _ = try HomeImageImport.save(frame, to: poster)
            // Mark only a finished, app-owned copy. Unmarked files are never scavenged.
            if var bytes = UUID(uuidString: poster.deletingPathExtension().lastPathComponent)?.uuid {
                _ = setxattr(movie.path, ownerAttribute, &bytes, MemoryLayout<uuid_t>.size, 0, XATTR_NOFOLLOW)
            }
            return movie
        } catch {
            try? FileManager.default.removeItem(at: movie)
            throw error
        }
    }
}

enum HomeGIFImport {
    // A single frame uses the ordinary image importer. The caller owns any returned file.
    static func temporaryMovie(from source: URL) async throws -> URL? {
        let invalid = CocoaError(.fileReadCorruptFile)
        guard source.isFileURL else { throw invalid }
        let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, (1...50_000_000).contains(size),
              let gif = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(gif) as String? == "com.compuserve.gif",
              CGImageSourceGetStatus(gif) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(gif, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width * height <= 40_000_000 else { throw invalid }
        let count = CGImageSourceGetCount(gif)
        guard count > 0 else { throw invalid }
        guard count > 1 else { return nil }

        // Use even dimensions for H.264 and the same long-edge limit as still wallpapers.
        let scale = min(1, 2560.0 / Double(max(width, height)))
        let w = max(16, Int((Double(width) * scale / 2).rounded()) * 2)
        let h = max(16, Int((Double(height) * scale / 2).rounded()) * 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        var completed = false
        defer {
            if !completed {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
            }
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw invalid }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? invalid }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw invalid }
        var time = CMTime.zero
        for index in 0..<count {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? invalid }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try autoreleasepool {
                guard let image = CGImageSourceCreateImageAtIndex(gif, index, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
                else { throw invalid }
                let buffer = try render(image, pool: pool)
                guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? invalid }
                let frame = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = frame?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                    ?? frame?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
                time = time + CMTime(seconds: delay > 0 ? delay : 0.1, preferredTimescale: 600)
            }
        }
        writer.endSession(atSourceTime: time)
        input.markAsFinished()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? invalid }
        completed = true
        return url
    }

    private static func render(_ image: CGImage, pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
        else { throw CocoaError(.fileWriteUnknown) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // H.264 has no alpha. Clear recycled buffers before drawing transparent pixels.
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        return buffer
    }
}

private struct WallpaperVideoView: NSViewRepresentable {
    let url: URL

    final class Surface: NSView {
        private let player = AVQueuePlayer()
        private var loop: AVPlayerLooper?

        func configure(_ url: URL) {
            player.isMuted = true
            player.allowsExternalPlayback = false
            player.preventsDisplaySleepDuringVideoPlayback = false
            let video = AVPlayerLayer(player: player)
            video.videoGravity = .resizeAspectFill
            layer = video
            wantsLayer = true
            loop = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: HomeVideoImport.asset(url)))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            refresh()
        }

        @objc private func visibilityChanged(_ note: Notification) { refresh() }

        private func refresh() {
            if window?.occlusionState.contains(.visible) == true { player.play() }
            else { player.pause() }
        }

        func stop() {
            player.pause()
            loop?.disableLooping()
            player.removeAllItems()
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.configure(url)
        return view
    }
    func updateNSView(_ view: Surface, context: Context) {}
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.stop() }
}

enum HomeImageImport {
    static func thumbnail(from url: URL) -> NSImage? {
        downsample(url, maximumSize: 480).map { NSImage(cgImage: $0, size: .zero) }
    }

    static func save(from sourceURL: URL, to destination: URL) throws -> NSImage {
        let size = try sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 50_000_000,
              let image = downsample(sourceURL, maximumSize: 2560)
        else { throw CoreStoreError(message: "Could not import this image.") }
        return try save(image, to: destination)
    }

    static func save(_ image: CGImage, to destination: URL) throws -> NSImage {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.88])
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

private struct BirdWallpaper: View {
    let artwork: WallpaperArtwork?
    @AppStorage(AppBrand.key) private var icon = AppBrand().name
    @AppStorage(AppBrand.wallpaperKey) private var selection = ""
    @AppStorage(AppBrand.wallpaperRightKey) private var onRight: Bool?
    let style: HomeBackground
    let dark: Bool
    let fixedBirdOnRight: Bool?
    let paperOpacity: Double

    struct Tints {
        let paper: UInt32
        let night: UInt32
        let muted: UInt32
        let mutedNight: UInt32
        let accent: UInt32
        let lightSnowflake: UInt32
        let gradient: [UInt32]

        static func forIcon(_ palette: AppBrand.Palette) -> Self {
            switch palette {
            case .pearl:
                return Self(paper: 0xF1F1FB, night: 0x202126, muted: 0xB6AECF, mutedNight: 0x706987,
                            accent: 0xF9C3DC, lightSnowflake: 0xCF598E, gradient: [0xCEBFFF, 0xFFDCE5, 0xFFF3CF, 0xABE5EE, 0xA7B8FF])
            case .polar:
                return Self(paper: 0xECF6FB, night: 0x151F30, muted: 0x87B6DA, mutedNight: 0x507FAB,
                            accent: 0x74DCCF, lightSnowflake: 0x198F89, gradient: [0xC4DAFF, 0x91C9FF, 0x77DEEC, 0xAEF4DF, 0x80B5FF])
            case .silver:
                return Self(paper: 0xF4F4F4, night: 0x242424, muted: 0xD4D4D4, mutedNight: 0x474747,
                            accent: 0x969696, lightSnowflake: 0x969696, gradient: [0xA6A6A6, 0xD6D6D6, 0xFDFDFD, 0xD6D6D6, 0xA6A6A6])
            case .sunset:
                return Self(paper: 0xFFF3EC, night: 0x291D24, muted: 0xE6AD96, mutedNight: 0x985F56,
                            accent: 0xFFB451, lightSnowflake: 0xCD6D19, gradient: [0xFFAD94, 0xFFCE8D, 0xFFE198, 0xFFABA3, 0xE695C3])
            }
        }
    }

    var body: some View {
        let choice = artwork ?? WallpaperArtwork(selection: selection, onRight: onRight)
        let brand = AppBrand.wallpaper(choice.selection, icon: icon)
        let bird = brand.bird
        let right = fixedBirdOnRight ?? brand.isOnRight(choice.onRight)
        let tint = Tints.forIcon(brand.palette)
        let displayed = style.displayed(for: brand.palette)
        let colorful = displayed == .opal
        let neutral = displayed == .aer && brand.palette == .pearl
        // Keep Pearl distinct from the paper even when the window is fully opaque.
        let lightPearl = colorful && brand.palette == .pearl && !dark
        let paper = lightPearl ? 0xE4E7EB : (neutral ? 0xF5F5F7 : tint.paper)
        let base = Color(hex: dark ? tint.night : paper)
        // Deepen the neutral silhouette as the pale paper gives way to gray window glass.
        let gray = 0.65 + 0.17 * paperOpacity
        let neutralInk = dark ? Color(hex: 0x6A6C70) : Color(red: gray, green: gray + 0.01, blue: gray + 0.04)
        let ink = neutral ? neutralInk : Color(hex: dark ? tint.mutedNight : tint.muted)
        let accent = Color(hex: lightPearl ? 0xE8A0BF : tint.accent)
        Canvas { context, size in
            let scale = min(size.width / 712, size.height / 459)
            guard scale > 0 else { return }
            // Anchor the silhouettes to the lower corners, facing the search field.
            let inset, factor, height: CGFloat
            if fixedBirdOnRight != nil {
                // Keep the wings inside the window. The portrait's neck meets the bottom edge.
                inset = (bird == .bird ? 1 : 14) * scale
                factor = (bird == .bird ? 0.99 : 1.08) * scale
                height = (bird == .bird ? 252 : 274) * scale
            } else {
                inset = (bird == .bird ? 131 : 49) * scale
                factor = (bird == .bird ? 1.61 : 1.36) * scale
                height = (bird == .bird ? 281 : 298) * scale
            }
            context.translateBy(x: right ? size.width + inset : -inset, y: size.height - height)
            context.scaleBy(x: right ? -factor : factor, y: factor)
            let fill: GraphicsContext.Shading
            if !colorful {
                fill = .color(ink)
            } else if brand.palette == .silver {
                // The radial highlight sits directly behind the eye. Keep it darker than light paper.
                let silver = Gradient(colors: dark ? tint.gradient.dropFirst(2).map { Color(hex: $0) } :
                    [Color.black.opacity(0.26), .black.opacity(0.19), .black.opacity(0.32)])
                fill = .radialGradient(silver, center: CGPoint(x: 155, y: 112), startRadius: 0, endRadius: 163)
            } else {
                let colors: [UInt32] = lightPearl
                    ? [0xAC9AEE, 0xF5B2D1, 0xFFDAA7, 0x81D6E4, 0x91A6F3]
                    : tint.gradient
                let gradient = Gradient(colors: colors.map { Color(hex: $0) })
                fill = .linearGradient(gradient, startPoint: CGPoint(x: 86, y: 39), endPoint: CGPoint(x: 189, y: 186))
            }
            context.fill(Self.outline(bird), with: fill)
            if displayed == .frost {
                let center: CGPoint
                switch bird {
                case .bird: center = CGPoint(x: 209, y: 69)
                case .swallow: center = CGPoint(x: 221, y: 64)
                case .dive: center = CGPoint(x: 235, y: 148)
                }
                Self.drawSnowflake(in: context, at: center, color: dark ? accent : Color(hex: tint.lightSnowflake))
            } else if bird == .bird {
                context.fill(Path(ellipseIn: CGRect(x: 196, y: 56, width: 26, height: 26)),
                             with: .color(colorful ? accent : ink))
            }
            if bird == .bird {
                context.translateBy(x: 153.5, y: 113)
                context.rotate(by: .degrees(-21))
                context.blendMode = .clear
                context.fill(Path(roundedRect: CGRect(x: -9.5, y: -17, width: 19, height: 34), cornerRadius: 9.5),
                             with: .color(.black))
            }
        }
        .background(base.opacity(paperOpacity))
    }

    private static func drawSnowflake(in context: GraphicsContext, at center: CGPoint, color: Color) {
        var flake = context
        flake.translateBy(x: center.x, y: center.y)
        var branch = Path()
        branch.move(to: .zero)
        branch.addLine(to: CGPoint(x: 0, y: -17))
        branch.move(to: CGPoint(x: -5, y: -13))
        branch.addLine(to: CGPoint(x: 0, y: -8))
        branch.addLine(to: CGPoint(x: 5, y: -13))
        for _ in 0..<6 {
            flake.stroke(branch, with: .color(color), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
            flake.rotate(by: .degrees(60))
        }
    }

    // Icon contours in their original 256-point coordinate system, without the tile.
    static func outline(_ bird: AppBrand.Bird) -> Path {
        var p = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        switch bird {
        case .bird:
            p.move(to: point(1, 175))
            p.addCurve(to: point(108, 76), control1: point(39, 156), control2: point(52, 89))
            p.addCurve(to: point(196, 112), control1: point(151, 66), control2: point(181, 87))
            p.addLine(to: point(233, 122))
            p.addQuadCurve(to: point(232, 125), control: point(237, 124))
            p.addLine(to: point(179, 139))
            p.addQuadCurve(to: point(176, 142), control: point(175, 140))
            p.addLine(to: point(186, 147))
            p.addCurve(to: point(145, 255), control1: point(160, 164), control2: point(139, 206))
            p.addLine(to: point(1, 255))
        case .swallow:
            return AerIcon.swallow
        case .dive:
            p.move(to: point(49, 36))
            p.addQuadCurve(to: point(207, 164), control: point(166, 59))
            p.addCurve(to: point(236, 203), control1: point(211, 178), control2: point(226, 178))
            p.addCurve(to: point(172, 208), control1: point(216, 185), control2: point(204, 208))
            p.addCurve(to: point(42, 176), control1: point(119, 208), control2: point(117, 164))
            p.addCurve(to: point(102, 134), control1: point(99, 160), control2: point(130, 187))
            p.addQuadCurve(to: point(31, 79), control: point(78, 99))
            p.addQuadCurve(to: point(152, 130), control: point(104, 92))
            p.addQuadCurve(to: point(49, 36), control: point(127, 67))
        }
        p.closeSubpath()
        return p
    }
}

struct WallpaperBirdPicker: View {
    let animated: Bool
    var individual: Binding<WallpaperArtwork>? = nil
    var fixedBirdOnRight: Bool? = nil
    @Namespace private var highlight
    @AppStorage(AppBrand.wallpaperRightKey) private var onRight: Bool?
    @AppStorage(AppBrand.key) private var icon = AppBrand().name
    @AppStorage(AppBrand.wallpaperKey) private var selection = ""

    var body: some View {
        let selectedName = individual?.selection ?? $selection
        let selectedSide = individual?.onRight ?? $onRight
        let current = AppBrand.wallpaper(selectedName.wrappedValue, icon: icon)
        let right = fixedBirdOnRight ?? current.isOnRight(selectedSide.wrappedValue)
        let motion: Animation? = animated ? .smooth(duration: 0.32, extraBounce: 0.12) : nil
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(AppBrand.Bird.allCases, id: \.self) { bird in
                    let selected = current.bird == bird
                    Button {
                        guard !selected else { return }
                        selectedName.wrappedValue = AppBrand(bird: bird, palette: current.palette).name
                    } label: {
                        BirdSilhouette(bird: bird)
                            .frame(width: 23, height: 23)
                            .scaleEffect(selected ? 1 : 0.9)
                            .frame(width: 36, height: 28)
                            .background { if selected { indicator("bird") } }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AerL10n.string(bird.title))
                    .accessibilityIdentifier("aer-wallpaper-bird-" + bird.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(AerL10n.string(bird.title))
                }
            }
            .padding(2)
            .background(.primary.opacity(0.045), in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("Wallpaper bird"))
            .animation(motion, value: current.bird)

            HStack(spacing: 3) {
                ForEach(AppBrand.Palette.allCases, id: \.self) { palette in
                    let selected = current.palette == palette
                    let colors = BirdWallpaper.Tints.forIcon(palette).gradient.map { Color(hex: $0) }
                    Button {
                        guard !selected else { return }
                        selectedName.wrappedValue = AppBrand(bird: current.bird, palette: palette).name
                    } label: {
                        Circle()
                            .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(Circle().strokeBorder(.primary.opacity(0.12)))
                            .frame(width: 21, height: 21)
                            .scaleEffect(selected ? 1 : 0.92)
                            .padding(3)
                            .overlay {
                                if selected {
                                    Circle().strokeBorder(Color.primary, lineWidth: 1.5)
                                        .matchedGeometryEffect(id: "palette", in: highlight)
                                        .allowsHitTesting(false)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AerL10n.string(palette.title))
                    .accessibilityIdentifier("aer-wallpaper-color-" + palette.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(AerL10n.string(palette.title))
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("Wallpaper color"))
            .animation(motion, value: current.palette)

            HStack(spacing: 2) {
                ForEach(fixedBirdOnRight.map { [$0] } ?? [false, true], id: \.self) { side in
                    let title = AerL10n.string(side ? "Bird on the right" : "Bird on the left")
                    Button { if right != side { selectedSide.wrappedValue = side } } label: {
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(lineWidth: 1.25)
                            .frame(width: 18, height: 13)
                            .overlay(alignment: side ? .bottomTrailing : .bottomLeading) {
                                Circle().frame(width: 5, height: 5).padding(3)
                            }
                            .frame(width: 32, height: 28)
                            .background { if right == side { indicator("side") } }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(fixedBirdOnRight != nil)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier(side ? "aer-wallpaper-right" : "aer-wallpaper-left")
                    .accessibilityAddTraits(right == side ? .isSelected : [])
                    .help(title)
                }
            }
            .padding(2)
            .background(.primary.opacity(0.045), in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("Bird position"))
            .animation(motion, value: right)

            if fixedBirdOnRight == nil && selectedSide.wrappedValue != nil {
                Button { selectedSide.wrappedValue = nil } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("aer-wallpaper-reset-side")
                .accessibilityLabel(AerL10n.string("Restore automatic bird position"))
                .help(AerL10n.string("Restore automatic bird position"))
            }

            Spacer(minLength: 0)
            Toggle(isOn: Binding(get: { selectedName.wrappedValue.isEmpty }, set: { selectedName.wrappedValue = $0 ? "" : current.name })) {
                Text(AerL10n.string("Match app icon")).font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityIdentifier("aer-wallpaper-match-icon")
        }
    }

    private func indicator(_ id: String) -> some View {
        Capsule().fill(Color.primary.opacity(0.12))
            .matchedGeometryEffect(id: id, in: highlight)
            .allowsHitTesting(false)
    }
}

struct BirdSilhouette: View {
    let bird: AppBrand.Bird

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 256, y: size.height / 256)
            context.fill(BirdWallpaper.outline(bird), with: .foreground)
            if bird == .bird {
                context.fill(Path(ellipseIn: CGRect(x: 187, y: 35, width: 37, height: 37)), with: .foreground)
                context.blendMode = .destinationOut
                context.fill(Path(ellipseIn: CGRect(x: 136, y: 100, width: 28, height: 34)), with: .foreground)
            }
        }
        .clipShape(Circle())
    }
}
