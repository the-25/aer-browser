import AppKit
import SwiftUI

struct AerToolbarInteraction: Equatable {
    var animates = true
    var opaqueHighlight = false
    var disabledOpacity = 0.4
}

private struct AerToolbarInteractionKey: EnvironmentKey {
    static let defaultValue = AerToolbarInteraction()
}

private struct AerSharedToolbarSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var aerSharedToolbarSurface: Bool {
        get { self[AerSharedToolbarSurfaceKey.self] }
        set { self[AerSharedToolbarSurfaceKey.self] = newValue }
    }

    var aerToolbarInteraction: AerToolbarInteraction {
        get { self[AerToolbarInteractionKey.self] }
        set { self[AerToolbarInteractionKey.self] = newValue }
    }
}

enum AerPointerSurfaceShape: Shape {
    case capsule
    case roundedRectangle(cornerRadius: CGFloat)

    func path(in rect: CGRect) -> Path {
        switch self {
        case .capsule: return Capsule().path(in: rect)
        case .roundedRectangle(let cornerRadius):
            return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: rect)
        }
    }

    func glowRadius(in size: CGSize) -> CGFloat {
        let radius = max(size.width, size.height) * 0.82
        switch self {
        case .capsule: return radius
        case .roundedRectangle: return min(radius, size.height * 2)
        }
    }
}

struct AerGlowButtonStyle: ButtonStyle {
    var intensity: CGFloat = 1
    var selection: Color?
    var hitCornerRadius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        AerGlowTrackedButton(label: configuration.label, pressed: configuration.isPressed,
                             intensity: intensity, selection: selection, hitCornerRadius: hitCornerRadius)
    }
}

extension View {
    func aerInteractive(intensity: CGFloat = 1, selection: Color? = nil, hitCornerRadius: CGFloat = 0) -> some View {
        buttonStyle(AerGlowButtonStyle(intensity: intensity, selection: selection, hitCornerRadius: hitCornerRadius))
    }

    func aerToolbarSurface(handleEvent: ((AerToolbarPointerView, NSEvent) -> Bool)? = nil,
                           cancel: (() -> Void)? = nil) -> some View {
        background { AerPointerSurface(shape: .capsule, handleEvent: handleEvent, cancelTracking: cancel) }
            .environment(\.aerSharedToolbarSurface, true)
    }
}

private struct AerGlowTrackedButton: View {
    let label: ButtonStyleConfiguration.Label
    let pressed: Bool
    let intensity: CGFloat
    let selection: Color?
    let hitCornerRadius: CGFloat
    @Environment(\.isEnabled) private var enabled
    @Environment(\.aerSharedToolbarSurface) private var sharedSurface
    @Environment(\.aerToolbarInteraction) private var interaction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointer: CGPoint?
    @State private var hovered = false

    private var animates: Bool { interaction.animates && !reduceMotion }
    private var sharedScale: CGFloat {
        guard animates, enabled else { return 1 }
        return pressed ? 0.93 : hovered ? 1.04 : 1
    }

    private var sharedHighlight: Double {
        guard enabled else { return 0 }
        return hovered && !pressed ? 0.09 : 0
    }

    var body: some View {
        Group {
            if sharedSurface {
                label
                    .animation(animates ? .spring(response: pressed ? 0.15 : 0.25, dampingFraction: 0.84) : nil) {
                        $0.scaleEffect(sharedScale)
                    }
                    .opacity(enabled ? 1 : interaction.disabledOpacity)
                    .background {
                        Capsule().fill(enabled ? selection?.opacity(0.10) ?? .clear : .clear)
                            .overlay {
                                Capsule().fill(.primary.opacity(sharedHighlight))
                            }
                            .overlay {
                                Capsule().fill(.white.opacity(enabled && pressed ? 0.16 : 0))
                            }
                            .animation(animates ? .spring(response: 0.17, dampingFraction: 0.92) : nil,
                                       value: enabled && pressed)
                            .animation(animates ? .spring(response: 0.27, dampingFraction: 0.76) : nil,
                                       value: sharedHighlight)
                            .allowsHitTesting(false)
                    }
                    .onHover { hovered = $0 }
            } else {
                AerGlowButtonFace(enabled: enabled, pressed: pressed, pointer: pointer,
                                  intensity: intensity, selection: selection) { label }
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let point): pointer = enabled ? point : nil
                        case .ended: pointer = nil
                        }
                    }
                    .onChange(of: enabled) { _, enabled in
                        if !enabled { pointer = nil }
                    }
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: hitCornerRadius))
    }
}

/// The icon can move inside its original layout and hit target.
private struct AerGlowButtonFace<Label: View>: View {
    var enabled = true
    var pressed = false
    var pointer: CGPoint?
    var intensity: CGFloat = 1
    var selection: Color?
    var isBackdrop = false
    var shape = AerPointerSurfaceShape.capsule
    @ViewBuilder var label: () -> Label

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    @Environment(\.aerToolbarInteraction) private var interaction
    @State private var size = CGSize.zero

