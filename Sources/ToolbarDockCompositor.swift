import AppKit
import QuartzCore
import SwiftUI

enum ToolbarDockMotion {
    static let duration: CFTimeInterval = 0.20

    static func reflow(entering: Bool) -> Animation {
        // Make room early for incoming controls; when removing them, let
        // their existing ink start fading before the rows reclaim the space.
        entering ? .timingCurve(0.18, 0.69, 0.34, 1, duration: duration) :
            .timingCurve(0.54, 0.06, 0.47, 0.96, duration: duration)
    }

    static func fade(from source: Float, to destination: Float) -> CAKeyframeAnimation {
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        let easing = CAMediaTimingFunction(name: .easeInEaseOut)
        let hold = CAMediaTimingFunction(name: .linear)
        if destination == 0 {
            fade.values = [source, 0, 0]
            fade.keyTimes = [0, 0.72, 1]
            fade.timingFunctions = [easing, hold]
        } else if source <= 0.03 {
            // A small overlap, rather than either a total blackout or two
            // comparably bright toolbars for the full duration.
            fade.values = [source, source, 1]
            fade.keyTimes = [0, 0.20, 1]
            fade.timingFunctions = [hold, easing]
        } else {
            // A quick reversal continues from what was actually displayed.
            fade.values = [source, destination]
            fade.keyTimes = [0, 1]
            fade.timingFunctions = [easing]
        }
        fade.duration = duration
        return fade
    }
}

/// Fixed, decorative material and the toolbar's own vector glyphs.
@MainActor
struct ToolbarDockPresentation {
    struct Tile {
        let frame: CGRect
        let capsules: [CGRect]
        let artwork: AnyView
    }
    let docked: Bool
    let tiles: [Tile]
    let scheme: ColorScheme
    let glassStrength: Double
    let tint: Color
    let rule: Color

    var hasExpectedPositions: Bool {
        !tiles.isEmpty && tiles.allSatisfy { docked == ($0.frame.midY > 56) }
    }

    func hasSameMaterial(as other: Self) -> Bool {
        scheme == other.scheme && glassStrength == other.glassStrength && tint == other.tint && rule == other.rule &&
        tiles.map(\.frame) == other.tiles.map(\.frame) && tiles.map(\.capsules) == other.tiles.map(\.capsules)
    }
}

@MainActor
struct ToolbarDockCompositor: NSViewRepresentable {
    let presentation: ToolbarDockPresentation
    let animates: Bool
    let paintsLiveControls: Bool
    let updatePhase: (Bool, Bool) -> Void

    func makeNSView(context: Context) -> ToolbarDockCompositorView { ToolbarDockCompositorView() }

    func updateNSView(_ view: ToolbarDockCompositorView, context: Context) {
        view.update(presentation, animates: animates, paintsLiveControls: paintsLiveControls, updatePhase: updatePhase)
    }

    static func dismantleNSView(_ view: ToolbarDockCompositorView, coordinator: ()) {
        view.clear()
    }
}

