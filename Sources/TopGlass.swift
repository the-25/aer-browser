import AppKit
import QuartzCore

/// Edge smoothing stays at the bottom of the header. Adaptive glass spans the full header.
struct TopGlass: Equatable {
    #if AER_BUILD_PREVIEW
    static let enabledKey = "previewSoftensToolbarEdge"
    #else
    static let enabledKey = "softensToolbarEdge"
    #endif
    static let enabledByDefault = true
    static let none = TopGlass()
    let extensionHeight: CGFloat
    let adaptive: Bool
    let animates: Bool

    init(header: CGFloat = 0, transmission: Double = 0, adaptive: Bool = false, soften: Bool = false, animates: Bool = false) {
        let enabled = header > 0 && transmission > 0 && soften
        self.adaptive = enabled && adaptive
        self.animates = animates
        // Keep the viewport fixed while the mask expands or contracts.
        extensionHeight = enabled ? header : 0
    }
}

/// Keep the same native page container across layout and material changes.
/// Only the reflected area above the viewport extends beneath the controls.
@MainActor final class GlassPageHost<Content: NSView>: NSView {
    let page: Content
    private let surface = NSView()
    private let reflection = CAReplicatorLayer()
    private let diffusion = CALayer()
    private let blurMask = CAGradientLayer()
    private let sideFade = CAGradientLayer()
    private let upperBlur = CAGradientLayer()
    private let fade = CAGradientLayer()
    private var renderedGlass = TopGlass.none
    var glass = TopGlass.none {
        didSet { if oldValue != glass { needsLayout = true } }
    }

    init(page: Content) {
        self.page = page
        super.init(frame: .zero)
        wantsLayer = true
        surface.layer = reflection
        surface.wantsLayer = true
        // Let the blur sample the extra width of the reflected copy.
        // The outer host clips the finished composite to the window.
        surface.clipsToBounds = false
        addSubview(surface)

        clipsToBounds = true
        page.clipsToBounds = true
        surface.addSubview(page)

        // A sibling of the replicator keeps the blur out of the document itself.
        if let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 9]) {
            diffusion.backgroundFilters = [blur]
        }
        blurMask.startPoint = CGPoint(x: 0.5, y: 0)
        blurMask.endPoint = CGPoint(x: 0.5, y: 1)
        blurMask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        // Gaussian blur samples beyond the window at both ends of the seam.
        // Let the unfiltered reflection supply those pixels instead.
        sideFade.startPoint = CGPoint(x: 0, y: 0.5)
        sideFade.endPoint = CGPoint(x: 1, y: 0.5)
        sideFade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor,
                           NSColor.black.cgColor, NSColor.clear.cgColor]
        // Keep the bottom corners clear until the page blends into the header.
        upperBlur.colors = [NSColor.clear.cgColor, NSColor.black.cgColor]
        sideFade.addSublayer(upperBlur)
        blurMask.mask = sideFade
        diffusion.mask = blurMask
        diffusion.zPosition = 1
        layer?.addSublayer(diffusion)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let height = min(bounds.height, glass.extensionHeight)
        let viewport = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        surface.frame = bounds
        reflection.instanceCount = height > 0 ? 2 : 1
        diffusion.isHidden = height == 0
        diffusion.frame = CGRect(x: 0, y: viewport.height, width: bounds.width, height: height)
        blurMask.frame = diffusion.bounds
        sideFade.frame = blurMask.bounds
        upperBlur.frame = sideFade.bounds
        upperBlur.startPoint = CGPoint(x: 0.5, y: 6.4 / max(16, height))
        upperBlur.endPoint = CGPoint(x: 0.5, y: 14.7 / max(16, height))
        let side = min(0.5, 28 / max(1, Double(bounds.width)))
        sideFade.locations = [NSNumber(value: side * 0.36), NSNumber(value: side),
                              NSNumber(value: 1 - side), NSNumber(value: 1 - side * 0.36)]
        // Ease into the blur above the viewport so its bottom edge cannot form a rule.
        blurMask.locations = [0, NSNumber(value: Double(min(1, 5 / max(1, height)))), 1]
        // Reflect the first half-header of content about the exact WebKit edge.
        // The duplicate is compositor-only and never participates in hit testing.
        let scale: CGFloat = 2
        let shift = viewport.height * (scale + 1)
        // Crop the scrollbar gutter out of the reflection on either side.
        // Keep the horizontal centre fixed and leave the actual page untouched.
        let inset = min(30, viewport.width * 0.05)
        let stretch = viewport.width > 0 ? viewport.width / (viewport.width - 2 * inset) : 1
        let offset = viewport.midX * (1 - stretch)
        reflection.instanceTransform = CATransform3DScale(
            CATransform3DMakeTranslation(offset, shift, 0), stretch, -scale, 1
        )
        page.frame = viewport
        let previous = renderedGlass
        renderedGlass = glass
        guard let layer, height > 0 else {
            fade.removeAllAnimations()
            layer?.mask = nil
            return
        }
        let resized = fade.bounds.size != bounds.size || previous.extensionHeight != glass.extensionHeight
        if resized || !glass.animates { fade.removeAllAnimations() }
        if !resized && glass.animates && previous.adaptive != glass.adaptive {
            let current = fade.presentation() ?? fade
            for key in ["locations", "colors"] {
                let animation = CABasicAnimation(keyPath: key)
                animation.fromValue = current.value(forKey: key)
                animation.duration = AerGlass.transitionDuration
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                fade.add(animation, forKey: key)
            }
        }
        fade.frame = bounds
        fade.startPoint = CGPoint(x: 0.5, y: layer.isGeometryFlipped ? 0 : 1)
        fade.endPoint = CGPoint(x: 0.5, y: layer.isGeometryFlipped ? 1 : 0)
        let visible = glass.adaptive ? height : min(32, height / 2)
        let stops: [(position: CGFloat, opacity: CGFloat)]
        if glass.adaptive {
            // Finish the adaptive blend before the bottom of the header.
            stops = [(0, 0.10), (0.32, 0.14), (0.48, 0.27), (0.62, 0.54),
                     (0.76, 0.83), (0.88, 0.97), (0.95, 1)]
        } else {
            // Fade only the reflected strip. WebKit stays fully opaque from its first pixel.
            stops = [(0, 0), (0.12, 0.04), (0.28, 0.23), (0.46, 0.55),
                     (0.64, 0.84), (0.78, 0.97), (0.87, 1)]
        }
        fade.locations = stops.map {
            NSNumber(value: Double((height - visible + visible * $0.position) / bounds.height))
        } + [1]
        let levels = stops.map(\.opacity) + [1]
        fade.colors = levels.map { NSColor.black.withAlphaComponent($0).cgColor }
        if layer.mask !== fade { layer.mask = fade }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard convert(point, from: superview).y < bounds.height - glass.extensionHeight else { return nil }
        return super.hitTest(point)
    }
}
