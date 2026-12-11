import AppKit
import SwiftUI
import WebKit

/// The shared position of the page between its pane and its tile, driven by
/// the fingers while a pinch lasts and by a spring once they lift.
@MainActor final class TabOverviewMotion: ObservableObject {
    /// 0: the focused page fills its pane. 1: it rests in its tile.
    @Published private(set) var progress: CGFloat = 1
    /// The tab moving between pane and tile; nil while the overview rests.
    @Published private(set) var focusID: String?
    /// The pane's frame in the overview's coordinates.
    @Published private(set) var sourceRect: CGRect = .zero
    /// A full-size picture of the page the overview was opened from.
    @Published private(set) var liveImage: NSImage?
    @Published private(set) var liveImageID: String?
    @Published private(set) var settling = false
    /// The tile under the pointer: the only one a pinch out can open.
    @Published var hoveredID: String?
    /// Preview frames of the laid-out tiles, in the overview's coordinates.
    @Published var tileFrames: [String: CGRect] = [:]
    var reduceMotion = false
    var sourceRectProvider: () -> CGRect = { .zero }
    var activeWebView: () -> WKWebView? = { nil }
    private var generation = 0
    private var snapshotGeneration = 0

    var isMoving: Bool { focusID != nil || settling }

    var sourceAspect: CGFloat {
        let rect = sourceRect.width > 1 ? sourceRect : sourceRectProvider()
        guard rect.width > 1, rect.height > 1 else { return 16 / 10 }
        return min(2.4, max(0.8, rect.width / rect.height))
    }

    func tile(at point: CGPoint) -> String? {
        // Tiles scrolled under the header are hidden there.
        guard point.y > TabOverview.headerHeight else { return nil }
        // A tile's frame is its picture; its title bar sits just above.
        return tileFrames.first { _, frame in
            CGRect(x: frame.minX, y: frame.minY - TabOverviewTile.barHeight,
                   width: frame.width, height: frame.height + TabOverviewTile.barHeight).contains(point)
        }?.key
    }

    func image(for id: String, model: BrowserModel) -> NSImage? {
        (liveImageID == id ? liveImage : nil) ?? model.tabSnapshot(id)
    }

    // MARK: Pinch in on a page

    func beginEnter(model: BrowserModel) {
        generation += 1
        snapshotGeneration += 1
        let token = snapshotGeneration
        sourceRect = sourceRectProvider()
        focusID = model.selectedTabID
        liveImage = nil
        liveImageID = nil
        settling = false
        progress = 0
        model.showTabOverview()
        guard let webView = activeWebView() else { return }
        let id = model.selectedTabID
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let self, token == self.snapshotGeneration, let image else { return }
            self.liveImage = image
            self.liveImageID = id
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
        sourceRect = sourceRectProvider()
        focusID = id
        settling = false
        progress = 1
    }

    func finishExit(commit: Bool, model: BrowserModel) {
        guard let id = focusID else { return }
        if commit { open(id, model: model) }
        else { settle(to: 1) { [weak self] in self?.focusID = nil } }
    }

    func track(_ value: CGFloat, mode: TabOverviewPinch.Mode) {
        progress = mode == .enter ? value : 1 - value
    }

    /// A click, Return, Escape or a completed pinch out: the tile grows into
    /// its page, which is already selected underneath.
    func open(_ id: String, model: BrowserModel) {
        if sourceRect.width <= 1 || focusID == nil { sourceRect = sourceRectProvider() }
        focusID = id
        model.activateFromOverview(id)
        settle(to: 0) { model.dismissTabOverview() }
    }

