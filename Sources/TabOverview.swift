import AppKit
import CoreImage
import SwiftUI
import WebKit

/// Values that change on every frame of a pinch. Only the camera, the
/// backdrop's fade and the moving page observe them, so the tiles themselves
/// are not rebuilt while the fingers move.
@MainActor final class TabOverviewPace: ObservableObject {
    /// 0: the focused page fills its pane. 1: it rests in its tile.
    @Published var progress: CGFloat = 1
    /// Picture frames of the laid-out tiles, in the overview's coordinates.
    @Published var tileFrames: [String: CGRect] = [:]
    /// The pane's frame in the overview's coordinates.
    @Published var sourceRect: CGRect = .zero

    var reveal: Double { Double(min(1, max(0, progress))) }
}

/// The page between its pane and its tile: driven by the fingers while a pinch
/// lasts, then by a spring that keeps the fingers' speed.
@MainActor final class TabOverviewMotion: ObservableObject {
    /// The "+" tile, which grows into a new blank tab.
    static let newTabID = "aer-overview-new-tab"

    let pace = TabOverviewPace()
    /// The tab moving between pane and tile; nil while the overview rests.
    @Published private(set) var focusID: String?
    /// A full-size picture of the page the overview was opened from.
    @Published private(set) var liveImage: NSImage?
    @Published private(set) var liveImageID: String?
    /// A small blurred picture behind the tiles, made once per opening.
    @Published private(set) var backdrop: NSImage?
    /// Proportions of the page's pane, shared by every tile.
    @Published private(set) var aspect: CGFloat = 16 / 10
    @Published private(set) var settling = false
    /// The tile under the pointer.
    @Published var hoveredID: String?
    /// The keyboard's tile. Kept here, not in the browser model, so hovering
    /// never redraws the browser behind the overview.
    @Published var selectionID: String?
    var reduceMotion = false
    var sourceRectProvider: () -> CGRect = { .zero }
    var boundsProvider: () -> CGRect = { .zero }
    var activeWebView: () -> WKWebView? = { nil }
    private var generation = 0
    private var snapshotGeneration = 0
    private var lastSample: (time: TimeInterval, value: CGFloat)?
    /// Progress per second at the last finger movement.
    private var velocity: CGFloat = 0

    var isMoving: Bool { focusID != nil || settling }

    func image(for id: String, model: BrowserModel) -> NSImage? {
        (liveImageID == id ? liveImage : nil) ?? model.tabSnapshot(id)
    }

    /// A tile's frame is its picture; its title bar sits just above it.
    func tile(at point: CGPoint) -> String? {
        guard point.y > TabOverview.headerHeight else { return nil }
        return pace.tileFrames.first { _, frame in
            CGRect(x: frame.minX, y: frame.minY - TabOverviewTile.barHeight,
                   width: frame.width, height: frame.height + TabOverviewTile.barHeight).contains(point)
        }?.key
    }

    // MARK: Pinch in on a page

