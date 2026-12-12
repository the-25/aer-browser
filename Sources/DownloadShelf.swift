import AppKit
import QuartzCore
import SwiftUI

struct DownloadShelfAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

extension DownloadButtonVisibility {
    func showsButton(activeCount: Int, presented: Bool) -> Bool {
        self == .always || activeCount > 0 || presented
    }
}

/// Keep the toolbar anchor mounted while the download list is open.
@MainActor struct DownloadShelfButton: View {
    @Environment(\.toolbarDockActionGate) private var canAct
    @Environment(\.toolbarDockPaintOpacity) private var dockPaint
    @ObservedObject var manager: DownloadManager
    let palette: AerPalette
    @Binding var presented: Bool
    var visibility: DownloadButtonVisibility = .always
    var tabSelected = false
    var controlWidth: CGFloat = 32
    let open: () -> Void

    var body: some View {
        if visibility.showsButton(activeCount: manager.activeCount, presented: presented) {
            #if AER_LAYOUT_TESTING
            downloadButton.inspectTabsLayout("download-button")
            #else
            downloadButton
            #endif
        }
    }

    private var downloadButton: some View {
        Button {
            guard canAct?() != false else { return }
            if presented { presented = false }
            else { open() }
        } label: {
            AerIcon(.download).frame(width: 19, height: 19)
                .frame(width: controlWidth, height: 32)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if manager.activeCount > 0 {
                        Circle().fill(palette.accent.opacity(dockPaint)).frame(width: 5, height: 5).padding(3)
                    }
                }
        }
        .aerInteractive(selection: presented || tabSelected ? palette.accent : nil)
        .foregroundStyle((presented || tabSelected ? palette.accent : palette.subtle).opacity(dockPaint))
        .help(AerL10n.string("Downloads"))
        .accessibilityLabel(AerL10n.string("Downloads"))
        .accessibilityIdentifier("aer-downloads")
        .anchorPreference(key: DownloadShelfAnchorKey.self, value: .bounds) { $0 }
        .popover(isPresented: $presented, arrowEdge: .top) {
            DownloadsView(manager: manager, palette: palette, dismiss: { presented = false })
                .onExitCommand { presented = false }
        }
    }
}

/// Core Animation owns this small overlay, so starting a transfer cannot
/// animate or relayout WebKit. Explicit paths avoid first-frame coalescing.
@MainActor struct DownloadArrivalLayer: NSViewRepresentable {
    @ObservedObject var manager: DownloadManager
    let target: CGRect
    let canvasSize: CGSize
    let headerHeight: CGFloat
    let palette: AerPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> DownloadArrivalView { DownloadArrivalView() }
    func updateNSView(_ view: DownloadArrivalView, context: Context) {
        view.update(id: manager.lastStartedDownloadID, target: target, canvas: canvasSize,
                    headerHeight: headerHeight, palette: palette, reduceMotion: reduceMotion)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DownloadArrivalView, context: Context) -> CGSize? { canvasSize }
    static func dismantleNSView(_ view: DownloadArrivalView, coordinator: ()) { view.stop() }
}

@MainActor final class DownloadArrivalView: NSView {
    private var initialized = false
    private var lastID: String?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(id: String?, target: CGRect, canvas: CGSize, headerHeight: CGFloat,
                palette: AerPalette, reduceMotion: Bool) {
        // Mounting or changing appearance must not replay an earlier transfer.
        guard initialized else { initialized = true; lastID = id; return }
        guard id != lastID else { return }
        lastID = id
        guard id != nil, window != nil, let layer else { return }
        stop()
        let end = CGPoint(x: target.midX, y: target.midY)
        let start = CGPoint(x: max(30, end.x - 108),
                            y: min(canvas.height - 30, max(headerHeight + 72, end.y + 110)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var ownedLayers: [CALayer] = []
        // Register before adding animations: Core Animation only waits for
        // animations added after this completion block is installed.
        CATransaction.setCompletionBlock { ownedLayers.forEach { $0.removeFromSuperlayer() } }
        if !reduceMotion {
            let token = CALayer()
            token.bounds = CGRect(x: 0, y: 0, width: 38, height: 38)
            token.position = end
            token.cornerRadius = 9
            token.backgroundColor = NSColor(palette.floating).cgColor
            token.borderColor = NSColor(palette.rule).cgColor
            token.borderWidth = 1
            token.shadowColor = NSColor(palette.shadow).cgColor
            token.shadowOpacity = 1
            token.shadowRadius = 5
            token.shadowOffset = CGSize(width: 0, height: 2)
            token.opacity = 0
            let page = CAShapeLayer()
            let shape = CGMutablePath()
            shape.move(to: CGPoint(x: 12, y: 9))
            shape.addLine(to: CGPoint(x: 21, y: 9))
            shape.addLine(to: CGPoint(x: 27, y: 15))
            shape.addLine(to: CGPoint(x: 27, y: 29))
            shape.addLine(to: CGPoint(x: 12, y: 29))
            shape.closeSubpath()
            shape.move(to: CGPoint(x: 21, y: 9))
            shape.addLine(to: CGPoint(x: 21, y: 15))
            shape.addLine(to: CGPoint(x: 27, y: 15))
            shape.move(to: CGPoint(x: 16, y: 20))
            shape.addLine(to: CGPoint(x: 23, y: 20))
            shape.move(to: CGPoint(x: 16, y: 24))
            shape.addLine(to: CGPoint(x: 21, y: 24))
            page.path = shape
            page.fillColor = nil
            page.strokeColor = NSColor(palette.accent).cgColor
            page.lineWidth = 1.4
            page.lineCap = .round
            page.lineJoin = .round
            token.addSublayer(page)
            layer.addSublayer(token)
            ownedLayers.append(token)
            let path = CGMutablePath()
            path.move(to: start)
            path.addQuadCurve(to: end, control: CGPoint(x: start.x + 20, y: end.y))
            let position = CAKeyframeAnimation(keyPath: "position")
            position.path = path
            position.calculationMode = .paced
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 0.45
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, 0.75, 1]
            let motion = CAAnimationGroup()
            motion.animations = [position, scale, fade]
            motion.duration = 0.42
            for animation in motion.animations ?? [] { animation.duration = motion.duration }
            motion.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.65, 0.3, 1)
            token.add(motion, forKey: "arrival")
        }
        let ring = CAShapeLayer()
        ring.frame = target.insetBy(dx: -1, dy: -1)
        ring.path = CGPath(ellipseIn: CGRect(origin: .zero, size: ring.bounds.size).insetBy(dx: 2, dy: 2), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor(palette.accent).cgColor
        ring.lineWidth = 1.3
        ring.opacity = 0
        layer.addSublayer(ring)
        ownedLayers.append(ring)
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.5
        pulse.toValue = 0
        pulse.duration = reduceMotion ? 0.2 : 0.24
        pulse.beginTime = CACurrentMediaTime() + (reduceMotion ? 0 : 0.28)
        ring.add(pulse, forKey: "arrival-highlight")
        CATransaction.commit()
    }

    func stop() { layer?.sublayers?.forEach { $0.removeAllAnimations(); $0.removeFromSuperlayer() } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() }
    }
}