    func reset() {
        generation += 1
        snapshotGeneration += 1
        progress = 1
        focusID = nil
        liveImage = nil
        liveImageID = nil
        settling = false
        hoveredID = nil
        tileFrames = [:]
        sourceRect = .zero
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
        if reduceMotion {
            progress = target
            done()
            return
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            progress = target
        } completion: {
            done()
        }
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

        /// The tile under the pointer, even before it has moved over the overview.
        private func tile(under event: NSEvent) -> String? {
            guard let view, let motion else { return nil }
            let point = view.convert(event.locationInWindow, from: nil)
            let topLeft = view.isFlipped ? point : CGPoint(x: point.x, y: view.bounds.height - point.y)
            return motion.tile(at: topLeft)
        }

        /// The focused pane in SwiftUI's top-left coordinates of the overview.
        private func sourceRect() -> CGRect {
            guard let view else { return .zero }
            guard let webView = activeWebView() else { return CGRect(origin: .zero, size: view.bounds.size) }
            let rect = view.convert(webView.bounds, from: webView)
            if view.isFlipped { return rect }
            return CGRect(x: rect.minX, y: view.bounds.height - rect.maxY, width: rect.width, height: rect.height)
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
                if let mode = pinch.mode { motion.track(value, mode: mode) }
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
            content.glassEffect(.regular.tint(palette.floating.opacity(0.55 * (1 - strength))).interactive(interactive),
                                in: shape)
        } else {
            content
                .background { shape.fill(.regularMaterial) }
                .overlay { shape.strokeBorder(palette.rule.opacity(0.75), lineWidth: 1).allowsHitTesting(false) }
        }
    }
}

