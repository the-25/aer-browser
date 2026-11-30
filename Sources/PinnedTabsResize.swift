import AppKit
import SwiftUI

/// A native separator owns its original mouse sequence while the two existing
/// scroll viewports lay out around it. Window coordinates keep a moving handle
/// from changing the distance measured during a drag.
@MainActor struct PinnedTabsResizeHandle: NSViewRepresentable {
    let width: CGFloat
    let maximumWidth: CGFloat
    @Binding var preferredWidth: CGFloat?
    let enabled: Bool
    let palette: AerPalette
    let onInteraction: () -> Void
    var minimumWidth: CGFloat = 32
    var onRight = false
    var isSidebar = false
    var onCommit: ((CGFloat?) -> Void)?

    func makeNSView(context: Context) -> PinnedTabsResizeView { PinnedTabsResizeView() }

    func updateNSView(_ view: PinnedTabsResizeView, context: Context) {
        view.width = width
        view.minimumWidth = minimumWidth
        view.maximumWidth = maximumWidth
        view.preferredWidth = preferredWidth
        view.dragDirection = onRight ? -1 : 1
        view.isSidebar = isSidebar
        view.enabled = enabled
        view.rule = NSColor(palette.rule).withAlphaComponent(0.7)
        view.accent = NSColor(palette.accent)
        view.onInteraction = onInteraction
        view.onWidthChange = { [weak view] value in
            if view?.isDragging == false, let onCommit {
                onCommit(value)
                return
            }
            guard preferredWidth != value else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { preferredWidth = value }
        }
        view.onDragEnded = { onCommit?(preferredWidth) }
        let identifier = isSidebar ? "aer-tab-sidebar-resize" : "aer-pinned-tabs-resize"
        view.identifier = NSUserInterfaceItemIdentifier(identifier)
        view.setAccessibilityIdentifier(identifier)
        view.toolTip = AerL10n.string(isSidebar ? "Drag to resize the tab sidebar. Double-click to reset." :
                                       "Drag to resize pinned tabs. Double-click to reset.")
        view.setAccessibilityLabel(AerL10n.string(isSidebar ? "Resize tab sidebar" : "Resize pinned tabs"))
        view.setAccessibilityValue(AerL10n.format("%d pixels", Int(width.rounded())))
        view.setAccessibilityEnabled(enabled)
        view.needsDisplay = true
    }

    static func dismantleNSView(_ view: PinnedTabsResizeView, coordinator: ()) {
        // Teardown must not publish back into SwiftUI's disappearing graph.
        view.stopTracking()
        view.onWidthChange = nil
        view.onDragEnded = nil
        view.onInteraction = nil
    }
}

@MainActor final class PinnedTabsResizeView: NSView {
    var width: CGFloat = 32
    var minimumWidth: CGFloat = 32
    var maximumWidth: CGFloat = 32
    var dragDirection: CGFloat = 1
    var isSidebar = false
    var preferredWidth: CGFloat?
    var enabled = true {
        didSet {
            if !enabled {
                if hovered || isDragging { releaseResizeCursor() }
                stopTracking()
            }
            if enabled != oldValue { window?.invalidateCursorRects(for: self) }
        }
    }
    var rule = NSColor.separatorColor
    var accent = NSColor.controlAccentColor
    var onWidthChange: ((CGFloat?) -> Void)?
    var onDragEnded: (() -> Void)?
    var onInteraction: (() -> Void)?
    private var hovered = false
    private var dragStartX: CGFloat?
    private var dragStartWidth: CGFloat = 32
    private var dragStartPreference: CGFloat?
    private var changedDuringDrag = false
    private var hoverArea: NSTrackingArea?
    private var resignation: NSObjectProtocol?
    var isDragging: Bool { dragStartX != nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { enabled }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("aer-pinned-tabs-resize")
        setAccessibilityIdentifier("aer-pinned-tabs-resize")
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityOrientation(.vertical)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil && (hovered || isDragging) { releaseResizeCursor() }
        hovered = false
        stopTracking()
        if let resignation { NotificationCenter.default.removeObserver(resignation) }
        resignation = nil
        if let window {
            resignation = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                                  object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishTracking() }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if enabled { addCursorRect(bounds, cursor: .resizeLeftRight) }
    }

    override func cursorUpdate(with event: NSEvent) {
        if enabled { NSCursor.resizeLeftRight.set() } else { super.cursorUpdate(with: event) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        cursorUpdate(with: event)
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        if !isDragging { releaseResizeCursor() }
        needsDisplay = true
    }

    private func releaseResizeCursor() {
        if NSCursor.current == .resizeLeftRight { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        guard enabled, window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        NSCursor.resizeLeftRight.set()
        onInteraction?()
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            stopTracking()
            onWidthChange?(nil)
            return
        }
        dragStartX = event.locationInWindow.x
        dragStartWidth = width
        dragStartPreference = preferredWidth
        changedDuringDrag = false
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if enabled && isDragging { NSCursor.resizeLeftRight.set() }
        updateDrag(event)
    }

    override func mouseUp(with event: NSEvent) {
        updateDrag(event)
        finishTracking()
        if !bounds.contains(convert(event.locationInWindow, from: nil)) { releaseResizeCursor() }
    }

    private func finishTracking() {
        let changed = changedDuringDrag
        stopTracking()
        if changed { onDragEnded?() }
    }

    private func updateDrag(_ event: NSEvent) {
        guard enabled, let dragStartX else { return }
        let delta = event.locationInWindow.x - dragStartX
        guard changedDuringDrag || abs(delta) > 0.5 else { return }
        changedDuringDrag = true
        changeWidth(dragStartWidth + delta * dragDirection)
    }

    private func changeWidth(_ proposed: CGFloat) {
        guard enabled, proposed.isFinite else { return }
        onInteraction?()
        onWidthChange?(min(maximumWidth, max(minimumWidth, proposed)))
    }

    func stopTracking() {
        dragStartX = nil
        dragStartPreference = nil
        changedDuringDrag = false
        needsDisplay = true
    }

    override func cancelOperation(_ sender: Any?) {
        guard dragStartX != nil else { return }
        let preference = dragStartPreference
        stopTracking()
        onWidthChange?(preference)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: changeWidth(width - 32 * dragDirection)
        case 124: changeWidth(width + 32 * dragDirection)
        case 115: stopTracking(); onWidthChange?(nil)
        case 53: cancelOperation(nil)
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard enabled else { return false }
        changeWidth(width + 32)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard enabled else { return false }
        changeWidth(width - 32)
        return true
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return enabled }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    override func draw(_ dirtyRect: NSRect) {
        let focused = window?.firstResponder === self
        let emphasized = enabled && (hovered || isDragging || focused)
        let grip = isSidebar ? NSRect(x: bounds.minX, y: bounds.midY - 18, width: bounds.width, height: 36) : bounds
        if emphasized {
            accent.withAlphaComponent(focused ? 0.14 : 0.08).setFill()
            NSBezierPath(roundedRect: grip.insetBy(dx: 3, dy: 3), xRadius: 4, yRadius: 4).fill()
        }
        (emphasized ? accent : rule).setFill()
        NSRect(x: grip.midX - 0.5, y: isSidebar ? grip.midY - 8 : 8, width: 1, height: 16).fill()
    }

    deinit {
        if let resignation { NotificationCenter.default.removeObserver(resignation) }
    }
}
