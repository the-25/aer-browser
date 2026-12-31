import AppKit
import QuartzCore
import SwiftUI
import WebKit

enum PageZoomScrollAction: Equatable { case passThrough, consume, zoomIn, zoomOut }

struct PageZoomScrollState {
    private var remainder: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0
    private(set) var capturesMomentum = false

    mutating func reset() { self = Self() }

    mutating func action(deltaX: CGFloat = 0, deltaY: CGFloat, precise: Bool = false,
                         inverted: Bool = false, phase: NSEvent.Phase = [],
                         momentum: NSEvent.Phase = [], modifiers: NSEvent.ModifierFlags,
                         timestamp: TimeInterval) -> PageZoomScrollAction {
        if phase.contains(.began) { reset() }
        if !momentum.isEmpty {
            let captured = capturesMomentum
            if momentum.contains(.ended) || momentum.contains(.cancelled) { reset() }
            return captured ? .consume : .passThrough
        }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            remainder = 0
            return capturesMomentum ? .consume : .passThrough
        }
        let modifiers = modifiers.intersection([.command, .control, .option, .shift])
        guard modifiers == .command, deltaX.isFinite, deltaY.isFinite, timestamp.isFinite,
              abs(deltaY) > abs(deltaX) else { reset(); return .passThrough }
        let delta = inverted ? -deltaY : deltaY
        capturesMomentum = true
        if !precise { return delta > 0 ? .zoomIn : .zoomOut }
        if timestamp - lastTimestamp > 0.3 || timestamp < lastTimestamp || remainder * delta < 0 {
            remainder = 0
        }
        lastTimestamp = timestamp
        remainder += delta
        guard abs(remainder) >= 40 else { return .consume }
        let direction: PageZoomScrollAction = remainder > 0 ? .zoomIn : .zoomOut
        // One native event produces at most one layout change. Discard whole
        // excess steps instead of replaying a delayed burst after a fast swipe.
        remainder = remainder.truncatingRemainder(dividingBy: 40)
        return direction
    }
}