    func beginEnter(model: BrowserModel) {
        generation += 1
        snapshotGeneration += 1
        let token = snapshotGeneration
        let id = model.selectedTabID
        updateSource(pane: true)
        focusID = id
        liveImage = nil
        liveImageID = nil
        backdrop = model.tabSnapshot(id).flatMap(Self.blurred)
        selectionID = id
        settling = false
        startTracking(at: 0)
        model.showTabOverview()
        guard let webView = activeWebView() else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let self, token == self.snapshotGeneration, let image else { return }
            self.liveImage = image
            self.liveImageID = id
            self.backdrop = Self.blurred(image) ?? self.backdrop
        }
    }

    func finishEnter(commit: Bool, model: BrowserModel) {
        if commit {
            settle(to: 1) { [weak self] in self?.focusID = nil }
        } else {
            settle(to: 0) { model.dismissTabOverview() }
        }
    }

    // MARK: Pinch out over a tile

    func beginExit(_ id: String) {
        generation += 1
        updateSource(pane: id != Self.newTabID)
        focusID = id
        settling = false
        startTracking(at: 1)
    }

    func finishExit(commit: Bool, model: BrowserModel) {
        guard let id = focusID else { return }
        if commit { open(id, model: model) }
        else { settle(to: 1) { [weak self] in self?.focusID = nil } }
    }

    func track(_ value: CGFloat, mode: TabOverviewPinch.Mode, time: TimeInterval) {
        let progress = mode == .enter ? value : 1 - value
        if let last = lastSample, time > last.time {
            let instant = (progress - last.value) / CGFloat(time - last.time)
            velocity = velocity * 0.35 + instant * 0.65
        }
        lastSample = (time, progress)
        pace.progress = progress
    }

    /// A click, Return, Escape or a completed pinch out: the tile grows into
    /// its pane first, and only then is the tab selected underneath it. Page
    /// work never shares frames with the motion; the picture covers the pane
    /// until WebKit has drawn the page.
    func open(_ id: String, model: BrowserModel) {
        if focusID != id || pace.sourceRect.width <= 1 { updateSource(pane: id != Self.newTabID) }
        focusID = id
        settle(to: 0) { [weak self] in
            guard let self else { return }
            if id == Self.newTabID { model.newPageFromOverview() } else { model.activateFromOverview(id) }
            self.settling = true
            let token = self.generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
                guard let self, token == self.generation else { return }
                model.dismissTabOverview()
            }
        }
    }

    /// Tile proportions follow the pane before the overview first lays out.
    func refreshAspect() {
        let rect = sourceRectProvider()
        guard rect.width > 1, rect.height > 1 else { return }
        let value = min(2.4, max(0.8, rect.width / rect.height))
        if abs(value - aspect) > 0.001 { aspect = value }
    }

    func reset() {
        generation += 1
        snapshotGeneration += 1
        pace.progress = 1
        pace.tileFrames = [:]
        pace.sourceRect = .zero
        focusID = nil
        liveImage = nil
        liveImageID = nil
        backdrop = nil
        settling = false
        hoveredID = nil
        selectionID = nil
        lastSample = nil
        velocity = 0
    }

    private func updateSource(pane: Bool) {
        // A new tab shows its start page across the whole window.
        let rect = pane ? sourceRectProvider() : boundsProvider()
        pace.sourceRect = rect
        if pane, rect.width > 1, rect.height > 1 {
            let value = min(2.4, max(0.8, rect.width / rect.height))
            if abs(value - aspect) > 0.001 { aspect = value }
        }
    }

    private func startTracking(at value: CGFloat) {
        lastSample = nil
        velocity = 0
        pace.progress = value
    }

    private func settle(to target: CGFloat, completion: @escaping () -> Void) {
        generation += 1
        let token = generation
        settling = true
        let done = { [weak self] in
            guard let self, token == self.generation else { return }
            self.settling = false
            completion()
        }
        let distance = target - pace.progress
        // The spring starts at the fingers' speed, so a release never jolts.
        let initial = abs(distance) > 0.001 ? max(-24, min(24, velocity / distance)) : 0
        velocity = 0
        lastSample = nil
        if reduceMotion {
            pace.progress = target
            done()
            return
        }
        withAnimation(.interpolatingSpring(mass: 1, stiffness: 210, damping: 27, initialVelocity: initial)) {
            pace.progress = target
        } completion: {
            done()
        }
    }

    private static let imageContext = CIContext(options: [.cacheIntermediates: false])

    /// A 240-point blurred copy: cheap to scale and never re-blurred per frame.
    static func blurred(_ image: NSImage) -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let input = CIImage(cgImage: cgImage)
        guard input.extent.width > 1 else { return nil }
        let scale = 240 / input.extent.width
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 9).cropped(to: small.extent)
        guard let output = imageContext.createCGImage(blurred, from: small.extent) else { return nil }
        return NSImage(cgImage: output, size: small.extent.size)
    }
}

/// Window-wide observer of trackpad pinches. Other windows, sheets, setup and
/// import keep native behaviour.
struct TabOverviewGestureBridge: NSViewRepresentable {
    let model: BrowserModel
    let motion: TabOverviewMotion

