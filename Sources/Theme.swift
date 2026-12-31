import SwiftUI
import AppKit

extension ColorScheme {
    static let themeTransition = Animation.easeOut(duration: 0.16)

    static func interfaceScheme(for theme: String) -> ColorScheme? {
        switch theme {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }
}

struct AerGlass: Equatable {
    static let transitionDuration = 0.30
    static let transition = Animation.easeInOut(duration: transitionDuration)

    let strength: Double
    let frosted: Bool

    // Keep the system glass edges while letting less of the backdrop through.
    var transmission: Double { strength * (frosted ? 0.48 : 1) }
    // Only thin the extra material above the window backdrop, never the controls.
    func toolbarMaterialOpacity(wallpaperTransparency: Int) -> Double {
        frosted ? 1 : 1 - transmission * (0.30 + 0.20 * Double(wallpaperTransparency) / 100)
    }

    var fallback: Material { frosted ? .thickMaterial : .regularMaterial }
}

// System glass still loses a little light when another window becomes key.
// Restore only that highlight, without changing the focus of the controls above it.
@available(macOS 26.0, *)
struct GlassHighlight<S: Shape>: ViewModifier {
    let shape: S
    let strength: Double
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.overlay {
            shape.fill(.white.opacity(active || reduceTransparency ? 0 : strength))
                .blendMode(.plusLighter)
                .allowsHitTesting(false)
        }
    }
}

// Interpolate the tint on a single live glass surface, including on rapid reversals.
@available(macOS 26.0, *)
struct AerGlassTint<S: Shape>: ViewModifier, Animatable {
    let shape: S
    let color: Color
    var opacity: Double
    var interactive = false

    var animatableData: Double {
        get { opacity }
        set { opacity = newValue }
    }

    func body(content: Content) -> some View {
        content.glassEffect(.regular.tint(color.opacity(opacity)).interactive(interactive), in: shape)
            .environment(\.appearsActive, true)
    }
}

/// A narrow reflection along the bevel keeps the centre clear for text.
struct SearchGlassReflection<S: InsettableShape>: View {
    let shape: S
    let strength: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let glint = Color.white.opacity(dark ? 0.47 : 0.96)
        let shade = Color.black.opacity(dark ? 0.25 : 0.13)
        shape.fill(LinearGradient(colors: [.white.opacity(dark ? 0.10 : 0.28), .clear,
                                           .clear, .white.opacity(dark ? 0.04 : 0.16)],
                                  startPoint: .top, endPoint: .bottom))
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [glint, .clear, shade, glint],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing),
                                   lineWidth: 1)
            }
            .opacity(strength)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct AerPowerSavingMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var aerPowerSavingMotion: Bool {
        get { self[AerPowerSavingMotionKey.self] }
        set { self[AerPowerSavingMotionKey.self] = newValue }
    }
}

/// Small control feedback is independent of the address field's travel.
enum AerControlMotion {
    static func feedback(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .easeOut(duration: 0.10) }
    static func panel(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.15)
    }
    static func pageLayout(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.28, 0.12, 0.24, 1, duration: 0.30)
    }
}

/// Keep the native Button's semantics and fixed outer hit target. Only its ink
/// and decorative surface respond; no added gestures or delayed action.
struct AerControlButtonStyle: ButtonStyle {
    let palette: AerPalette
    var selected = false
    var cornerRadius: CGFloat = 8
    var pressScale: CGFloat = 0.96
    var highlightInset: CGSize = .zero
    var hitCornerRadius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        AerControlButtonBody(label: configuration.label, pressed: configuration.isPressed,
                             palette: palette, selected: selected, cornerRadius: cornerRadius,
                             pressScale: pressScale, highlightInset: highlightInset, hitCornerRadius: hitCornerRadius)
    }
}

private struct AerControlButtonBody: View {
    let label: ButtonStyleConfiguration.Label
    let pressed: Bool
    let palette: AerPalette
    let selected: Bool
    let cornerRadius: CGFloat
    let pressScale: CGFloat
    let highlightInset: CGSize
    let hitCornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    var body: some View {
        label
            .scaleEffect(enabled && pressed && !reduceMotion ? pressScale : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: pressed ? 0.05 : 0.12), value: pressed)
            .opacity(enabled ? 1 : 0.4)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(palette.accent.opacity(!enabled ? 0 : pressed ? 0.17 : selected ? 0.10 : hovered ? 0.08 : 0))
                    .padding(.horizontal, highlightInset.width)
                    .padding(.vertical, highlightInset.height)
                    .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
                    .animation(pressed ? nil : AerControlMotion.feedback(reduceMotion: reduceMotion), value: pressed)
                    .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: selected)
            }
            // Decoration can be rounded while the original action target
            // remains rectangular, notably for close/find/download controls.
            .contentShape(RoundedRectangle(cornerRadius: hitCornerRadius, style: .continuous))
            .onHover { hovered = $0 }
    }
}