/// Keep page identity independent of the recursive split tree.
@MainActor
struct SplitWebContent: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    var topGlass: TopGlass = .none
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.aerLiftedPaneID) private var liftedPaneID

    // Reuse a single surface across tab switches. When entering or leaving
    // split view, every surviving pane keeps its own native host.
    @State private var mountedSlots: [String: Int] = [:]

    private struct Slot: Identifiable {
        let id: Int
        let page: SplitPageFrame
    }

    private func slots(for pages: [SplitPageFrame]) -> [Slot] {
        if pages.count == 1, let page = pages.first, mountedSlots.count == 1,
           let single = mountedSlots.values.first {
            return [Slot(id: single, page: page)]
        }
        var next = (mountedSlots.values.max() ?? -1) + 1
        return pages.map { page in
            if let id = mountedSlots[page.id] { return Slot(id: id, page: page) }
            defer { next += 1 }
            return Slot(id: next, page: page)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = model.splitGeometry(in: CGRect(origin: .zero, size: geometry.size))
            let visibleSlots = slots(for: layout.pages)
            let firstPageID = layout.pages.first?.id
            let exitFrame = CGRect(x: 8, y: 8, width: 22, height: 22)
            let showsExit = !layout.pages.contains { page in
                actionsFrame(for: page, firstPageID: firstPageID)?.intersects(exitFrame) == true
            }
            ZStack(alignment: .topLeading) {
                // A nested ForEach would recreate hosts when a leaf changes
                // branches. One flat collection lets native documents move.
                ForEach(visibleSlots) { slot in
                    let page = slot.page
                    SplitPageHost(webView: model.isNewPage ? nil : model.webView(for: page.id),
                                  pageID: page.id, model: model, glass: topGlass,
                                  lifted: liftedPaneID == page.id && !reduceMotion)
                    .padding(.top, -topGlass.extensionHeight)
                    .frame(width: page.frame.width, height: page.frame.height)
                    // A pickup transform may interpolate, but native viewport
                    // updates must take their final size in one layout pass.
                    .transaction { $0.animation = nil }
                    .overlay(alignment: .top) {
                        if model.splitLayout != nil {
                            Rectangle()
                                .fill(page.id == model.activeID ? palette.accent : palette.rule)
                                .frame(height: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if model.splitLayout != nil,
                           let frame = actionsFrame(for: page, firstPageID: firstPageID) {
                            SplitPaneActions(model: model, palette: palette, pageID: page.id,
                                             compact: page.frame.width < 64)
                                .padding(.top, frame.minY - page.frame.minY)
                                .padding(.trailing, 8)
                        }
                    }
                    .overlay(alignment: .top) {
                        let gripWidth = min(56, page.frame.width - 128)
                        if model.splitLayout != nil, gripWidth >= 24, page.frame.height >= 38 {
                            SplitPaneDragHandle(pageID: page.id, palette: palette)
                                .frame(width: gripWidth, height: 18)
                                .background {
                                    GeometryReader { gripGeometry in
                                        Color.clear.preference(key: PaneDragFramesKey.self,
                                                               value: [page.id: gripGeometry.frame(in: .named("aer-tabs"))])
                                    }
                                }
                                .padding(.top, 3)
                        }
                    }
                    .modifier(SplitPanePickupModifier(lifted: liftedPaneID == page.id, palette: palette))
                    .position(x: page.frame.midX, y: page.frame.midY)
                }
                ForEach(layout.dividers) { divider in
                    SplitDivider(model: model, palette: palette, divider: divider)
                        .frame(width: divider.frame.width, height: divider.frame.height)
                        .position(x: divider.frame.midX, y: divider.frame.midY)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .coordinateSpace(name: "aer-split-content")
            .onChange(of: layout.pages.map(\.id), initial: true) { _, _ in
                mountedSlots = Dictionary(uniqueKeysWithValues: visibleSlots.map { ($0.page.id, $0.id) })
            }
            .overlay(alignment: .topLeading) {
                if model.splitLayout != nil && showsExit {
                    // Keep the group action separate from each page's controls.
                    Button(action: model.exitSplit) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.subtle)
                            .frame(width: 22, height: 22)
                            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 5))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5).strokeBorder(palette.rule, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .help(AerL10n.string("Exit split view"))
                    .accessibilityLabel(AerL10n.string("Exit split view"))
                    .accessibilityIdentifier("aer-split-exit")
                    .padding(8)
                }
            }
            // WebKit lays out once at the actual size, never through animated frames.
            .transaction { $0.animation = nil }
        }
    }

    private func actionsFrame(for page: SplitPageFrame, firstPageID: String?) -> CGRect? {
        // Never place a hit target outside its native pane. Very narrow panes
        // use one menu; panes too small for a 22pt target keep Search as fallback.
        guard page.frame.width >= 38, page.frame.height >= 38 else { return nil }
        let width: CGFloat = page.frame.width < 64 ? 22 : 48
        let top: CGFloat = page.id == firstPageID && page.frame.width < 86 && page.frame.height >= 66 ? 36 : 8
        return CGRect(x: page.frame.maxX - width - 8, y: page.frame.minY + top, width: width, height: 22)
    }
}

/// Render the pickup without animating a native page's layout or replacing its
/// WebView. Pointer movement belongs to the independent floating tab card.
private struct SplitPanePickupModifier: ViewModifier {
    let lifted: Bool
    let palette: AerPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let moves = lifted && !reduceMotion
        content
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.accent.opacity(lifted ? 0.4 : 0), lineWidth: 1)
                    .scaleEffect(moves ? 0.985 : 1)
                    .offset(y: moves ? -2 : 0)
                    .shadow(color: palette.shadow.opacity(moves ? 0.7 : 0), radius: moves ? 8 : 0,
                            x: 0, y: moves ? 4 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: lifted)
                    .allowsHitTesting(false)
            }
    }
}

@MainActor
private struct SplitPaneActions: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let pageID: String
    let compact: Bool

    var body: some View {
        if compact {
            Menu {
                Button(AerL10n.string("Move to Tab")) { model.detachSplitPage(pageID) }
                Button(AerL10n.string("Close Page")) { model.closePage(pageID) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.subtle)
                    .frame(width: 22, height: 22)
                    .background(palette.canvas, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(palette.rule, lineWidth: 1) }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .help(AerL10n.string("Page actions"))
            .accessibilityLabel(AerL10n.string("Page actions"))
            .accessibilityIdentifier("aer-split-actions-" + pageID)
        } else {
            HStack(spacing: 4) {
                SplitPaneActionButton(symbol: .externalArrow, label: AerL10n.string("Move to Tab"),
                                      identifier: "aer-split-detach-" + pageID, palette: palette) {
                    model.detachSplitPage(pageID)
                }
                SplitPaneActionButton(symbol: .close, label: AerL10n.string("Close Page"),
                                      identifier: "aer-split-close-" + pageID, palette: palette) {
                    model.closePage(pageID)
                }
            }
        }
    }
}

