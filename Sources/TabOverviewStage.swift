import AppKit
import QuartzCore

/// Scale and translation of the overview's "camera": a point x of the resting
/// grid is drawn at x * scale + translation.
struct TabOverviewCamera: Equatable {
    var scale: CGFloat
    var translation: CGPoint

    static let identity = TabOverviewCamera(scale: 1, translation: .zero)

    /// The camera that draws `from` exactly over `to` (same proportions).
    static func mapping(_ from: CGRect, onto to: CGRect) -> Self {
        let scale = to.width / max(1, from.width)
        return Self(scale: scale, translation: CGPoint(x: to.minX - from.minX * scale, y: to.minY - from.minY * scale))
    }

    /// The camera at `scale` that keeps the grid point `world` under the
    /// screen point `screen`: the zoom happens around the fingers.
    static func pinned(scale: CGFloat, world: CGPoint, screen: CGPoint) -> Self {
        Self(scale: scale, translation: CGPoint(x: screen.x - world.x * scale, y: screen.y - world.y * scale))
    }

    func apply(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + translation.x, y: point.y * scale + translation.y)
    }

    func invert(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - translation.x) / scale, y: (point.y - translation.y) / scale)
    }

    var transform: CATransform3D {
        CATransform3DConcat(CATransform3DMakeScale(scale, scale, 1),
                            CATransform3DMakeTranslation(translation.x, translation.y, 0))
    }
}

/// The overview while a pinch or a spring moves it. Every card is a layer
/// with ready-made pictures; per frame only the camera's transform, opacities
/// and one corner radius change, all on the GPU. SwiftUI takes over again
/// once the motion rests.
@MainActor final class TabOverviewStageView: NSView {
    struct Card {
        let id: String
        /// The whole card at rest, in the overview's coordinates.
        let frame: CGRect
        let title: CGImage?
        let picture: NSImage?
        let pictureColor: CGColor
        /// The "+" cell: one picture across the whole card.
        let isPlus: Bool
    }