@MainActor
final class ToolbarDockCompositorView: NSView {
    private struct Endpoint {
        let material: ToolbarDockPresentation
        let tiles: [ToolbarDockTileView]
    }
    private var current: ToolbarDockPresentation?
    private var endpoints: [Bool: Endpoint] = [:]
    private var revision = 0
    private var isFading = false
    private var waitingForLivePaint = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ next: ToolbarDockPresentation, animates: Bool, paintsLiveControls: Bool, updatePhase: @escaping (Bool, Bool) -> Void) {
        guard next.hasExpectedPositions else { return }
        let previous = current
        current = next
        guard let previous, animates else {
            let changed = previous?.docked != next.docked || isFading
            if changed {
                revision += 1
                isFading = false
                waitingForLivePaint = false
                let token = revision
                DispatchQueue.main.async { [weak self] in
                    guard self?.revision == token else { return }
                    updatePhase(next.docked, false)
                }
            }
            settle(next)
            return
        }
        if previous.docked == next.docked {
            if waitingForLivePaint && paintsLiveControls {
                // Only the glyphs hand back to the interactive controls.
                // The material at the destination is already live and stays.
                isFading = false
                waitingForLivePaint = false
                settle(next)
            } else if !isFading {
                settle(next)
            }
            return
        }

        isFading = true
        waitingForLivePaint = false
        revision += 1
        let token = revision

        let source = endpoint(previous, opacity: 1)
        let target = endpoint(next, opacity: 0)
        let scale = min(2, window?.backingScaleFactor ?? 2)
        for (scene, slot) in [(previous, source), (next, target)] {
            for (item, tile) in zip(scene.tiles, slot.tiles) {
                tile.paint(item, scale: scale)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (docked, endpoint) in endpoints {
            for tile in endpoint.tiles {
                guard let layer = tile.layer else { continue }
                let from = layer.presentation()?.opacity ?? layer.opacity
                let to: Float = docked == next.docked ? 1 : 0
                layer.opacity = to
                layer.add(ToolbarDockMotion.fade(from: from, to: to), forKey: "settle-toolbar")
            }
        }
        CATransaction.commit()
        DispatchQueue.main.async { [weak self] in
            guard self?.revision == token else { return }
            updatePhase(next.docked, true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + ToolbarDockMotion.duration) { [weak self] in
            guard let self, self.revision == token else { return }
            self.waitingForLivePaint = true
            updatePhase(next.docked, false)
        }
    }

    private func settle(_ scene: ToolbarDockPresentation) {
        let kept = endpoint(scene, opacity: 1)
        removeEndpoint(!scene.docked)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in kept.tiles {
            tile.layer?.removeAnimation(forKey: "settle-toolbar")
            tile.layer?.opacity = 1
            tile.clearGlyphs()
        }
        CATransaction.commit()
    }

    private func endpoint(_ scene: ToolbarDockPresentation, opacity: Float) -> Endpoint {
        if let existing = endpoints[scene.docked], scene.hasSameMaterial(as: existing.material) { return existing }
        removeEndpoint(scene.docked)
        let tiles = scene.tiles.map { item in
            let tile = ToolbarDockTileView(item, scene: scene)
            addSubview(tile)
            tile.layer?.opacity = opacity
            return tile
        }
        let endpoint = Endpoint(material: scene, tiles: tiles)
        endpoints[scene.docked] = endpoint
        return endpoint
    }

    private func removeEndpoint(_ docked: Bool) {
        endpoints.removeValue(forKey: docked)?.tiles.forEach { $0.removeFromSuperview() }
    }

    func clear() {
        revision += 1
        isFading = false
        waitingForLivePaint = false
        removeEndpoint(false)
        removeEndpoint(true)
        current = nil
    }
}

/// The endpoint keeps the same native glass before, during and after the
/// switch. A single composited opacity applies to its shape and glyphs.
@MainActor
private final class ToolbarDockTileView: NSView {
    private let glyphs = NSView()

    override var isFlipped: Bool { true }

    init(_ item: ToolbarDockPresentation.Tile, scene: ToolbarDockPresentation) {
        super.init(frame: item.frame)
        wantsLayer = true
        layer?.allowsGroupOpacity = true
        appearance = NSAppearance(named: scene.scheme == .dark ? .darkAqua : .aqua)
        setAccessibilityElement(false)
        for capsule in item.capsules {
            let material: NSView
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView(frame: capsule)
                glass.style = .regular
                glass.cornerRadius = capsule.height / 2
                if scene.glassStrength < 1 {
                    glass.tintColor = NSColor(scene.tint.opacity(0.82 * (1 - scene.glassStrength)))
                }
                glass.contentView = NSView(frame: CGRect(origin: .zero, size: capsule.size))
                material = glass
            } else {
                let glass = NSHostingView(rootView: Capsule().fill(.regularMaterial)
                    .overlay(Capsule().strokeBorder(scene.rule.opacity(0.75), lineWidth: 1))
                    .opacity(scene.glassStrength).environment(\.colorScheme, scene.scheme).accessibilityHidden(true))
                glass.sizingOptions = []
                glass.frame = capsule
                material = glass
            }
            material.setAccessibilityElement(false)
            addSubview(material)
        }
        glyphs.frame = bounds
        glyphs.wantsLayer = true
        glyphs.setAccessibilityElement(false)
        addSubview(glyphs)
    }
    required init?(coder: NSCoder) { nil }

    func paint(_ item: ToolbarDockPresentation.Tile, scale: CGFloat) {
        let renderer = ImageRenderer(content: item.artwork)
        renderer.scale = scale
        renderer.proposedSize = ProposedViewSize(item.frame.size)
        glyphs.layer?.contentsScale = scale
        glyphs.layer?.contents = renderer.cgImage
    }

    func clearGlyphs() { glyphs.layer?.contents = nil }
}