private struct SplitPaneActionButton: View {
    let symbol: AerIcon.Symbol
    let label: String
    let identifier: String
    let palette: AerPalette
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            AerIcon(symbol)
                .frame(width: 11, height: 11)
                .foregroundStyle(hovered ? palette.ink : palette.subtle)
                .frame(width: 22, height: 22)
                .background(hovered ? palette.floating : palette.canvas, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(palette.rule, lineWidth: 1) }
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

@MainActor
private struct SplitDivider: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let divider: SplitDividerFrame
    @State private var cursorPushed = false
    @State private var dragContainer: CGRect?
    @State private var dragFraction: Double?

    var body: some View {
        Rectangle()
            .fill(palette.canvas)
            .overlay {
                if divider.axis == .horizontal {
                    Rectangle().fill(palette.rule).frame(width: min(1, divider.frame.width))
                } else {
                    Rectangle().fill(palette.rule).frame(height: min(1, divider.frame.height))
                }
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("aer-split-content"))
                    .onChanged { value in
                        if dragContainer == nil {
                            dragContainer = divider.container
                            dragFraction = divider.fraction
                        }
                        guard let container = dragContainer, let fraction = dragFraction else { return }
                        let horizontal = divider.axis == .horizontal
                        let usable = horizontal ? container.width - divider.frame.width : container.height - divider.frame.height
                        let translation = horizontal ? value.translation.width : value.translation.height
                        guard usable > 0 else { return }
                        model.resizeSplit(fraction + Double(translation / usable), dividerID: divider.id, persist: false)
                    }
                    .onEnded { _ in
                        model.commitSplitResize()
                        dragContainer = nil
                        dragFraction = nil
                    }
            )
            .onHover { hovering in
                if hovering && !cursorPushed {
                    (divider.axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                    cursorPushed = true
                } else if !hovering && cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
            .onDisappear {
                if dragContainer != nil { model.commitSplitResize() }
                if cursorPushed { NSCursor.pop(); cursorPushed = false }
                dragContainer = nil
                dragFraction = nil
            }
    }
}

@MainActor
private struct SplitPageHost: NSViewRepresentable {
    let webView: WKWebView?
    let pageID: String
    let model: BrowserModel
    let glass: TopGlass
    let lifted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Coordinator { Coordinator(pageID: pageID, model: model) }

    func makeNSView(context: Context) -> GlassPageHost<Container> {
        let container = GlassPageHost(page: Container())
        updateNSView(container, context: context)
        context.coordinator.startMonitoring()
        return container
    }

    func updateNSView(_ host: GlassPageHost<Container>, context: Context) {
        host.glass = glass
        let container = host.page
        context.coordinator.bind(webView, to: pageID)
        let animate = model.splitLayout == nil && !model.isUtilityTabSelected &&
            PageReveal.enabled(model.preferences.appearance, reduceMotion: reduceMotion,
                               powerLimited: PageReveal.systemLimitsMotion)
        guard let webView else {
            container.showHome(animate: animate)
            return
        }
        container.attach(webView, animate: animate)
        model.mountWakeCover(for: pageID, in: container)
        container.setLifted(lifted, animated: !reduceMotion && !context.transaction.disablesAnimations)
    }

    static func dismantleNSView(_ host: GlassPageHost<Container>, coordinator: Coordinator) {
        coordinator.stopMonitoring()
        host.page.detach()
    }

    final class Container: NSView {
        private weak var embedded: WKWebView?
        private var lifted = false

        func setLifted(_ value: Bool, animated: Bool) {
            guard value != lifted else { return }
            wantsLayer = true
            guard let layer else { return }
            lifted = value
            let previous = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
            var target = value ? CATransform3DMakeScale(0.985, 0.985, 1) : CATransform3DIdentity
            if value { target.m42 = layer.isGeometryFlipped ? -2 : 2 }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayerTransform = target
            CATransaction.commit()
            layer.removeAnimation(forKey: "aer-pane-pickup")
            if animated {
                let animation = CABasicAnimation(keyPath: "sublayerTransform")
                animation.fromValue = NSValue(caTransform3D: previous)
                animation.toValue = NSValue(caTransform3D: target)
                animation.duration = 0.12
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(animation, forKey: "aer-pane-pickup")
            }
        }

        private var showingHome = false

        func showHome(animate: Bool) {
            guard !showingHome else { return }
            showingHome = true
            detach(crossfade: animate && embedded != nil && window != nil)
        }