    func makeCoordinator() -> Coordinator { Coordinator(model: model, motion: motion) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.attach()
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.model = model
        context.coordinator.motion = motion
        context.coordinator.view = view
        context.coordinator.attach()
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor final class Coordinator {
        weak var model: BrowserModel?
        weak var motion: TabOverviewMotion?
        weak var view: NSView?
        private var monitor: Any?
        private var pinch = TabOverviewPinch()

        init(model: BrowserModel, motion: TabOverviewMotion) {
            self.model = model
            self.motion = motion
        }

        func attach() {
            motion?.sourceRectProvider = { [weak self] in self?.sourceRect() ?? .zero }
            motion?.boundsProvider = { [weak self] in self?.bounds() ?? .zero }
            motion?.activeWebView = { [weak self] in self?.activeWebView() }
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            pinch.reset()
        }

        private func activeWebView() -> WKWebView? {
            guard let model, !model.isUtilityTabSelected, let window = view?.window,
                  let webView = model.webView(for: model.activeID), webView.window === window,
                  webView.bounds.width > 1, webView.bounds.height > 1 else { return nil }
            return webView
        }

        private func bounds() -> CGRect {
            guard let view else { return .zero }
            return CGRect(origin: .zero, size: view.bounds.size)
        }

        /// The focused pane in SwiftUI's top-left coordinates of the overview.
        private func sourceRect() -> CGRect {
            guard let view else { return .zero }
            guard let webView = activeWebView() else { return bounds() }
            let rect = view.convert(webView.bounds, from: webView)
            if view.isFlipped { return rect }
            return CGRect(x: rect.minX, y: view.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        }

        /// The tile under the pointer, even before it has moved over the overview.
        private func tile(under event: NSEvent) -> String? {
            guard let view, let motion else { return nil }
            let point = view.convert(event.locationInWindow, from: nil)
            return motion.tile(at: view.isFlipped ? point : CGPoint(x: point.x, y: view.bounds.height - point.y))
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let model, let motion, let window = view?.window, event.window === window,
                  window.attachedSheet == nil, model.canShowTabOverview || model.tabOverviewPresented else {
                abandon()
                return event
            }
            // A spring already running finishes before the next gesture.
            if motion.settling && pinch.mode == nil {
                pinch.reset()
                return model.tabOverviewPresented ? nil : event
            }
            let tileID = model.tabOverviewPresented && pinch.mode == nil ? tile(under: event) : nil
            switch pinch.action(magnification: event.magnification, phase: event.phase,
                                overviewShown: model.tabOverviewPresented, overTile: tileID != nil) {
            case .passThrough:
                return event
            case .consume:
                return nil
            case .begin(.enter):
                motion.beginEnter(model: model)
                return nil
            case .begin(.exit):
                if let tileID { motion.beginExit(tileID) } else { pinch.reset() }
                return nil
            case .update(let value):
                if let mode = pinch.mode { motion.track(value, mode: mode, time: event.timestamp) }
                return nil
            case .finish(.enter, let commit):
                motion.finishEnter(commit: commit, model: model)
                return nil
            case .finish(.exit, let commit):
                motion.finishExit(commit: commit, model: model)
                return nil
            }
        }

        /// The window lost the gesture midway: return to where it started.
        private func abandon() {
            if let mode = pinch.mode, let model, let motion {
                if mode == .enter { motion.finishEnter(commit: false, model: model) }
                else { motion.finishExit(commit: false, model: model) }
            }
            pinch.reset()
        }
    }
}

private struct TabOverviewTileFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Liquid Glass on macOS 26; a material card before it, or with glass off.
private struct TabOverviewGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let strength: Double
    let palette: AerPalette
    var interactive = false

    @ViewBuilder func body(content: Content) -> some View {
        if strength <= 0 {
            content
                .background { shape.fill(palette.floating) }
                .overlay { shape.strokeBorder(palette.rule.opacity(0.9), lineWidth: 1).allowsHitTesting(false) }
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(palette.floating.opacity(0.5 * (1 - strength))).interactive(interactive),
                                in: shape)
        } else {
            content
                .background { shape.fill(.regularMaterial) }
                .overlay { shape.strokeBorder(palette.rule.opacity(0.75), lineWidth: 1).allowsHitTesting(false) }
        }
    }
}