    private var animates: Bool { interaction.animates && !reduceMotion && !powerSavingMotion }
    private var opaqueHighlight: Bool { interaction.opaqueHighlight || reduceTransparency }
    private var hovering: Bool { enabled && !isBackdrop && !pressed && pointer != nil }
    private var pressing: Bool { enabled && pressed }
    private var hoverSpring: Animation? {
        enabled && animates ? .spring(response: 0.30, dampingFraction: 0.80) : nil
    }
    private var pressSpring: Animation? {
        guard enabled && animates else { return nil }
        return isBackdrop ? .spring(response: 0.30, dampingFraction: 0.88)
            : .spring(response: 0.27, dampingFraction: 0.76)
    }
    private var glowSpring: Animation? {
        guard enabled && animates else { return nil }
        return .spring(response: pressing ? 0.17 : 0.30, dampingFraction: 0.92)
    }
    private var displacement: CGSize {
        guard animates, pressing, let pointer, size.width > 0, size.height > 0 else { return .zero }
        let dx = 2 * pointer.x / size.width - 1
        let dy = 2 * pointer.y / size.height - 1
        let distance = hypot(dx, dy)
        guard distance > 0 else { return .zero }
        let maximum = isBackdrop ? 0.65 : min(3, min(size.width, size.height) * 0.12, 1.5 * max(0, intensity))
        let travel = maximum * min(1, distance)
        return CGSize(width: dx / distance * travel, height: dy / distance * travel)
    }
    private var glowCenter: UnitPoint {
        guard let pointer, size.width > 0, size.height > 0 else { return .center }
        return UnitPoint(x: pointer.x / size.width, y: pointer.y / size.height)
    }

    var body: some View {
        let backdropCompression = min(0.008, 1.6 / max(1, size.width))
        return label()
            .overlay { if isBackdrop { feedback } }
            .animation(pressSpring) { artwork in
                artwork.scaleEffect(animates && pressing ? (isBackdrop ? 1 - backdropCompression : 0.95) : 1)
            }
            .animation(pressSpring) { artwork in
                artwork.offset(displacement)
            }
            .opacity(enabled ? 1 : interaction.disabledOpacity)
            .background { if !isBackdrop { feedback } }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    }