    private let root = CALayer()
    /// Holds everything; its flip makes y point down whatever the layers
    /// above do. AppKit manages `root`, never this one.
    private let content = CALayer()
    private let backdrop = CALayer()
    private let camera = CALayer()
    private var cards: [String: (card: CALayer, title: CALayer, picture: CALayer)] = [:]
    private var focusID: String?
    private var holdsBackdrop = false
    private(set) var current = TabOverviewCamera.identity
    private(set) var reveal: CGFloat = 1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // A layer-hosting view: AppKit never redraws or relayouts its layers.
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        content.anchorPoint = .zero
        content.actions = Self.noActions
        // A grown card's title bar must never spill over the toolbar.
        content.masksToBounds = true
        root.addSublayer(content)
        for layer in [backdrop, camera] {
            layer.anchorPoint = .zero
            content.addSublayer(layer)
        }
        backdrop.contentsGravity = .resize
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        quietly {
            content.bounds = bounds
            content.position = .zero
            backdrop.frame = bounds
            camera.bounds = bounds
            camera.position = .zero
        }
        matchOrientation()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        matchOrientation()
    }

    /// Cards are laid out top-down. `isGeometryFlipped` is relative to the
    /// superlayer, and AppKit already flips the backing layers of flipped
    /// ancestors (the overview's region is one), so flipping the root
    /// unconditionally turned the stage upside down: rows swapped, titles
    /// under the pictures, the grid in the lower half, the zoom off the
    /// fingers. Count the flips above, the root's included, and let `content`
    /// add one only when they leave y pointing up.
    private func matchOrientation() {
        var flips = 0
        var layer: CALayer? = root
        while let current = layer {
            if current.isGeometryFlipped { flips += 1 }
            layer = current.superlayer
        }
        let wanted = flips % 2 == 0
        if content.isGeometryFlipped != wanted { quietly { content.isGeometryFlipped = wanted } }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        root.contentsScale = scale
        for (_, layers) in cards {
            layers.title.contentsScale = scale
            layers.picture.contentsScale = scale
        }
    }

    /// `focusPending`: the focused card's picture stays clear until
    /// `setPicture`, so the live page beneath shows instead of an old picture.
    /// `holdsBackdrop`: the backdrop stays opaque however far the motion goes.
    /// Growing a card into a page must never uncover the page that was
    /// showing before, nor a second, unscaled copy of the new one.
    func load(_ items: [Card], backdrop image: CGImage?, focusID: String, focusPending: Bool,
              holdsBackdrop: Bool = false) {
        clear()
        matchOrientation()
        self.focusID = focusID
        self.holdsBackdrop = holdsBackdrop
        let scale = window?.backingScaleFactor ?? 2
        quietly {
            content.bounds = bounds
            content.position = .zero
            backdrop.frame = bounds
            backdrop.contents = image
            camera.bounds = bounds
            camera.position = .zero
            for item in items {
                let card = CALayer()
                card.anchorPoint = .zero
                card.frame = item.frame
                card.masksToBounds = true
                card.cornerCurve = .continuous
                card.cornerRadius = TabOverviewLayout.cornerRadius
                // Two sublayers that never overlap: no offscreen pass for opacity.
                card.allowsGroupOpacity = false
                let title = CALayer()
                let picture = CALayer()
                if item.isPlus {
                    picture.frame = CGRect(origin: .zero, size: item.frame.size)
                } else {
                    title.frame = CGRect(x: 0, y: 0, width: item.frame.width, height: TabOverviewLayout.titleHeight)
                    title.contents = item.title
                    title.contentsGravity = .resize
                    picture.frame = CGRect(x: 0, y: TabOverviewLayout.titleHeight, width: item.frame.width,
                                           height: item.frame.height - TabOverviewLayout.titleHeight)
                }
                let pending = focusPending && item.id == focusID
                picture.contents = pending ? nil : item.picture
                picture.contentsGravity = .resizeAspectFill
                picture.backgroundColor = pending ? nil : item.pictureColor
                picture.masksToBounds = true
                for layer in [title, picture] {
                    layer.contentsScale = scale
                    layer.actions = Self.noActions
                }
                card.actions = Self.noActions
                card.addSublayer(picture)
                if !item.isPlus { card.addSublayer(title) }
                camera.addSublayer(card)
                cards[item.id] = (card, title, picture)
            }
        }
        isHidden = false
        if focusPending, let fallback = items.first(where: { $0.id == focusID }) {
            // Should WebKit not answer quickly, the last picture stands in.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.focusID == focusID, let layers = self.cards[focusID],
                      layers.picture.contents == nil else { return }
                self.quietly {
                    layers.picture.contents = fallback.picture
                    layers.picture.backgroundColor = fallback.pictureColor
                }
            }
        }
    }

    func setPicture(_ image: NSImage?, for id: String) {
        guard let image, let layers = cards[id] else { return }
        quietly {
            layers.picture.contents = image
            layers.picture.backgroundColor = NSColor(white: 0.165, alpha: 1).cgColor
        }
    }

    /// One frame of a pinch: no implicit animation, nothing but properties.
    func apply(camera value: TabOverviewCamera, reveal value2: CGFloat) {
        current = value
        reveal = value2
        quietly { setProperties(camera: value, reveal: value2) }
    }

    /// The release: a spring from where the fingers left it, at their speed.
    /// `velocity` is in fractions of the remaining distance per second.
    func settle(to value: TabOverviewCamera, reveal value2: CGFloat, velocity: CGFloat, reduceMotion: Bool,
                completion: @escaping () -> Void) {
        let from = presentationValues()
        current = value
        reveal = value2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        setProperties(camera: value, reveal: value2)
        if !reduceMotion {
            spring(camera, "transform", from: NSValue(caTransform3D: from.transform), velocity: velocity)
            spring(backdrop, "opacity", from: from.backdrop, velocity: velocity)
            for (id, layers) in cards {
                spring(layers.card, "opacity", from: from.cards[id] ?? 1, velocity: velocity)
                if id == focusID {
                    spring(layers.title, "opacity", from: from.title, velocity: velocity)
                    spring(layers.card, "cornerRadius", from: from.radius, velocity: velocity)
                }
            }
        }
        CATransaction.commit()
    }

    func clear() {
        quietly {
            camera.removeAllAnimations()
            backdrop.removeAllAnimations()
            for (_, layers) in cards { layers.card.removeFromSuperlayer() }
            backdrop.contents = nil
        }
        cards = [:]
        focusID = nil
        holdsBackdrop = false
        current = .identity
        reveal = 1
        isHidden = true
    }

    // MARK: Private

    private static let noActions: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "contents": NSNull(),
        "opacity": NSNull(), "cornerRadius": NSNull(), "transform": NSNull(), "hidden": NSNull()
    ]

    private func setProperties(camera value: TabOverviewCamera, reveal value2: CGFloat) {
        let shown = Float(min(1, max(0, value2)))
        camera.transform = value.transform
        backdrop.opacity = holdsBackdrop ? 1 : shown
        // Neighbours arrive from beyond the edges; they are fully drawn well
        // before they enter the window.
        let neighbours = Float(min(1, max(0, value2 * 2)))
        for (id, layers) in cards {
            if id == focusID {
                layers.card.opacity = 1
                layers.title.opacity = shown
                // Square at full size, the card's radius in the grid.
                layers.card.cornerRadius = TabOverviewLayout.cornerRadius * CGFloat(shown)
            } else {
                layers.card.opacity = neighbours
            }
        }
    }

    private func presentationValues() -> (transform: CATransform3D, backdrop: Float, title: Float, radius: CGFloat,
                                          cards: [String: Float]) {
        let focus = focusID.flatMap { cards[$0] }
        var opacities: [String: Float] = [:]
        for (id, layers) in cards { opacities[id] = (layers.card.presentation() ?? layers.card).opacity }
        return ((camera.presentation() ?? camera).transform,
                (backdrop.presentation() ?? backdrop).opacity,
                focus.map { ($0.title.presentation() ?? $0.title).opacity } ?? 1,
                focus.map { ($0.card.presentation() ?? $0.card).cornerRadius } ?? TabOverviewLayout.cornerRadius,
                opacities)
    }

    private func spring(_ layer: CALayer, _ keyPath: String, from value: Any, velocity: CGFloat) {
        let animation = CASpringAnimation(perceptualDuration: 0.4, bounce: 0.06)
        animation.keyPath = keyPath
        animation.fromValue = value
        animation.toValue = layer.value(forKeyPath: keyPath)
        animation.initialVelocity = max(-12, min(12, velocity))
        animation.duration = animation.settlingDuration
        animation.isRemovedOnCompletion = true
        layer.add(animation, forKey: "aer-settle-" + keyPath)
    }

    private func quietly(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }
}