/// Every tab as a large tile with its last snapshot. Snapshots come only
/// from pages already in the window: opening the overview never wakes a tab.
@MainActor struct TabOverview: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var motion: TabOverviewMotion
    let palette: AerPalette
    let reduceMotion: Bool
    let glassStrength: Double
    @FocusState private var focused: Bool
    @State private var keyboardMoved = false

    static let space = "aer-tab-overview"
    static let headerHeight: CGFloat = 72
    private static let tileMinimum: CGFloat = 400
    private static let spacing: CGFloat = 24
    private static let inset: CGFloat = 32

    private var tabIDs: [String] { model.topLevelPages.map(\.id) + model.openUtilityTabs.map(\.rawValue) }
    private var tileMotion: Animation? { reduceMotion ? nil : .smooth(duration: 0.32) }

    var body: some View {
        GeometryReader { geometry in
            let count = Self.columnCount(for: geometry.size.width)
            ZStack(alignment: .topLeading) {
                TabOverviewBackdrop(pace: motion.pace, image: motion.backdrop, palette: palette, size: geometry.size)
                TabOverviewCameraStage(pace: motion.pace, focusID: motion.focusID, size: geometry.size) {
                    VStack(spacing: 0) {
                        header
                        grid(columns: count)
                    }
                    // Measured before the camera's transform: tile frames stay
                    // still while it zooms, so no frame is re-reported per step.
                    .coordinateSpace(name: Self.space)
                }
                if let id = motion.focusID {
                    TabOverviewMorph(pace: motion.pace, id: id, size: geometry.size,
                                     image: id == TabOverviewMotion.newTabID ? nil : motion.image(for: id, model: model),
                                     icon: model.tabIcon(id),
                                     symbol: BrowserModel.UtilityTab(rawValue: id)?.symbol,
                                     blank: id == TabOverviewMotion.newTabID,
                                     palette: palette)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .onPreferenceChange(TabOverviewTileFrames.self) { frames in
                // While the camera moves, tiles keep their resting frames: the
                // zoom is only drawn, so the page and its tile stay together.
                let pace = motion.pace
                let needsFocus = motion.focusID.map { pace.tileFrames[$0] == nil } ?? false
                guard !motion.isMoving || needsFocus, pace.tileFrames != frames else { return }
                pace.tileFrames = frames
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return, .escape]) { press in
                guard !motion.isMoving,
                      press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                switch press.key {
                case .leftArrow: moveSelection(-1)
                case .rightArrow: moveSelection(1)
                case .upArrow: moveSelection(-count)
                case .downArrow: moveSelection(count)
                case .return: motion.open(motion.selectionID ?? model.selectedTabID, model: model)
                case .escape: motion.open(model.selectedTabID, model: model)
                default: return .ignored
                }
                return .handled
            }
        }
        .foregroundStyle(palette.ink)
        .allowsHitTesting(!motion.isMoving)
        .onAppear {
            motion.refreshAspect()
            focused = true
        }
        .onChange(of: tabIDs) { _, ids in
            if motion.selectionID.map({ !ids.contains($0) }) ?? true {
                motion.selectionID = model.selectedTabID
            }
            if let hovered = motion.hoveredID, hovered != TabOverviewMotion.newTabID, !ids.contains(hovered) {
                motion.hoveredID = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("All tabs"))
    }

    static func columnCount(for width: CGFloat) -> Int {
        max(1, Int((width - inset * 2 + spacing) / (tileMinimum + spacing)))
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 8) {
                Text(AerText.tabs)
                    .font(.system(size: 13, weight: .semibold))
                Text("\(model.selectableTabCount)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.subtle)
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 16)
            .frame(height: 32)
            .modifier(TabOverviewGlass(shape: Capsule(), strength: glassStrength, palette: palette))
            HStack {
                Spacer()
                Button { motion.open(model.selectedTabID, model: model) } label: {
                    AerIcon(.close)
                        .frame(width: 13, height: 13)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .modifier(TabOverviewGlass(shape: Circle(), strength: glassStrength, palette: palette, interactive: true))
                .accessibilityLabel(AerL10n.string("Close tab overview"))
                .help(AerL10n.string("Close tab overview"))
            }
            .padding(.horizontal, Self.inset)
        }
        .frame(height: Self.headerHeight)
    }

    private func grid(columns count: Int) -> some View {
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing, alignment: .top),
                                             count: count),
                              alignment: .leading, spacing: Self.spacing) {
                        ForEach(model.topLevelPages) { page in
                            pageTile(page)
                                .id(page.id)
                                .transition(.scale(scale: 0.92).combined(with: .opacity))
                        }
                        ForEach(model.openUtilityTabs, id: \.self) { tab in
                            utilityTile(tab)
                                .id(tab.rawValue)
                                .transition(.scale(scale: 0.92).combined(with: .opacity))
                        }
                        newTabTile
                    }
                    .padding(.horizontal, Self.inset)
                    .padding(.top, 4)
                    .padding(.bottom, Self.inset)
                    .animation(tileMotion, value: tabIDs)
            }
            .scrollIndicators(.hidden)
            .onAppear {
                if motion.selectionID == nil { motion.selectionID = model.selectedTabID }
                let id = model.selectedTabID
                reader.scrollTo(id, anchor: .center)
                DispatchQueue.main.async { reader.scrollTo(id, anchor: .center) }
            }
            .onChange(of: motion.selectionID) { _, id in
                // Only the keyboard scrolls; hovering a tile never moves the grid.
                guard keyboardMoved, let id, !motion.isMoving else { return }
                keyboardMoved = false
                withAnimation(tileMotion) { reader.scrollTo(id) }
            }
        }
    }

    // MARK: Tiles

    private func pageTile(_ page: PageRecord) -> some View {
        let paneCount = model.tabPaneCount(page.id)
        return tile(id: page.id, title: Self.title(of: page, paneCount: paneCount), icon: model.tabIcon(page.id),
                    symbol: nil, image: motion.image(for: page.id, model: model), paneCount: paneCount)
    }

    private func utilityTile(_ tab: BrowserModel.UtilityTab) -> some View {
        tile(id: tab.rawValue, title: tab.title, icon: nil, symbol: tab.symbol, image: nil, paneCount: 1)
    }

    private var newTabTile: some View {
        tile(id: TabOverviewMotion.newTabID, title: AerText.newPage, icon: nil, symbol: "plus",
             image: nil, paneCount: 1, isNewTab: true)
    }

    private func tile(id: String, title: String, icon: NSImage?, symbol: String?, image: NSImage?,
                      paneCount: Int, isNewTab: Bool = false) -> some View {
        TabOverviewTile(
            id: id, title: title, icon: icon, symbol: symbol, image: image, paneCount: paneCount,
            isNewTab: isNewTab,
            aspect: motion.aspect,
            active: !isNewTab && id == model.selectedTabID,
            selected: id == motion.selectionID,
            hidesPreview: id == motion.focusID,
            moving: motion.isMoving,
            palette: palette, reduceMotion: reduceMotion, glassStrength: glassStrength,
            hover: { hovering in
                if hovering {
                    motion.hoveredID = id
                    if !isNewTab { motion.selectionID = id }
                } else if motion.hoveredID == id {
                    motion.hoveredID = nil
                }
            },
            open: { motion.open(id, model: model) },
            close: isNewTab ? nil : {
                if motion.hoveredID == id { motion.hoveredID = nil }
                model.closeTab(id)
            }
        )
    }

    private func moveSelection(_ offset: Int) {
        let ids = tabIDs
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex { $0 == motion.selectionID } ?? ids.firstIndex(of: model.selectedTabID) ?? 0
        keyboardMoved = true
        motion.selectionID = ids[max(0, min(ids.count - 1, index + offset))]
    }

    static func title(of page: PageRecord, paneCount: Int) -> String {
        if paneCount == 1 && page.url.isEmpty { return AerText.newPage }
        let value = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (page.url.isEmpty ? AerText.newPage : page.url.displayHost) : value
    }
}

