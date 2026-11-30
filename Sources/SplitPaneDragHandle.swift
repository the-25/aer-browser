import AppKit
import SwiftUI

private struct AerLiftedPaneIDKey: EnvironmentKey {
    static var defaultValue: String? = nil
}

extension EnvironmentValues {
    var aerLiftedPaneID: String? {
        get { self[AerLiftedPaneIDKey.self] }
        set { self[AerLiftedPaneIDKey.self] = newValue }
    }
}

struct PaneDragFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// The shared window drag bridge owns gestures; this is only a small native
/// hit target above WebKit and never resizes or replaces the page beneath it.
@MainActor struct SplitPaneDragHandle: NSViewRepresentable {
    let pageID: String
    let palette: AerPalette

    func makeNSView(context: Context) -> SplitPaneGripView { SplitPaneGripView() }

    func updateNSView(_ view: SplitPaneGripView, context: Context) {
        let label = AerL10n.string("Drag to move pane")
        view.identifier = NSUserInterfaceItemIdentifier("aer-split-grip-" + pageID)
        view.toolTip = label
        view.setAccessibilityLabel(label)
        view.setAccessibilityIdentifier("aer-split-grip-" + pageID)
        view.tint = NSColor(palette.subtle).withAlphaComponent(0.65)
    }
}

@MainActor final class SplitPaneGripView: NSView {
    var tint = NSColor.secondaryLabelColor { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.handle)
    }

    required init?(coder: NSCoder) { return nil }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        let width = min(28, max(0, bounds.width - 8))
        let pill = NSRect(x: bounds.midX - width / 2, y: bounds.midY - 1.5, width: width, height: 3)
        tint.setFill()
        NSBezierPath(roundedRect: pill, xRadius: 1.5, yRadius: 1.5).fill()
    }
}