    @ViewBuilder private var feedback: some View {
        if enabled {
            shape.fill(selection?.opacity(0.10) ?? .clear)
                .overlay {
                    if !isBackdrop {
                        shape.fill(.primary.opacity(hovering ? 0.09 : 0))
                            .animation(hoverSpring, value: hovering)
                    }
                }
                .overlay {
                    pressGlow.opacity(pressing ? 1 : 0)
                        .animation(glowSpring, value: pressing)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var pressGlow: some View {
        let dark = scheme == .dark
        let ice = Color(red: 0.76, green: 0.91, blue: 1)
        if opaqueHighlight {
            shape.fill(Color(white: dark ? 0.36 : 0.97))
        } else {
            RadialGradient(stops: [
                .init(color: .white.opacity(dark ? 0.46 : 0.78), location: 0),
                .init(color: ice.opacity(dark ? 0.22 : 0.48), location: 0.42),
                .init(color: .clear, location: 1)
            ], center: glowCenter, startRadius: 0, endRadius: shape.glowRadius(in: size))
                .mask {
                    shape.fill(.white)
                        .padding(2)
                        .blur(radius: 2)
                }
                .clipShape(shape)
        }
    }
}

/// The feedback sits above the existing material and below the controls.
struct AerPointerSurface: View {
    let shape: AerPointerSurfaceShape
    var onPress: (() -> Void)? = nil
    var handleEvent: ((AerToolbarPointerView, NSEvent) -> Bool)? = nil
    var cancelTracking: (() -> Void)? = nil
    @State private var pointer = AerToolbarPointerState()

    var body: some View {
        AerGlowButtonFace(pressed: pointer.pressed, pointer: pointer.location, isBackdrop: true, shape: shape) { Color.clear }
            .allowsHitTesting(false)
            .background {
                AerToolbarPointerReader(shape: shape, handleEvent: handleEvent, cancelTracking: cancelTracking) { next in
                    if next.pressed && !pointer.pressed { onPress?() }
                    if next.pressed { pointer = next }
                    else if pointer.pressed { pointer.pressed = false }
                }
            }
            .accessibilityHidden(true)
    }
}

struct AerToolbarPointerState: Equatable {
    var location: CGPoint?
    var pressed = false
}

struct AerToolbarPointerReader: NSViewRepresentable {
    let shape: AerPointerSurfaceShape
    var handleEvent: ((AerToolbarPointerView, NSEvent) -> Bool)? = nil
    var cancelTracking: (() -> Void)? = nil
    let update: (AerToolbarPointerState) -> Void

    private func configure(_ view: AerToolbarPointerView) {
        view.shape = shape
        view.onChange = update
        view.handleEvent = handleEvent
        view.cancelTracking = cancelTracking
    }

    func makeNSView(context: Context) -> AerToolbarPointerView {
        let view = AerToolbarPointerView()
        configure(view)
        return view
    }

    func updateNSView(_ view: AerToolbarPointerView, context: Context) { configure(view) }

    static func dismantleNSView(_ view: AerToolbarPointerView, coordinator: ()) {
        view.stop()
    }
}

@MainActor protocol AerToolbarDragWindow: AnyObject {
    func addToolbarSurface(_ view: AerToolbarPointerView)
    func removeToolbarSurface(_ view: AerToolbarPointerView)
}

/// A passive observer covers the capsule, including padding and disabled controls.
/// An opted-in navigation surface can take ownership after publishing feedback.
@MainActor final class AerToolbarPointerView: NSView {
    var shape = AerPointerSurfaceShape.capsule
    var onChange: ((AerToolbarPointerState) -> Void)?
    var handleEvent: ((AerToolbarPointerView, NSEvent) -> Bool)?
    var cancelTracking: (() -> Void)?
    private(set) var state = AerToolbarPointerState()
    private var area: NSTrackingArea?
    private var monitor: Any?
    private var pressStartedHere = false
    private weak var dragWindow: (any AerToolbarDragWindow)?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(next)
        area = next
        super.updateTrackingAreas()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard let window else { return }
        if let dragWindow = window as? any AerToolbarDragWindow {
            self.dragWindow = dragWindow
            dragWindow.addToolbarSurface(self)
        }
        var events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if handleEvent != nil { events.insert(.keyDown) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self else { return event }
            if event.type != .keyDown { self.readPress(event) }
            return self.handleEvent?(self, event) == true ? nil : event
        }
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(reset(_:)), name: NSWindow.didResignKeyNotification, object: window)
        notifications.addObserver(self, selector: #selector(reset(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        if cancelTracking != nil {
            notifications.addObserver(self, selector: #selector(reset(_:)), name: NSApplication.didResignActiveNotification, object: nil)
        }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        let point = localPoint(at: event.locationInWindow)
        publish(point, pressed: pressStartedHere && point != nil)
    }
    override func mouseExited(with event: NSEvent) { publish(nil, pressed: false) }

    private func readPress(_ event: NSEvent) {
        guard let window, event.window === window else { return }
        let point = localPoint(at: event.locationInWindow)
        switch event.type {
        case .leftMouseDown: pressStartedHere = point != nil
        case .leftMouseUp: pressStartedHere = false
        default: break
        }
        publish(point, pressed: pressStartedHere && point != nil)
    }

    func containsWindowPoint(_ location: CGPoint) -> Bool { localPoint(at: location) != nil }

    private func localPoint(at location: CGPoint) -> CGPoint? {
        let point = convert(location, from: nil)
        guard bounds.contains(point), shape.path(in: bounds).contains(point) else { return nil }
        return CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
    }

    private func publish(_ location: CGPoint?, pressed: Bool) {
        let next = AerToolbarPointerState(location: location, pressed: pressed)
        guard state != next else { return }
        state = next
        onChange?(next)
    }

    @objc private func reset(_: Notification) {
        pressStartedHere = false
        publish(nil, pressed: false)
        cancelTracking?()
    }

    func stop() {
        dragWindow?.removeToolbarSurface(self)
        dragWindow = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        pressStartedHere = false
        state = AerToolbarPointerState()
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        NotificationCenter.default.removeObserver(self)
    }
}

#if DEBUG
private struct AerGlowButtonPreview: View {
    var body: some View {
        HStack(spacing: 12) {
            sample("Normal") {
                Button {} label: { icon }.aerInteractive()
            }
            sample("Hover") {
                AerGlowButtonFace(pointer: CGPoint(x: 24, y: 9)) { icon }
            }
            sample("Pressed") {
                AerGlowButtonFace(pressed: true, pointer: CGPoint(x: 24, y: 9)) { icon }
            }
            sample("Disabled") {
                Button {} label: { icon }.aerInteractive().disabled(true)
            }
        }
        .padding(16)
        .background(.background)
    }

    private var icon: some View {
        Image(systemName: "arrow.clockwise").frame(width: 32, height: 32)
    }

    private func sample(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        VStack {
            control()
            Text(title).font(.caption)
        }
    }
}

#Preview("Shared toolbar capsule") {
    HStack(spacing: 2) {
        Button {} label: { Image(systemName: "chevron.left").frame(width: 32, height: 32) }
            .aerInteractive()
            .disabled(true)
        Button {} label: { Image(systemName: "chevron.right").frame(width: 32, height: 32) }
            .aerInteractive()
            .disabled(true)
        Button {} label: { Image(systemName: "arrow.clockwise").frame(width: 32, height: 32) }
            .aerInteractive()
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
    .aerToolbarSurface()
    .background(.regularMaterial, in: Capsule())
    .padding(24)
}

#Preview("Toolbar button states") {
    VStack(spacing: 0) {
        AerGlowButtonPreview().environment(\.colorScheme, .light)
        AerGlowButtonPreview().environment(\.colorScheme, .dark)
    }
}
#endif