/// Blurred page behind the tiles; only its fade follows the fingers.
@MainActor private struct TabOverviewBackdrop: View {
    @ObservedObject var pace: TabOverviewPace
    let image: NSImage?
    let palette: AerPalette
    let size: CGSize

    var body: some View {
        ZStack {
            palette.canvas
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .opacity(0.6)
                    .accessibilityHidden(true)
            }
            palette.canvas.opacity(0.28)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .opacity(min(1, pace.reveal * 1.5))
    }
}

/// Safari's camera: the whole grid zooms around the moving tile, so the tile
/// grows until it is the page and its neighbours leave the window. Only this
/// wrapper redraws per frame; its content is built once.
@MainActor private struct TabOverviewCameraStage<Content: View>: View {
    @ObservedObject var pace: TabOverviewPace
    let focusID: String?
    let size: CGSize
    @ViewBuilder let content: Content

    var body: some View {
        let camera = self.camera
        // Only a transform per frame. The fade, which needs an offscreen pass,
        // runs only in the last third, next to the pane.
        content
            .geometryGroup()
            .scaleEffect(max(0.01, camera.scale), anchor: camera.anchor)
            .offset(camera.offset)
            .opacity(min(1, pace.reveal / 0.35))
    }

    private var camera: (scale: CGFloat, anchor: UnitPoint, offset: CGSize) {
        guard let focusID, let target = pace.tileFrames[focusID], target.width > 1,
              size.width > 1, size.height > 1 else { return (1, .center, .zero) }
        let source = pace.sourceRect.width > 1 ? pace.sourceRect : CGRect(origin: .zero, size: size)
        let away = 1 - pace.progress
        return (1 + (source.width / target.width - 1) * away,
                UnitPoint(x: target.midX / size.width, y: target.midY / size.height),
                CGSize(width: (source.midX - target.midX) * away, height: (source.midY - target.midY) * away))
    }
}

