import AppKit
import SwiftUI

/// Interpolate only the space reserved by the rail. The native page ignores
/// implicit animation, so it needs an actual layout proposal at each step.
struct SidebarReservation: AnimatableModifier {
    var reservedWidth: CGFloat
    let onRight: Bool

    var animatableData: CGFloat {
        get { reservedWidth }
        set { reservedWidth = newValue }
    }

    func body(content: Content) -> some View {
        content.frame(width: max(0, reservedWidth),
                      alignment: onRight ? .trailing : .leading)
    }
}

/// Native web hosts opt out of implicit animation. Propose each intermediate
/// viewport while the same curve rounds the corners and reveals the border.
struct PageCardFrame: AnimatableModifier {
    var insets: EdgeInsets
    let dark: Bool
    let showsBorder: Bool

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(insets.bottom, .init(insets.leading, insets.trailing)) }
        set {
            insets.top = newValue.first
            insets.bottom = newValue.first
            insets.leading = newValue.second.first
            insets.trailing = newValue.second.second
        }
    }

    func body(content: Content) -> some View {
        let progress = min(1, max(0, insets.bottom / 8))
        let shape = RoundedRectangle(cornerRadius: 12 * progress, style: .continuous)
        content.clipShape(shape)
            .overlay {
                if showsBorder {
                    shape.strokeBorder((dark ? Color.white : .black).opacity((dark ? 0.19 : 0.13) * progress),
                                       lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
            }
            .padding(insets)
    }
}

/// One timer per browser window. Repeated moves inside the same zone must
/// not postpone the deadline or invalidate the page on every mouse move.
@MainActor final class SidebarReveal: ObservableObject {
    @Published private(set) var visible = false
    private var pending: Task<Void, Never>?
    private var target: Bool?
    private(set) var explicitlyOpened = false
    private var pocketDeadline: ContinuousClock.Instant?
    private var waitForExit = false
    private var atTrigger = false
    private static let trigger: CGFloat = 28

    func toggle() {
        setVisible(!visible)
        explicitlyOpened = visible
        waitForExit = !visible && atTrigger
    }

    // A drop may be delivered while the pointer is still over the page.
    // Give it time to reach the pocket, then resume the configured delay.
    func revealPocket() {
        guard !visible else { return }
        toggle()
        pocketDeadline = .now + .milliseconds(1500)
    }

    func close() {
        waitForExit = false
        atTrigger = false
        setVisible(false)
    }

    func dismissAtEdge() {
        waitForExit = atTrigger
        setVisible(false)
    }

    func move(distance: CGFloat, width: CGFloat, style: SidebarStyle, blocked: Bool) {
        if blocked { cancel(); return }
        atTrigger = distance >= 0 && distance <= Self.trigger
        let inside = visible ? (distance >= 0 && distance <= width + 8) : atTrigger
        // Escape must not immediately re-open the panel on a one-pixel move.
        if waitForExit {
            if inside { return }
            waitForExit = false
        }
        if inside { pocketDeadline = nil }
        if inside == visible {
            explicitlyOpened = false
            cancel()
            return
        }
        guard target != inside else { return }
        cancel()
        let delay = inside ? style.revealDelay : style.hideDelay
        var deadline = ContinuousClock.now + .milliseconds(delay)
        if !inside, let pocketDeadline { deadline = max(deadline, pocketDeadline) }
        if deadline <= .now { setVisible(inside); return }
        target = inside
        pending = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.setVisible(inside)
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        target = nil
    }

    private func setVisible(_ value: Bool) {
        pocketDeadline = nil
        cancel()
        explicitlyOpened = false
        if visible != value { visible = value }
    }
}

/// Observe the edge without placing a mouse target over the site's scrollbar.
@MainActor struct SidebarEdgeObserver: NSViewRepresentable {
    let reveal: SidebarReveal
    let style: SidebarStyle
    let width: CGFloat
    let onRight: Bool
    let blocked: Bool
    let headerHeight: CGFloat

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {
        let previous = view.settings
        view.settings = self
        if blocked || previous?.style != style { reveal.cancel() }
        // Dragging, popovers and search may end without another mouse move.
        if !blocked && reveal.visible && previous?.blocked == true {
            Task { @MainActor [weak view] in view?.resumeTracking() }
        }
    }
    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: NSView {
        var settings: SidebarEdgeObserver?
        private var area: NSTrackingArea?
        private var monitor: Any?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            if let area { removeTrackingArea(area) }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited,
                .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
            area = tracking
            addTrackingArea(tracking)
            super.updateTrackingAreas()
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            guard let window, event.window === window, window.isKeyWindow,
                  NSEvent.pressedMouseButtons == 0, let config = settings else { return }
            let point = convert(event.locationInWindow, from: nil)
            // Allow a user who opened the panel with the button or keyboard to
            // cross the page towards it, even with a zero hide delay.
            let distance = config.onRight ? bounds.width - point.x : point.x
            let approaching = event.type == .mouseMoved && (config.onRight ? event.deltaX > 0 : event.deltaX < 0)
            if config.reveal.explicitlyOpened && distance > config.width && approaching && bounds.contains(point) {
                config.reveal.cancel()
                return
            }
            track(point)
        }
        override func mouseExited(with event: NSEvent) {
            guard NSEvent.pressedMouseButtons == 0 else { return }
            track(CGPoint(x: -1, y: -1))
        }

        func resumeTracking() {
            guard let config = settings, !config.blocked, config.reveal.visible,
                  let window, NSEvent.pressedMouseButtons == 0 else { return }
            guard window.isKeyWindow else { config.reveal.close(); return }
            track(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        func track(_ point: CGPoint) {
            guard let config = settings else { return }
            let x = config.onRight ? bounds.width - point.x : point.x
            // The titlebar toggle is always on the left, including right layouts.
            if config.reveal.visible && point.y >= 0 && point.y < config.headerHeight && (76...116).contains(point.x) {
                config.reveal.cancel()
                return
            }
            let eligible = bounds.contains(point) && (config.reveal.visible || point.y >= config.headerHeight)
            config.reveal.move(distance: eligible ? x : -1, width: config.width,
                               style: config.style, blocked: config.blocked)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(deactivate),
                name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(deactivate),
                name: NSApplication.didResignActiveNotification, object: NSApp)
            // WKWebView can own tracking events. Observe movement in the window
            // too, leaving clicks, text selection and scrollbars with the site.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown,
                                                                  .otherMouseDown, .leftMouseUp, .rightMouseUp,
                                                                  .otherMouseUp, .keyDown]) { [weak self] event in
                guard let self, let config = self.settings, let window = self.window,
                      event.window === window, window.isKeyWindow, !config.blocked else { return event }
                switch event.type {
                case .mouseMoved:
                    self.mouseMoved(with: event)
                case .keyDown:
                    if event.keyCode == 53 {
                        let wasVisible = config.reveal.visible
                        config.reveal.dismissAtEdge()
                        if wasVisible { return nil }
                    }
                case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                    config.reveal.cancel()
                    let point = self.convert(event.locationInWindow, from: nil)
                    let x = config.onRight ? self.bounds.width - point.x : point.x
                    if point.y >= config.headerHeight && x > config.width { config.reveal.close() }
                case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                    // Do not re-open on mouse-up after dragging a scrollbar.
                    if config.reveal.visible && !config.reveal.explicitlyOpened {
                        self.track(self.convert(event.locationInWindow, from: nil))
                    }
                default: break
                }
                return event
            }
        }

        @objc private func deactivate() {
            if settings?.blocked == true && NSApp.isActive { settings?.reveal.cancel() }
            else { settings?.reveal.close() }
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            settings?.reveal.cancel()
        }
    }
}