enum AerPaletteStyle: String, CaseIterable, Identifiable {
    case milk, graphite, sage
    var id: String { rawValue }
    var title: String {
        switch self {
        case .milk: return AerL10n.string("Milk")
        case .graphite: return AerL10n.string("Graphite")
        case .sage: return AerL10n.string("Sage")
        }
    }
}

/// Shared visual tokens for the native browser chrome.
struct AerPalette {
    let canvas: Color
    let ink: Color
    let subtle: Color
    let rule: Color
    let accent: Color
    let controlAccent: Color
    let success: Color
    let floating: Color
    let shade: Color
    let shadow: Color

    init(_ scheme: ColorScheme, style: AerPaletteStyle = .sage, isPrivate: Bool = false, neutral: Bool = false) {
        success = Color(hex: isPrivate || scheme == .dark ? 0xA9C58C : 0x51743D)
        if isPrivate {
            controlAccent = Color(hex: 0x70558F)
            canvas = Color(hex: 0x1D1A24)
            ink = Color(hex: 0xF0ECF7)
            subtle = Color(hex: 0xB8ACC8)
            rule = Color(hex: 0x43394F)
            accent = Color(hex: 0xBCA5DF)
            floating = Color(hex: 0x2A2435)
            shade = Color(hex: 0x17121F).opacity(0.88)
            shadow = .black.opacity(0.24)
            return
        }
        if neutral {
            controlAccent = Color(hex: 0x62666B)
            if scheme == .dark {
                canvas = Color(hex: 0x222428)
                ink = Color(hex: 0xF1F1F1)
                subtle = Color(hex: 0xD1D1D1)
                rule = Color(hex: 0x494949)
                accent = Color(hex: 0xE4E4E4)
                floating = Color(hex: 0x2B2D32)
                shade = Color.black.opacity(0.84)
                shadow = Color.black.opacity(0.24)
            } else {
                canvas = Color(hex: 0xF4F5F7)
                ink = Color(hex: 0x292929)
                subtle = Color(hex: 0x626262)
                rule = Color(hex: 0xD4D4D4)
                accent = Color(hex: 0x555555)
                floating = Color(hex: 0xFCFCFC)
                shade = Color.white.opacity(0.9)
                shadow = Color.black.opacity(0.08)
            }
            return
        }
        // Native controls put white text on their accent fill, including in
        // dark appearance. Keep that fill deeper than decorative line accents.
        switch style {
        case .milk: controlAccent = Color(hex: 0x916B45)
        case .graphite: controlAccent = Color(hex: 0x526F96)
        case .sage: controlAccent = Color(hex: scheme == .dark ? 0x586F43 : 0x52565B)
        }
        switch (style, scheme) {
        case (.milk, .dark):
            canvas = Color(hex: 0x201D19)
            ink = Color(hex: 0xF0E9DE)
            subtle = Color(hex: 0xBEB09E)
            rule = Color(hex: 0x453D32)
            accent = Color(hex: 0xD1B58F)
            floating = Color(hex: 0x2D2821)
            shade = Color(hex: 0x1B1814).opacity(0.88)
            shadow = .black.opacity(0.24)
        case (.milk, _):
            canvas = Color(hex: 0xF7F3EC)
            ink = Color(hex: 0x38322B)
            subtle = Color(hex: 0x796C5E)
            rule = Color(hex: 0xDFD6C9)
            accent = Color(hex: 0x916B45)
            floating = Color(hex: 0xFFFCF6)
            shade = Color(hex: 0xF3EDE3).opacity(0.91)
            shadow = Color(hex: 0x493822).opacity(0.08)
        case (.graphite, .dark):
            canvas = Color(hex: 0x171B22)
            ink = Color(hex: 0xE8EDF5)
            subtle = Color(hex: 0xA0B0C4)
            rule = Color(hex: 0x354051)
            accent = Color(hex: 0x9FBDE4)
            floating = Color(hex: 0x252E3B)
            shade = Color(hex: 0x131820).opacity(0.88)
            shadow = .black.opacity(0.24)
        case (.graphite, _):
            canvas = Color(hex: 0xF3F5F8)
            ink = Color(hex: 0x2D3540)
            subtle = Color(hex: 0x68788D)
            rule = Color(hex: 0xD6DEE8)
            accent = Color(hex: 0x526F96)
            floating = Color(hex: 0xFDFEFF)
            shade = Color(hex: 0xEDF1F6).opacity(0.91)
            shadow = Color(hex: 0x1B304A).opacity(0.08)
        case (.sage, .dark):
            canvas = Color(hex: 0x181B18)
            ink = Color(hex: 0xE8ECE3)
            subtle = Color(hex: 0xA7B29F)
            rule = Color(hex: 0x354031)
            accent = Color(hex: 0xADBF8C)
            floating = Color(hex: 0x242B23)
            shade = Color(hex: 0x141A14).opacity(0.83)
            shadow = .black.opacity(0.24)
        case (.sage, _):
            canvas = Color(hex: 0xF5F5F5)
            ink = Color(hex: 0x303030)
            subtle = Color(hex: 0x707070)
            rule = Color(hex: 0xDADADA)
            accent = Color(hex: 0x606060)
            floating = Color(hex: 0xFFFFFF)
            shade = Color(hex: 0xF3F3F3).opacity(0.91)
            shadow = Color.black.opacity(0.08)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

/// Computed copy follows the language selected in preferences immediately.
enum AerText {
    static var search: String { AerL10n.string("Search") }
    static var address: String { AerL10n.string("Search or enter a website") }
    static var back: String { AerL10n.string("Back") }
    static var forward: String { AerL10n.string("Forward") }
    static var reload: String { AerL10n.string("Reload") }
    static var stop: String { AerL10n.string("Stop loading") }
    static var newPage: String { AerL10n.string("New Tab") }
    static var newPrivateWindow: String { AerL10n.string("New Private Window") }
    static var privateMode: String { AerL10n.string("Private") }
    static var privateHistory: String { AerL10n.string("History isn't saved in this window.") }
    static var closePage: String { AerL10n.string("Close Tab") }
    static var tabs: String { AerL10n.string("Tabs") }
    static var closeTabs: String { AerL10n.string("Close tabs") }
    static var blankPage: String { AerL10n.string("Blank page") }
    static var pinTab: String { AerL10n.string("Pin Tab") }
    static var unpinTab: String { AerL10n.string("Unpin Tab") }
    static var menu: String { AerL10n.string("Menu") }
    static var openPages: String { AerL10n.string("Open tabs") }
    static var history: String { AerL10n.string("History") }
    static var settings: String { AerL10n.string("Settings") }
    static var keyboardShortcuts: String { AerL10n.string("Keyboard shortcuts") }
    static var open: String { AerL10n.string("Open") }
    static var close: String { AerL10n.string("Close") }
    static var clearHistory: String { AerL10n.string("Clear history") }
    static var noHistory: String { AerL10n.string("No history yet") }
    static var noResults: String { AerL10n.string("No matches.") }
    static var theme: String { AerL10n.string("Appearance") }
    static var themeLight: String { AerL10n.string("Light") }
    static var themeDark: String { AerL10n.string("Dark") }
    static var searchEngine: String { AerL10n.string("Search engine") }
    static var palette: String { AerL10n.string("Palette") }
    static var copyLink: String { AerL10n.string("Copy link") }
    static var copiedLink: String { AerL10n.string("Copied") }
    static var reducedMotion: String { AerL10n.string("The system Reduce Motion setting turns off transitions.") }
    static var pageFailed: String { AerL10n.string("This page couldn't load") }
    static var retry: String { AerL10n.string("Try again") }
    static var storageFailed: String { AerL10n.string("Unable to save data") }
}

enum AdaptiveGlassColor {
    // Keep the hue, but avoid muddy black tints and exaggerated near-neutral colors.
    static func accent(_ source: NSColor?) -> NSColor? {
        guard let color = source?.usingColorSpace(.sRGB), color.alphaComponent > 0.5,
              color.saturationComponent * color.brightnessComponent >= 0.09 else { return nil }
        return NSColor(hue: color.hueComponent, saturation: min(0.88, color.saturationComponent),
                       brightness: max(0.72, color.brightnessComponent), alpha: 1)
    }
}

/// Samples only the transient visible WebKit snapshot; no page data is saved.
enum SearchPageColor {
    static func isDark(_ color: NSColor) -> Bool {
        guard let c = color.usingColorSpace(.sRGB) else { return false }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent < 0.48
    }

    static func average(_ image: NSImage) -> NSColor? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard rendered else { return nil }
        var red = 0, green = 0, blue = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            red += Int(pixels[index]); green += Int(pixels[index + 1]); blue += Int(pixels[index + 2])
        }
        let divisor = CGFloat(size * size * 255)
        return NSColor(srgbRed: CGFloat(red) / divisor, green: CGFloat(green) / divisor,
                       blue: CGFloat(blue) / divisor, alpha: 1)
    }
}