/// The page itself between pane and tile. It is laid out once at the pane's
/// size and only transformed per frame: no layout, shadow or resampling.
@MainActor private struct TabOverviewMorph: View {
    @ObservedObject var pace: TabOverviewPace
    let id: String
    let size: CGSize
    let image: NSImage?
    let icon: NSImage?
    let symbol: String?
    let blank: Bool
    let palette: AerPalette

    var body: some View {
        if let target = pace.tileFrames[id] {
            let source = pace.sourceRect.width > 1 ? pace.sourceRect : CGRect(origin: .zero, size: size)
            let p = pace.progress
            let scale = max(0.01, 1 + (target.width / source.width - 1) * p)
            let x = source.minX + (target.minX - source.minX) * p
            let y = source.minY + (target.minY - source.minY) * p
            // The tile's corner, in the unscaled picture's units.
            let radius = max(0, TabOverviewTile.radius * min(1, max(0, p)) / scale)
            Group {
                if blank {
                    palette.canvas
                } else {
                    TabOverviewPreview(image: image, icon: icon, symbol: symbol, palette: palette)
                }
            }
            .frame(width: source.width, height: source.height)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius,
                                              style: .continuous))
            // Without a picture yet, the real page underneath shows instead.
            .opacity(image == nil && !blank ? pace.reveal : 1)
            .scaleEffect(scale, anchor: .topLeading)
            .offset(x: x, y: y)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A page's picture, top-aligned, or its icon when there is none yet.
@MainActor private struct TabOverviewPreview: View {
    let image: NSImage?
    let icon: NSImage?
    let symbol: String?
    let palette: AerPalette