        func attach(_ webView: WKWebView, animate: Bool) {
            guard embedded !== webView || webView.superview !== self else { return }
            // A split can collapse before SwiftUI dismantles its leaf hosts.
            // Transfer ownership between our containers in the same update.
            // Leave WebKit-owned hosts (such as fullscreen) untouched.
            if let parent = webView.superview, parent !== self, parent.window != nil {
                guard let previous = parent as? Container, previous.embedded === webView else { return }
                previous.detach()
            }
            wantsLayer = true
            detach(crossfade: animate && (showingHome || embedded?.superview === self) && window != nil)
            showingHome = false
            webView.removeFromSuperview()
            embedded = webView
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            webView.frame = bounds
            addSubview(webView)
        }

        func detach(crossfade: Bool = false) {
            setLifted(false, animated: false)
            layer?.removeAnimation(forKey: "aer-pane-pickup")
            if crossfade, let layer {
                // Install the transition while the outgoing frame is still
                // attached. The incoming WKWebView takes focus immediately.
                PageReveal.crossfade(on: layer)
            } else {
                layer?.removeAnimation(forKey: PageReveal.transitionKey)
            }
            embedded?.layer?.removeAnimation(forKey: PageReveal.animationKey)
            for view in subviews where view.identifier?.rawValue.hasPrefix("aer-wake-") == true {
                view.removeFromSuperview()
            }
            if embedded?.superview === self { embedded?.removeFromSuperview() }
            embedded = nil
        }
    }

    @MainActor final class Coordinator {
        private var pageID: String
        weak var model: BrowserModel?
        weak var webView: WKWebView?
        private var monitor: Any?
        private var zoomScroll = PageZoomScrollState()

        init(pageID: String, model: BrowserModel) {
            self.pageID = pageID
            self.model = model
        }

        func bind(_ view: WKWebView?, to id: String) {
            if webView !== view { zoomScroll.reset() }
            pageID = id
            webView = view
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .scrollWheel]) { [weak self] event in
                guard let self else { return event }
                if event.type == .scrollWheel { return self.zoomIfNeeded(event) }
                self.focusIfNeeded(event)
                return event
            }
        }

        private func zoomIfNeeded(_ event: NSEvent) -> NSEvent? {
            let continuation = zoomScroll.capturesMomentum && (!event.momentumPhase.isEmpty ||
                event.phase.contains(.ended) || event.phase.contains(.cancelled))
            // Ordinary scrolling takes the original AppKit path immediately.
            guard event.modifierFlags.contains(.command) || continuation else { zoomScroll.reset(); return event }
            guard let model, !model.searchExpanded, !model.tabsPresented,
                  !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy,
                  model.panel == nil, model.canZoomPage(pageID),
                  let webView, let window = webView.window, event.window === window,
                  window.attachedSheet == nil else { zoomScroll.reset(); return event }
            // An owned inertia tail remains suppressed after Command is released
            // or the pointer leaves the pane. Other panes' momentum stays native.
            if !continuation {
                guard webView.bounds.contains(webView.convert(event.locationInWindow, from: nil)),
                      let root = window.contentView,
                      let hit = root.hitTest(root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow),
                      hit === webView || hit.isDescendant(of: webView) else { zoomScroll.reset(); return event }
            }
            let action = zoomScroll.action(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                                           precise: event.hasPreciseScrollingDeltas,
                                           inverted: event.isDirectionInvertedFromDevice,
                                           phase: event.phase, momentum: event.momentumPhase,
                                           modifiers: event.modifierFlags, timestamp: event.timestamp)
            switch action {
            case .passThrough: return event
            case .consume: return nil
            case .zoomIn, .zoomOut:
                model.focusSplitPage(pageID)
                if action == .zoomIn { model.zoomIn() } else { model.zoomOut() }
                return nil
            }
        }

        private func focusIfNeeded(_ event: NSEvent) {
            guard let model, model.splitLayout != nil, model.activeID != pageID,
                  !model.searchExpanded, !model.welcomePresented, !model.preparingWelcome,
                  model.panel == nil, !model.tabsPresented,
                  let webView, let window = webView.window, event.window === window,
                  webView.bounds.contains(webView.convert(event.locationInWindow, from: nil)),
                  let root = window.contentView,
                  // NSView.hitTest expects a point in its superview's space.
                  // A flipped hosting view otherwise swaps top/bottom panes.
                  let hit = root.hitTest(root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow),
                  hit === webView || hit.isDescendant(of: webView) else { return }
            model.focusSplitPage(pageID)
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            zoomScroll.reset()
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