/// Every tab as a large glass tile with its last snapshot. Snapshots come only
/// from pages already in the window: opening the overview never wakes a tab.
@MainActor struct TabOverview: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var motion: TabOverviewMotion
    let palette: AerPalette
    let reduceMotion: Bool
    let glassStrength: Double
    @FocusState private var focused: Bool

    static let space = "aer-tab-overview"
    static let headerHeight: CGFloat = 76
    @State private var keyboardMoved = false
    private static let tileMinimum: CGFloat = 400
    private static let spacing: CGFloat = 24
    private static let inset: CGFloat = 32

    private var tabIDs: [String] { model.topLevelPages.map(\.id) + model.openUtilityTabs.map(\.rawValue) }
    private var reveal: Double { Double(min(1, max(0, motion.progress))) }

    var body: some View {
        GeometryReader { geometry in
            let count = Self.columnCount(for: geometry.size.width)
            ZStack(alignment: .topLeading) {
                backdrop(size: geometry.size)
                    .opacity(min(1, reveal * 1.5))
                VStack(spacing: 0) {
                    header
                    grid(columns: count)
                }
                .modifier(camera(in: geometry.size))
                // Neighbours stay visible while they slide out with the zoom.
                .opacity(min(1, reveal * 1.8))
                morph(in: geometry.size)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(TabOverviewTileFrames.self) { frames in
                // While the camera moves, tiles keep their resting frames: the
                // zoom is only drawn, so the page and its tile stay together.
                let needsFocus = motion.focusID.map { motion.tileFrames[$0] == nil } ?? false
                guard !motion.isMoving || needsFocus, motion.tileFrames != frames else { return }
                motion.tileFrames = frames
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
                case .return: motion.open(model.tabOverviewSelection ?? model.selectedTabID, model: model)
                case .escape: motion.open(model.selectedTabID, model: model)
                default: return .ignored
                }
                return .handled
            }
        }
        .foregroundStyle(palette.ink)
        .allowsHitTesting(!motion.isMoving)
        .onAppear { focused = true }
        .onChange(of: tabIDs) { _, ids in
            if model.tabOverviewSelection.map({ !ids.contains($0) }) ?? true {
                model.tabOverviewSelection = model.selectedTabID
            }
            if let hovered = motion.hoveredID, !ids.contains(hovered) { motion.hoveredID = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("All tabs"))
    }

    static func columnCount(for width: CGFloat) -> Int {
        max(1, Int((width - inset * 2 + spacing) / (tileMinimum + spacing)))
    }

    // MARK: Layers

    private func backdrop(size: CGSize) -> some View {
        ZStack {
            palette.canvas
            if let image = motion.liveImage ?? model.tabSnapshot(model.selectedTabID) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .blur(radius: 56, opaque: true)
                    .opacity(0.55)
                    .accessibilityHidden(true)
            }
            palette.canvas.opacity(0.3)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 9) {
                Text(AerText.tabs)
                    .font(.system(size: 14, weight: .semibold))
                Text("\(model.selectableTabCount)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.subtle)
            }
            .padding(.horizontal, 16)
            .frame(height: 34)
            .modifier(TabOverviewGlass(shape: Capsule(), strength: glassStrength, palette: palette))
            HStack {
                Spacer()
                Button { motion.open(model.selectedTabID, model: model) } label: {
                    AerIcon(.close)
                        .frame(width: 14, height: 14)
                        .frame(width: 34, height: 34)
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
                        pageTile(page).id(page.id)
                    }
                    ForEach(model.openUtilityTabs, id: \.self) { tab in
                        utilityTile(tab).id(tab.rawValue)
                    }
                    newTabTile
                }
                .padding(.horizontal, Self.inset)
                .padding(.top, 4)
                .padding(.bottom, Self.inset)
            }
            .scrollIndicators(.hidden)
            .onAppear {
                if model.tabOverviewSelection == nil { model.tabOverviewSelection = model.selectedTabID }
                let id = model.selectedTabID
                reader.scrollTo(id, anchor: .center)
                DispatchQueue.main.async { reader.scrollTo(id, anchor: .center) }
            }
            .onChange(of: model.tabOverviewSelection) { _, id in
                // Only the keyboard scrolls; hovering a tile never moves the grid.
                guard keyboardMoved, let id, !motion.isMoving else { return }
                keyboardMoved = false
                withAnimation(AerControlMotion.panel(reduceMotion: reduceMotion)) { reader.scrollTo(id) }
            }
        }
    }

    /// Safari's camera: the whole grid zooms around the moving tile, so the
    /// tile grows until it is the page and its neighbours leave the window.
    private func camera(in size: CGSize) -> TabOverviewCamera {
        guard let id = motion.focusID, let target = motion.tileFrames[id], target.width > 1,
              size.width > 1, size.height > 1 else { return TabOverviewCamera() }
        let source = motion.sourceRect.width > 1 ? motion.sourceRect : CGRect(origin: .zero, size: size)
        let away = 1 - motion.progress
        let ratio = source.width / target.width
        return TabOverviewCamera(
            scale: 1 + (ratio - 1) * away,
            anchor: UnitPoint(x: target.midX / size.width, y: target.midY / size.height),
            offset: CGSize(width: (source.midX - target.midX) * away, height: (source.midY - target.midY) * away)
        )
    }

    /// The page itself between pane and tile: it follows the fingers, then the spring.
    @ViewBuilder private func morph(in size: CGSize) -> some View {
        if let id = motion.focusID, let target = motion.tileFrames[id] {
            let source = motion.sourceRect.width > 1 ? motion.sourceRect : CGRect(origin: .zero, size: size)
            let p = motion.progress
            let rect = CGRect(x: source.minX + (target.minX - source.minX) * p,
                              y: source.minY + (target.minY - source.minY) * p,
                              width: max(1, source.width + (target.width - source.width) * p),
                              height: max(1, source.height + (target.height - source.height) * p))
            let shape = UnevenRoundedRectangle(bottomLeadingRadius: max(0, TabOverviewTile.radius * p),
                                               bottomTrailingRadius: max(0, TabOverviewTile.radius * p),
                                               style: .continuous)
            let image = motion.image(for: id, model: model)
            TabOverviewPreview(image: image, icon: model.tabIcon(id), symbol: BrowserModel.UtilityTab(rawValue: id)?.symbol,
                               palette: palette)
                .frame(width: rect.width, height: rect.height)
                .clipShape(shape)
                // Without a picture yet, the real page underneath shows instead.
                .opacity(image == nil ? reveal : 1)
                .shadow(color: palette.shadow.opacity(reveal), radius: 22 * CGFloat(reveal), x: 0, y: 10 * CGFloat(reveal))
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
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

    private func tile(id: String, title: String, icon: NSImage?, symbol: String?, image: NSImage?, paneCount: Int) -> some View {
        TabOverviewTile(
            id: id, title: title, icon: icon, symbol: symbol, image: image, paneCount: paneCount,
            aspect: motion.sourceAspect,
            active: id == model.selectedTabID,
            selected: id == model.tabOverviewSelection,
            hidesPreview: id == motion.focusID,
            palette: palette, reduceMotion: reduceMotion, glassStrength: glassStrength,
            hover: { hovering in
                if hovering {
                    motion.hoveredID = id
                    model.tabOverviewSelection = id
                } else if motion.hoveredID == id {
                    motion.hoveredID = nil
                }
            },
            open: { motion.open(id, model: model) },
            close: {
                if motion.hoveredID == id { motion.hoveredID = nil }
                model.closeTab(id)
            }
        )
    }

    private var newTabTile: some View {
        let shape = RoundedRectangle(cornerRadius: TabOverviewTile.radius, style: .continuous)
        return Button { model.newPage() } label: {
            VStack(spacing: 0) {
                Color.clear.frame(height: TabOverviewTile.barHeight)
                Color.clear.aspectRatio(motion.sourceAspect, contentMode: .fit)
            }
            .overlay { AerIcon(.plus).frame(width: 40, height: 40).foregroundStyle(palette.subtle) }
            .background { shape.fill(palette.ink.opacity(0.06)) }
            .overlay { shape.strokeBorder(palette.rule.opacity(0.6), lineWidth: 0.5) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AerText.newPage)
        .help(AerText.newPage)
    }

    private func moveSelection(_ offset: Int) {
        let ids = tabIDs
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex { $0 == model.tabOverviewSelection } ?? ids.firstIndex(of: model.selectedTabID) ?? 0
        keyboardMoved = true
        model.tabOverviewSelection = ids[max(0, min(ids.count - 1, index + offset))]
    }

    static func title(of page: PageRecord, paneCount: Int) -> String {
        if paneCount == 1 && page.url.isEmpty { return AerText.newPage }
        let value = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (page.url.isEmpty ? AerText.newPage : page.url.displayHost) : value
    }
}

private struct TabOverviewCamera: ViewModifier {
    var scale: CGFloat = 1
    var anchor: UnitPoint = .center
    var offset: CGSize = .zero

    func body(content: Content) -> some View {
        content
            .scaleEffect(max(0.01, scale), anchor: anchor)
            .offset(offset)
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
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else if let icon {
                    Image(nsImage: icon)
                        .resizable().interpolation(.high).scaledToFit()
                        .frame(width: 40, height: 40)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 32, weight: .light))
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

@MainActor private struct TabOverviewTile: View {
    let id: String
    let title: String
    let icon: NSImage?
    let symbol: String?
    let image: NSImage?
    let paneCount: Int
    let aspect: CGFloat
    let active: Bool
    let selected: Bool
    let hidesPreview: Bool
    let palette: AerPalette
    let reduceMotion: Bool
    let glassStrength: Double
    let hover: (Bool) -> Void
    let open: () -> Void
    let close: () -> Void
    @State private var hovered = false
    @State private var closeHovered = false

    static let radius: CGFloat = 14
    static let barHeight: CGFloat = 32
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.radius, style: .continuous) }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Button(action: open) {
                TabOverviewPreview(image: image, icon: icon, symbol: symbol, palette: palette)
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
            .buttonStyle(.plain)
            .accessibilityLabel(AerL10n.format(active ? "Active tab: %@" : "Tab: %@", title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityValue(paneCount > 1 ? AerL10n.format("%d panes", paneCount) : "")
        }
        .clipShape(shape)
        .modifier(TabOverviewGlass(shape: shape, strength: glassStrength, palette: palette, interactive: true))
        .overlay {
            shape.strokeBorder(active ? palette.accent : (selected ? palette.accent.opacity(0.5) : palette.rule.opacity(0.6)),
                               lineWidth: active ? 2 : (selected ? 1.5 : 0.5))
                .allowsHitTesting(false)
        }
        .shadow(color: palette.shadow.opacity(hovered ? 0.9 : 0.5), radius: hovered ? 18 : 10, x: 0, y: hovered ? 9 : 5)
        .scaleEffect(hovered && !reduceMotion ? 1.012 : 1)
        .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
        .onHover { value in
            hovered = value
            hover(value)
        }
        .contextMenu {
            Button(AerText.closePage, action: close)
        }
    }

    /// Safari's tile bar: close on the left, the site centred.
    private var titleBar: some View {
        ZStack {
            HStack(spacing: 7) {
                Group {
                    if let icon {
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
        .frame(maxWidth: .infinity)
        .frame(height: Self.barHeight)
    }
}