/// Keep a single AppKit backdrop mounted across Home and WebKit swaps.
/// The page card supplies its own paint, so the surrounding glass stays stable.
struct BrowserWindowBackdrop: View {
    let palette: AerPalette
    let strength: Double
    let sidebar: SidebarStyle?
    var liquidWallpaper = false
    var managesWindow = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let style = sidebar?.material ?? .liquid
        let amount = style == .standard ? strength : strength * Double(sidebar?.intensity ?? 100) / 100
        ZStack {
            if reduceTransparency || amount <= 0 {
                palette.canvas
            } else {
                // The base blur owns window transparency throughout a material change.
                let hud = liquidWallpaper && style == .liquid
                SidebarBlur(overlay: false, managesWindow: managesWindow)
                    .opacity(hud ? 0 : 1)
                if hud {
                    SidebarBlur(overlay: false, material: .hudWindow, managesWindow: false)
                        .transition(.opacity)
                }
                let transmission = style == .frosted ? 0.64 : (style == .standard ? 0.78 : 0.94)
                palette.canvas.opacity(1 - transmission * amount)
                (scheme == .dark ? Color.white : Color.black).opacity(scheme == .dark ? 0.035 : 0.055)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The window material sits behind the page. A floating panel samples
/// content inside the window instead and never changes window opacity.
struct SidebarWindowMaterial: View {
    let style: SidebarStyle
    let palette: AerPalette
    let overlay: Bool
    var onWallpaper = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let amount = Double(style.intensity) / 100
        ZStack {
            if style.material == .standard || reduceTransparency || amount == 0 {
                palette.canvas
            } else if onWallpaper && style.material == .liquid {
                // The artwork already spans the window. A second blur would wash out its colors.
                if #available(macOS 26, *) {
                    Color.clear.glassEffect(.clear, in: Rectangle())
                        .environment(\.appearsActive, true)
                } else {
                    Rectangle().fill(.ultraThinMaterial)
                }
                palette.canvas.opacity(1 - amount)
                LinearGradient(colors: [.white.opacity(0.22 * amount), .clear, palette.accent.opacity(0.12 * amount)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                SidebarBlur(overlay: overlay)
                if style.material == .liquid {
                    if #available(macOS 26.0, *) {
                        Color.clear.glassEffect(.regular, in: Rectangle())
                            .environment(\.appearsActive, true)
                    } else {
                        Rectangle().fill(.thinMaterial)
                    }
                    LinearGradient(colors: [.white.opacity(0.16 * amount), .clear, palette.accent.opacity(0.09 * amount)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                palette.canvas.opacity(1 - amount * 0.90)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SidebarBlur: NSViewRepresentable {
    let overlay: Bool
    var material: NSVisualEffectView.Material = .sidebar
    var managesWindow = true
    func makeNSView(context: Context) -> BlurView {
        let view = BlurView()
        view.managesWindow = managesWindow
        view.material = material
        view.blendingMode = overlay ? .withinWindow : .behindWindow
        // The wallpaper and rail share this blur even when Settings takes focus.
        view.state = .active
        return view
    }
    func updateNSView(_ view: BlurView, context: Context) {
        if view.material != material { view.material = material }
    }
    final class BlurView: NSVisualEffectView {
        var managesWindow = true
        private var original: (opaque: Bool, color: NSColor)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, let original {
                window.isOpaque = original.opaque
                window.backgroundColor = original.color
                self.original = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard managesWindow, let window, blendingMode == .behindWindow else { return }
            original = (window.isOpaque, window.backgroundColor)
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }
}