    var body: some View {
        Color.clear
            .background(palette.canvas)
            .overlay(alignment: .top) {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else if let icon {
                    Image(nsImage: icon)
                        .resizable().interpolation(.high).scaledToFit()
                        .frame(width: 40, height: 40)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(palette.subtle)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    AerIcon(.globe)
                        .frame(width: 34, height: 34)
                        .foregroundStyle(palette.subtle)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipped()
    }
}

/// Native press feedback for a tile's picture.
private struct TabOverviewPressStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .brightness(configuration.isPressed ? -0.03 : 0)
            .animation(reduceMotion ? nil : .smooth(duration: 0.12), value: configuration.isPressed)
    }
}

@MainActor struct TabOverviewTile: View {
    let id: String
    let title: String
    let icon: NSImage?
    let symbol: String?
    let image: NSImage?
    let paneCount: Int
    let isNewTab: Bool
    let aspect: CGFloat
    let active: Bool
    let selected: Bool
    let hidesPreview: Bool
    let moving: Bool
    let palette: AerPalette
    let reduceMotion: Bool
    let glassStrength: Double
    let hover: (Bool) -> Void
    let open: () -> Void
    let close: (() -> Void)?
    @State private var hovered = false
    @State private var closeHovered = false

    static let radius: CGFloat = 14
    static let barHeight: CGFloat = 32
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.radius, style: .continuous) }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Button(action: open) {
                picture
                    .aspectRatio(aspect, contentMode: .fit)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: TabOverviewTileFrames.self,
                                                   value: [id: proxy.frame(in: .named(TabOverview.space))])
                        }
                    }
                    .opacity(hidesPreview ? 0 : 1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TabOverviewPressStyle(reduceMotion: reduceMotion))
            .accessibilityLabel(isNewTab ? title : AerL10n.format(active ? "Active tab: %@" : "Tab: %@", title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityValue(paneCount > 1 ? AerL10n.format("%d panes", paneCount) : "")
        }
        .clipShape(shape)
                // Solid chrome, like Safari's tiles: glass on every tile would be
        // re-sampled on every frame of the zoom. Glass stays on the controls.
        .background { shape.fill(palette.floating) }
        .compositingGroup()
        .overlay {
            shape.strokeBorder(active ? palette.accent : (selected ? palette.accent.opacity(0.5) : palette.rule.opacity(0.55)),
                               lineWidth: active ? 2 : (selected ? 1.5 : 0.5))
                .allowsHitTesting(false)
        }
        // Shadows are costly under a moving camera; tiles rest flat meanwhile.
        .shadow(color: moving ? .clear : palette.shadow.opacity(hovered ? 0.85 : 0.45),
                radius: hovered ? 18 : 10, x: 0, y: hovered ? 9 : 5)
        .scaleEffect(hovered && !moving && !reduceMotion ? 1.012 : 1)
        .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
        .onHover { value in
            hovered = value
            hover(value)
        }
        .contextMenu {
            if let close { Button(AerText.closePage, action: close) }
        }
    }

    @ViewBuilder private var picture: some View {
        if isNewTab {
            ZStack {
                palette.ink.opacity(hovered ? 0.07 : 0.04)
                AerIcon(.plus)
                    .frame(width: 34, height: 34)
                    .foregroundStyle(hovered ? palette.ink : palette.subtle)
            }
        } else {
            TabOverviewPreview(image: image, icon: icon, symbol: symbol, palette: palette)
        }
    }

    /// Safari's tile bar: close on the left, the site centred.
    private var titleBar: some View {
        ZStack {
            HStack(spacing: 7) {
                Group {
                    if isNewTab {
                        AerIcon(.plus).foregroundStyle(palette.subtle)
                    } else if let icon {
                        Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
                    } else if let symbol {
                        Image(systemName: symbol).font(.system(size: 11))
                    } else {
                        AerIcon(.page).foregroundStyle(palette.subtle)
                    }
                }
                .frame(width: 15, height: 15)
                .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                    .foregroundStyle(isNewTab ? palette.subtle : palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if paneCount > 1 {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.subtle)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 40)
            if let close {
                HStack {
                    Button(action: close) {
                        AerIcon(.close)
                            .frame(width: 11, height: 11)
                            .foregroundStyle(closeHovered ? palette.ink : palette.subtle)
                            .frame(width: 22, height: 22)
                            .background(palette.ink.opacity(closeHovered ? 0.12 : 0), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .opacity(hovered || active ? 1 : 0)
                    .onHover { closeHovered = $0 }
                    .accessibilityLabel(AerL10n.format("Close tab: %@", title))
                    .help(AerText.closePage)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.barHeight)
    }
}
