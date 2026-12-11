import AppKit
import SwiftUI

// MARK: - Motion

/// Runs the overview's transitions. While a pinch or a spring moves the
/// overview, the Core Animation stage draws it and the SwiftUI grid is hidden;
/// at rest, SwiftUI draws it. Both use `TabOverviewLayout`, so the hand-over
/// is invisible.
@MainActor final class TabOverviewMotion: ObservableObject {
    static let plusID = "aer-overview-plus"
    static let scrollAnchorID = "aer-overview-scroll-anchor"

    /// The stage draws the overview; the SwiftUI grid hides meanwhile.
    @Published private(set) var stageActive = false
    @Published var query = ""
    /// Width over height of the page's pane, shared by every picture.
    @Published private(set) var aspect: CGFloat = 16 / 10
    /// Where the grid opens; the scroll view starts there.
    @Published private(set) var restingOffset: CGFloat = 0
    /// The grid's scroll position, reported by the scroll view.
    var scrollOffset: CGFloat = 0
    var reduceMotion = false
    weak var region: NSView?
    weak var stage: TabOverviewStageView?
    var renderer = TabOverviewRenderer()

    enum Mode { case enter, exit }
    struct Session {
        let mode: Mode
        let focusID: String
        /// The camera at which the focused picture fills the pane.
        let paneCamera: TabOverviewCamera
        /// The grid point held under the fingers.
        let world: CGPoint
        var pointer: CGPoint
        /// The focused picture's centre in the grid, and where it ends in the pane.
        let center: CGPoint
        let paneCenter: CGPoint
    }

    private(set) var session: Session?
    private var settling = false
    private var generation = 0
    private var lastSample: (time: TimeInterval, value: CGFloat)?
    private var velocity: CGFloat = 0
    private var titleCache: [String: CGImage] = [:]
    private var backdropCache: (key: String, image: CGImage?)?
    private var plusCache: (key: String, image: NSImage?)?
    private var blankCache: (key: String, image: NSImage?)?
    /// Set while a grown card waits for its page to draw.
    private var revealPending = false

    var isBusy: Bool { session != nil || settling }

    func cards<Host: TabOverviewHost>(of host: Host) -> [TabCardData] {
        let all = host.overviewCards
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(needle) }
    }

    func layout(width: CGFloat, count: Int) -> TabOverviewLayout {
        TabOverviewLayout(width: width, aspect: aspect, count: count + 1)
    }

    /// The card under a point of the overview, the "+" included.
    func card<Host: TabOverviewHost>(at point: CGPoint, host: Host) -> String? {
        guard let size = region?.bounds.size, point.y > TabOverviewLayout.searchRowHeight else { return nil }
        let list = cards(of: host)
        let grid = layout(width: size.width, count: list.count)
        let content = CGPoint(x: point.x, y: point.y + scrollOffset)
        for index in 0...list.count where grid.cardFrame(index).contains(content) {
            return index == list.count ? Self.plusID : list[index].id
        }
        return nil
    }

    // MARK: Pinch in

    /// The page starts to shrink around `pointer`, in the overview's coordinates.
    func beginEnter<Host: TabOverviewHost>(host: Host, pointer: CGPoint) {
        guard !isBusy, let region, let stage, host.overviewAvailable else { return }
        if reduceMotion { host.overviewPresent(); return }
        generation += 1
        query = ""
        let size = region.bounds.size
        let pane = paneRect(host)
        aspect = Self.aspect(of: pane)
        let list = host.overviewCards
        let grid = layout(width: size.width, count: list.count)
        let index = list.firstIndex { $0.id == host.overviewActiveID } ?? 0
        let offset = grid.scrollOffset(centering: index, viewport: size.height)
        restingOffset = offset
        scrollOffset = offset
        let focusID = list.indices.contains(index) ? list[index].id : Self.plusID
        let picture = grid.pictureFrame(index).offsetBy(dx: 0, dy: -offset)
        let paneCamera = TabOverviewCamera.mapping(picture, onto: pane)
        let center = CGPoint(x: picture.midX, y: picture.midY)
        session = Session(mode: .enter, focusID: focusID, paneCamera: paneCamera,
                          world: paneCamera.invert(pointer), pointer: pointer,
                          center: center, paneCenter: paneCamera.apply(center))
        startSamples()
        host.overviewPresent()
        // The focused card starts with the page's last picture (a start page:
        // its own artwork), so the page shrinks from the first frame. Only a
        // tab never drawn before has none; then the live page shows through
        // until a fresh picture is ready.
        let focusCard = list.indices.contains(index) ? list[index] : nil
        let focusPicture = focusCard.flatMap { self.picture(for: $0, size: pane.size) }
        stage.load(stageCards(list, grid: grid, offset: offset, size: size), backdrop: backdrop(size: size),
                   focusID: focusID, focusPending: focusPicture == nil)
        if let focusPicture { stage.setPicture(focusPicture, for: focusID) }
        stage.apply(camera: paneCamera, reveal: 0)
        stageActive = true
        guard focusCard?.isBlank != true else { return }
        let token = generation
        host.overviewLivePicture { [weak self, weak stage] image in
            guard let self, token == self.generation else { return }
            stage?.setPicture(image, for: focusID)
        }
    }

    // MARK: Pinch out

    /// The card under `pointer` starts to grow; the "+" grows into a new tab.
    func beginExit<Host: TabOverviewHost>(host: Host, cardID: String, pointer: CGPoint) {
        guard !isBusy, let region, let stage else { return }
        if reduceMotion { finishOpen(host: host, id: cardID); return }
        generation += 1
        let size = region.bounds.size
        let list = cards(of: host)
        let grid = layout(width: size.width, count: list.count)
        let index = cardID == Self.plusID ? list.count : (list.firstIndex { $0.id == cardID } ?? 0)
        let target = cardID == Self.plusID
            ? grid.cardFrame(index).offsetBy(dx: 0, dy: -scrollOffset)
            : grid.pictureFrame(index).offsetBy(dx: 0, dy: -scrollOffset)
        // A new tab's start page spans the whole window.
        let pane = cardID == Self.plusID ? CGRect(origin: .zero, size: size) : paneRect(host)
        let paneCamera = TabOverviewCamera.mapping(target, onto: pane)
        let center = CGPoint(x: target.midX, y: target.midY)
        session = Session(mode: .exit, focusID: cardID, paneCamera: paneCamera, world: pointer, pointer: pointer,
                          center: center, paneCenter: paneCamera.apply(center))
        startSamples()
        stage.load(stageCards(list, grid: grid, offset: scrollOffset, size: size), backdrop: backdrop(size: size),
                   focusID: cardID, focusPending: false, holdsBackdrop: true)
        // The "+" grows into a start page, so it wears one.
        if cardID == Self.plusID { stage.setPicture(blankPicture(size: pane.size), for: cardID) }
        stage.apply(camera: .identity, reveal: 1)
        stageActive = true
    }

    // MARK: Following the fingers

    /// `progress`: 0 where the gesture began, 1 where it completes; a pinch in
    /// may pass 1 a little, and the grid then shrinks further.
    func track(_ progress: CGFloat, time: TimeInterval) {
        guard let session, !settling, let stage else { return }
        stage.apply(camera: Self.camera(for: session, progress: progress),
                    reveal: session.mode == .enter ? progress : 1 - progress)
        if let last = lastSample, time > last.time {
            let instant = (progress - last.value) / CGFloat(time - last.time)
            velocity = velocity * 0.3 + instant * 0.7
        }
        lastSample = (time, progress)
    }

    func finish<Host: TabOverviewHost>(commit: Bool, host: Host) {
        guard let session, let stage else { return }
        let done = commit ? 1 - min(1, lastSample?.value ?? 0) : -(lastSample?.value ?? 0)
        let speed = abs(done) > 0.001 ? velocity / max(0.001, abs(done)) * (commit ? 1 : -1) : 0
        switch (session.mode, commit) {
        case (.enter, true):
            settle(stage, to: .identity, reveal: 1, velocity: speed) { [weak self] in self?.rest() }
        case (.enter, false):
            settle(stage, to: session.paneCamera, reveal: 0, velocity: speed) { [weak self] in
                host.overviewDismiss()
                self?.rest()
            }
        case (.exit, true):
            // Select the tab now, beneath the opaque stage: by the time the
            // card fills the pane its page has had the whole spring to draw,
            // and the old page can never show through.
            activate(host: host, id: session.focusID)
            settle(stage, to: session.paneCamera, reveal: 0, velocity: speed) { [weak self] in
                self?.reveal(host: host)
            }
        case (.exit, false):
            settle(stage, to: .identity, reveal: 1, velocity: speed) { [weak self] in self?.rest() }
        }
    }

    // MARK: Clicks and keys

    /// A click, Return or Escape: the same motion as a completed pinch out.
    func open<Host: TabOverviewHost>(_ id: String, host: Host) {
        guard !isBusy, let region else { return }
        let point = center(of: id, host: host, size: region.bounds.size)
        beginExit(host: host, cardID: id, pointer: point)
        if session != nil { finish(commit: true, host: host) }
    }

    /// "+" or Command-T: the blank card takes the "+" cell, the "+" moves on,
    /// then the new card grows into its tab.
    func addTab<Host: TabOverviewHost>(host: Host) {
        guard !isBusy else { return }
        host.overviewNewTab()
        openAfterInsert(host: host)
    }

    /// A tab was added while the overview shows: let the grid settle first.
    func openAfterInsert<Host: TabOverviewHost>(host: Host) {
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : 0.36)) { [weak self] in
            guard let self, token == self.generation, host.overviewPresented else { return }
            self.open(host.overviewActiveID, host: host)
        }
    }

    /// Shift-Command-\: in from the pane's centre, or out to the active tab.
    func toggle<Host: TabOverviewHost>(host: Host) {
        guard !isBusy, region != nil else { return }
        if host.overviewPresented {
            open(host.overviewActiveID, host: host)
        } else {
            let pane = paneRect(host)
            beginEnter(host: host, pointer: CGPoint(x: pane.midX, y: pane.midY))
            lastSample = (0, 0)
            if session != nil { finish(commit: true, host: host) }
        }
    }

    /// The overview went away without this motion (another window action).
    func abandon() {
        generation += 1
        revealPending = false
        session = nil
        settling = false
        stage?.clear()
        stageActive = false
        query = ""
    }

    // MARK: Private

    /// The camera at `progress`. Early on the grid scales around the fingers;
    /// towards the end it follows the exact path to its resting place, so the
    /// release continues the same motion instead of swerving to the pane.
    static func camera(for session: Session, progress: CGFloat) -> TabOverviewCamera {
        let start = session.paneCamera.scale
        // Geometric, so equal finger movement gives equal visual change.
        let scale = pow(start, session.mode == .enter ? 1 - progress : progress)
        let fraction = min(1, max(0, progress))
        let pinned = CGPoint(x: session.pointer.x + (session.center.x - session.world.x) * scale,
                             y: session.pointer.y + (session.center.y - session.world.y) * scale)
        let from = session.mode == .enter ? session.paneCenter : session.center
        let to = session.mode == .enter ? session.center : session.paneCenter
        let path = CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)
        let weight = fraction * fraction * (3 - 2 * fraction)
        let screen = CGPoint(x: pinned.x + (path.x - pinned.x) * weight, y: pinned.y + (path.y - pinned.y) * weight)
        return TabOverviewCamera(scale: scale, translation: CGPoint(x: screen.x - session.center.x * scale,
                                                                    y: screen.y - session.center.y * scale))
    }

    private func backdrop(size: CGSize) -> CGImage? {
        let key = "\(Int(size.width))x\(Int(size.height))|\(renderer.dark)|\(renderer.scale)"
        if let cached = backdropCache, cached.key == key { return cached.image }
        let image = renderer.backdrop(size: size)
        backdropCache = (key, image)
        return image
    }

    private func plusPicture(size: CGSize) -> NSImage? {
        let key = "\(Int(size.width))x\(Int(size.height))|\(renderer.dark)|\(renderer.scale)"
        if let cached = plusCache, cached.key == key { return cached.image }
        let image = renderer.plus(size: size).map { NSImage(cgImage: $0, size: size) }
        plusCache = (key, image)
        return image
    }

    /// A start page's picture: its background artwork, as the window shows it.
    private func blankPicture(size: CGSize) -> NSImage? {
        let key = "\(Int(size.width))x\(Int(size.height))|\(renderer.dark)|\(renderer.scale)|\(renderer.blankKey)"
        if let cached = blankCache, cached.key == key { return cached.image }
        let image = renderer.blank(size: size).map { NSImage(cgImage: $0, size: size) }
        blankCache = (key, image)
        return image
    }

    /// What a card shows, at `size`: a start page its artwork, a page its last picture.
    private func picture(for card: TabCardData, size: CGSize) -> NSImage? {
        card.isBlank ? blankPicture(size: size) : card.snapshot
    }

    private func finishOpen<Host: TabOverviewHost>(host: Host, id: String) {
        activate(host: host, id: id)
        reveal(host: host)
    }

    private func activate<Host: TabOverviewHost>(host: Host, id: String) {
        if id == Self.plusID { host.overviewNewTab() } else { host.overviewOpen(id) }
        host.overviewWillReveal()
    }

    /// The card fills the pane: step aside once the page beneath has drawn,
    /// or after a short limit should WebKit be slow (a page still loading).
    private func reveal<Host: TabOverviewHost>(host: Host) {
        settling = true
        revealPending = true
        let token = generation
        let step = { [weak self] in
            guard let self, self.revealPending, token == self.generation else { return }
            self.revealPending = false
            host.overviewDismiss()
            self.rest()
        }
        host.overviewWhenDrawn(step)
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.05 : 0.5), execute: step)
    }

    private func rest() {
        revealPending = false
        session = nil
        settling = false
        stageActive = false
        stage?.clear()
        lastSample = nil
        velocity = 0
    }

    private func settle(_ stage: TabOverviewStageView, to camera: TabOverviewCamera, reveal: CGFloat, velocity: CGFloat,
                        completion: @escaping () -> Void) {
        settling = true
        let token = generation
        stage.settle(to: camera, reveal: reveal, velocity: velocity, reduceMotion: reduceMotion) { [weak self] in
            guard let self, token == self.generation else { return }
            completion()
        }
    }

    private func startSamples() {
        lastSample = nil
        velocity = 0
    }

    private func paneRect<Host: TabOverviewHost>(_ host: Host) -> CGRect {
        guard let region else { return .zero }
        let whole = CGRect(origin: .zero, size: region.bounds.size)
        guard let pane = host.overviewPaneView(), pane.window === region.window else { return whole }
        let rect = region.convert(pane.bounds, from: pane)
        let top = region.isFlipped ? rect : CGRect(x: rect.minX, y: region.bounds.height - rect.maxY,
                                                   width: rect.width, height: rect.height)
        return top.width > 1 && top.height > 1 ? top : whole
    }

    private static func aspect(of rect: CGRect) -> CGFloat {
        rect.width > 1 && rect.height > 1 ? rect.width / rect.height : 16 / 10
    }

    private func center<Host: TabOverviewHost>(of id: String, host: Host, size: CGSize) -> CGPoint {
        let list = cards(of: host)
        let grid = layout(width: size.width, count: list.count)
        let index = id == Self.plusID ? list.count : (list.firstIndex { $0.id == id } ?? 0)
        let frame = grid.pictureFrame(index).offsetBy(dx: 0, dy: -scrollOffset)
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    /// Cards that can be seen at rest, with a row of margin for the pinch.
    private func stageCards(_ list: [TabCardData], grid: TabOverviewLayout, offset: CGFloat,
                            size: CGSize) -> [TabOverviewStageView.Card] {
        let visible = CGRect(x: 0, y: -grid.cardHeight, width: size.width, height: size.height + 2 * grid.cardHeight)
        var result: [TabOverviewStageView.Card] = []
        for (index, card) in list.enumerated() {
            let frame = grid.cardFrame(index).offsetBy(dx: 0, dy: -offset)
            guard frame.intersects(visible) else { continue }
            let pictureSize = CGSize(width: grid.cardWidth, height: grid.pictureHeight)
            result.append(.init(id: card.id, frame: frame, title: title(for: card, width: grid.cardWidth),
                                picture: picture(for: card, size: pictureSize), pictureColor: renderer.blankColor,
                                isPlus: false))
        }
        let plus = grid.cardFrame(list.count).offsetBy(dx: 0, dy: -offset)
        if plus.intersects(visible) {
            result.append(.init(id: Self.plusID, frame: plus, title: nil,
                                picture: plusPicture(size: plus.size),
                                pictureColor: CGColor.clear, isPlus: true))
        }
        return result
    }

    private func title(for card: TabCardData, width: CGFloat) -> CGImage? {
        let key = "\(card.id)|\(card.title)|\(Int(width))|\(renderer.dark)|\(card.favicon.map { ObjectIdentifier($0).hashValue } ?? 0)"
        if let cached = titleCache[key] { return cached }
        if titleCache.count > 120 { titleCache.removeAll() }
        let image = renderer.title(card, width: width)
        titleCache[key] = image
        return image
    }
}

/// Draws the stage's pictures with the very views the resting grid uses.
@MainActor struct TabOverviewRenderer {
    var dark = true
    var scale: CGFloat = 2
    /// The start page's background, drawn into blank cards; nil draws them flat.
    var blankArtwork: AnyView?
    /// Changes whenever the artwork does, for the picture caches.
    var blankKey = ""

    var blankColor: CGColor { NSColor(TabOverviewStyle.blank(dark: dark)).cgColor }

    func title(_ card: TabCardData, width: CGFloat) -> CGImage? {
        render(TabCardTitleBar(card: card, dark: dark, close: nil)
            .frame(width: width, height: TabOverviewLayout.titleHeight))
    }

    func plus(size: CGSize) -> CGImage? {
        render(TabPlusTile(dark: dark, glass: false).frame(width: size.width, height: size.height))
    }

    func backdrop(size: CGSize) -> CGImage? {
        render(TabOverviewBackground(dark: dark).frame(width: size.width, height: size.height))
    }

    func blank(size: CGSize) -> CGImage? {
        guard let blankArtwork else { return nil }
        return render(blankArtwork.frame(width: size.width, height: size.height))
    }

    private func render<V: View>(_ view: V) -> CGImage? {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = scale
        return renderer.cgImage
    }
}

// MARK: - Window bridge

/// The overview's region below the toolbar. It hosts the stage and watches
/// the window's trackpad pinches; it never takes a click itself.
@MainActor final class TabOverviewRegionView: NSView {
    let stage = TabOverviewStageView(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stage.autoresizingMask = [.width, .height]
        stage.frame = bounds
        addSubview(stage)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct TabOverviewBridge<Host: TabOverviewHost>: NSViewRepresentable {
    let host: Host
    let motion: TabOverviewMotion
    let renderer: TabOverviewRenderer
    let reduceMotion: Bool

    func makeCoordinator() -> Coordinator { Coordinator(host: host, motion: motion) }

    func makeNSView(context: Context) -> TabOverviewRegionView {
        let view = TabOverviewRegionView(frame: .zero)
        context.coordinator.region = view
        context.coordinator.start()
        update(view)
        return view
    }

    func updateNSView(_ view: TabOverviewRegionView, context: Context) {
        context.coordinator.host = host
        context.coordinator.motion = motion
        context.coordinator.region = view
        update(view)
    }

    private func update(_ view: TabOverviewRegionView) {
        motion.region = view
        motion.stage = view.stage
        var renderer = self.renderer
        renderer.scale = view.window?.backingScaleFactor ?? 2
        motion.renderer = renderer
        motion.reduceMotion = reduceMotion
    }

    static func dismantleNSView(_ view: TabOverviewRegionView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor final class Coordinator {
        weak var host: Host?
        weak var motion: TabOverviewMotion?
        weak var region: TabOverviewRegionView?
        private var monitor: Any?
        private var pinch = TabOverviewPinch()

        init(host: Host, motion: TabOverviewMotion) {
            self.host = host
            self.motion = motion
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

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let host, let motion, let region, let window = region.window, event.window === window,
                  window.attachedSheet == nil, host.overviewAvailable || host.overviewPresented else {
                if pinch.mode != nil, let host, let motion { motion.finish(commit: false, host: host) }
                pinch.reset()
                return event
            }
            let pointer = region.convert(event.locationInWindow, from: nil)
            // A spring already running finishes before the next gesture.
            if motion.isBusy && pinch.mode == nil {
                pinch.reset()
                return host.overviewPresented ? nil : event
            }
            // A pinch on the toolbar above the overview stays the toolbar's.
            if pointer.y < 0 && pinch.mode == nil { return event }
            let cardID = host.overviewPresented && pinch.mode == nil ? motion.card(at: pointer, host: host) : nil
            switch pinch.action(magnification: event.magnification, phase: event.phase,
                                overviewShown: host.overviewPresented, overTile: cardID != nil) {
            case .passThrough:
                return event
            case .consume:
                return nil
            case .begin(.enter):
                motion.beginEnter(host: host, pointer: pointer)
                return nil
            case .begin(.exit):
                if let cardID { motion.beginExit(host: host, cardID: cardID, pointer: pointer) } else { pinch.reset() }
                return nil
            case .update(let value):
                motion.track(value, time: event.timestamp)
                return nil
            case .finish(_, let commit):
                motion.finish(commit: commit, host: host)
                return nil
            }
        }
    }
}

// MARK: - Views

enum TabOverviewStyle {
    static func chrome(dark: Bool) -> Color { dark ? Color(white: 0.215) : Color(white: 0.955) }
    static func blank(dark: Bool) -> Color { dark ? Color(white: 0.165) : Color(white: 0.985) }
    static func ink(dark: Bool) -> Color { dark ? Color(white: 0.93) : Color(white: 0.12) }
    static func subtle(dark: Bool) -> Color { dark ? Color(white: 0.62) : Color(white: 0.45) }
}

/// Dark graphite with a large soft light left of centre, as in Safari.
struct TabOverviewBackground: View {
    let dark: Bool

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                (dark ? Color(white: 0.155) : Color(white: 0.9))
                RadialGradient(colors: [Color.white.opacity(dark ? 0.13 : 0.55), .clear],
                               center: UnitPoint(x: 0.4, y: 0.42), startRadius: 0,
                               endRadius: max(size.width, size.height) * 0.62)
                LinearGradient(colors: [.clear, Color.black.opacity(dark ? 0.22 : 0.06)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
    }
}

/// Close on the left, the site's icon and title centred and truncated.
struct TabCardTitleBar: View {
    let card: TabCardData
    let dark: Bool
    /// nil draws the close mark only, for the stage's pictures.
    let close: (() -> Void)?
    @State private var closeHovered = false

    var body: some View {
        ZStack {
            TabOverviewStyle.chrome(dark: dark)
            HStack(spacing: 6) {
                icon.frame(width: 16, height: 16)
                Text(card.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TabOverviewStyle.ink(dark: dark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 40)
            HStack(spacing: 0) {
                closeMark
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
        }
        .frame(height: TabOverviewLayout.titleHeight)
    }

    @ViewBuilder private var icon: some View {
        if let favicon = card.favicon {
            Image(nsImage: favicon).resizable().interpolation(.high).scaledToFit()
        } else if let symbol = card.symbol {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(TabOverviewStyle.subtle(dark: dark))
        } else if card.isBlank {
            Image(systemName: "star").font(.system(size: 12, weight: .medium))
                .foregroundStyle(TabOverviewStyle.subtle(dark: dark))
        } else {
            Image(systemName: "globe").font(.system(size: 12)).foregroundStyle(TabOverviewStyle.subtle(dark: dark))
        }
    }

    @ViewBuilder private var closeMark: some View {
        let mark = Image(systemName: "xmark")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(TabOverviewStyle.subtle(dark: dark))
            .frame(width: 16, height: 16)
        if let close {
            Button(action: close) {
                mark
                    .foregroundStyle(closeHovered ? TabOverviewStyle.ink(dark: dark) : TabOverviewStyle.subtle(dark: dark))
                    .background(Circle().fill(Color.primary.opacity(closeHovered ? 0.14 : 0)).frame(width: 20, height: 20))
                    .contentShape(Rectangle().inset(by: -4))
            }
            .buttonStyle(.plain)
            .onHover { closeHovered = $0 }
            .accessibilityLabel(AerL10n.format("Close tab: %@", card.title))
            .help(AerText.closePage)
        } else {
            mark
        }
    }
}

/// The last cell: a light translucent pane with a thin "+".
struct TabPlusTile: View {
    let dark: Bool
    /// Glass at rest; a flat copy for the stage's pictures.
    let glass: Bool
    var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TabOverviewLayout.cornerRadius, style: .continuous)
        ZStack {
            if glass {
                shape.fill(Color.white.opacity(dark ? (hovered ? 0.1 : 0.06) : (hovered ? 0.5 : 0.36)))
                    .glassMaterial(shape, prominence: .subtle)
            } else {
                shape.fill(Color.white.opacity(dark ? 0.07 : 0.42))
            }
            Image(systemName: "plus")
                .font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(Color.primary.opacity(dark ? 0.62 : 0.5))
        }
    }
}

private struct TabOverviewScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// The resting overview: the grid, "Search Tabs" and the keyboard.
struct TabOverview<Host: TabOverviewHost & ObservableObject>: View {
    @ObservedObject var host: Host
    @ObservedObject var motion: TabOverviewMotion
    let dark: Bool
    let reduceMotion: Bool
    var blankArtwork: AnyView?
    @FocusState private var searchFocused: Bool
    @FocusState private var gridFocused: Bool

    private static var space: String { "aer-tab-overview" }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let list = motion.cards(of: host)
            let grid = motion.layout(width: size.width, count: list.count)
            ZStack(alignment: .topLeading) {
                TabOverviewBackground(dark: dark)
                ScrollViewReader { reader in
                    ScrollView(.vertical) {
                        ZStack(alignment: .topLeading) {
                            Color.clear.frame(width: size.width, height: max(grid.contentHeight, size.height))
                            Color.clear
                                .frame(width: 1, height: 1)
                                .position(x: 0.5, y: motion.restingOffset + 0.5)
                                .id(TabOverviewMotion.scrollAnchorID)
                            ForEach(Array(list.enumerated()), id: \.element.id) { index, card in
                                let frame = grid.cardFrame(index)
                                TabOverviewCard(card: card, dark: dark, reduceMotion: reduceMotion,
                                                blankArtwork: blankArtwork,
                                                open: { motion.open(card.id, host: host) },
                                                close: { host.overviewClose(card.id) })
                                    .frame(width: frame.width, height: frame.height)
                                    .position(x: frame.midX, y: frame.midY)
                                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.scale(scale: 0.85).combined(with: .opacity))
                                    .animation(cellMotion(index), value: frame)
                            }
                            let plus = grid.cardFrame(list.count)
                            TabOverviewPlusButton(dark: dark) { motion.addTab(host: host) }
                                .frame(width: plus.width, height: plus.height)
                                .position(x: plus.midX, y: plus.midY)
                                .animation(cellMotion(list.count), value: plus)
                        }
                        .frame(width: size.width, height: max(grid.contentHeight, size.height), alignment: .topLeading)
                        .animation(cellMotion(0), value: list.map(\.id))
                        .background {
                            GeometryReader { content in
                                Color.clear.preference(key: TabOverviewScrollOffsetKey.self,
                                                       value: -content.frame(in: .named(Self.space)).minY)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .onAppear {
                        reader.scrollTo(TabOverviewMotion.scrollAnchorID, anchor: .top)
                        // Once more after the first layout, so the grid sits where the stage left it.
                        DispatchQueue.main.async { reader.scrollTo(TabOverviewMotion.scrollAnchorID, anchor: .top) }
                        gridFocused = true
                    }
                    .onChange(of: motion.restingOffset) { _, _ in
                        reader.scrollTo(TabOverviewMotion.scrollAnchorID, anchor: .top)
                    }
                }
                searchField(grid: grid, width: size.width)
            }
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(TabOverviewScrollOffsetKey.self) { motion.scrollOffset = $0 }
        }
        .opacity(motion.stageActive ? 0 : 1)
        .allowsHitTesting(!motion.stageActive)
        .focusable()
        .focusEffectDisabled()
        .focused($gridFocused)
        .onKeyPress(.escape) {
            motion.open(host.overviewActiveID, host: host)
            return .handled
        }
        .onKeyPress(.return) {
            if let first = motion.cards(of: host).first, !motion.query.isEmpty { motion.open(first.id, host: host) }
            else { motion.open(host.overviewActiveID, host: host) }
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("All tabs"))
    }

    /// Cells follow their new place with a short stagger.
    private func cellMotion(_ index: Int) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.88).delay(Double(min(index, 16)) * 0.012)
    }

    private func searchField(grid: TabOverviewLayout, width: CGFloat) -> some View {
        let fieldWidth: CGFloat = 28 * TabOverviewLayout.unit
        let trailing = grid.leading
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TabOverviewStyle.subtle(dark: dark))
            TextField(AerL10n.string("Search Tabs"), text: $motion.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)
                .onSubmit {
                    if let first = motion.cards(of: host).first { motion.open(first.id, host: host) }
                }
                .onExitCommand {
                    if motion.query.isEmpty { motion.open(host.overviewActiveID, host: host) }
                    else { motion.query = "" }
                }
        }
        .padding(.horizontal, 12)
        .frame(width: fieldWidth, height: 4 * TabOverviewLayout.unit)
        .glassMaterial(Capsule())
        .padding(.top, 2 * TabOverviewLayout.unit)
        .padding(.leading, width - trailing - fieldWidth)
        .accessibilityLabel(AerL10n.string("Search Tabs"))
    }
}

private struct TabOverviewCard: View {
    let card: TabCardData
    let dark: Bool
    let reduceMotion: Bool
    let blankArtwork: AnyView?
    let open: () -> Void
    let close: () -> Void
    @State private var hovered = false

    var body: some View {
        VStack(spacing: 0) {
            TabCardTitleBar(card: card, dark: dark, close: close)
            Button(action: open) {
                picture.contentShape(Rectangle())
            }
            .buttonStyle(TabOverviewPressStyle(reduceMotion: reduceMotion))
            .accessibilityLabel(AerL10n.format("Tab: %@", card.title))
        }
        .clipShape(RoundedRectangle(cornerRadius: TabOverviewLayout.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: TabOverviewLayout.cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(dark ? (hovered ? 0.22 : 0.08) : 0), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(dark ? 0.35 : 0.14), radius: 10, x: 0, y: 4)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .smooth(duration: 0.15), value: hovered)
        .contextMenu { Button(AerText.closePage, action: close) }
    }

    @ViewBuilder private var picture: some View {
        ZStack {
            TabOverviewStyle.blank(dark: dark)
            if card.isBlank, let blankArtwork {
                // A start page looks like itself, not like an empty rectangle.
                blankArtwork
            } else if let snapshot = card.snapshot, !card.isBlank {
                Image(nsImage: snapshot)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
            } else if let symbol = card.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(TabOverviewStyle.subtle(dark: dark))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

private struct TabOverviewPlusButton: View {
    let dark: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            TabPlusTile(dark: dark, glass: true, hovered: hovered)
                .contentShape(RoundedRectangle(cornerRadius: TabOverviewLayout.cornerRadius, style: .continuous))
        }
        .buttonStyle(TabOverviewPressStyle(reduceMotion: false))
        .onHover { hovered = $0 }
        .accessibilityLabel(AerText.newPage)
        .help(AerText.newPage)
    }
}

private struct TabOverviewPressStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

/// Everything the browser window places below its toolbar.
struct TabOverviewLayer<Host: TabOverviewHost & ObservableObject>: View {
    @ObservedObject var host: Host
    @ObservedObject var motion: TabOverviewMotion
    let reduceMotion: Bool
    /// The start page's background, for blank cards.
    var blankArtwork: AnyView? = nil
    /// Changes whenever `blankArtwork` does.
    var blankKey = ""
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            TabOverviewBridge(host: host, motion: motion,
                              renderer: TabOverviewRenderer(dark: dark, blankArtwork: blankArtwork, blankKey: blankKey),
                              reduceMotion: reduceMotion)
                .allowsHitTesting(false)
            if host.overviewPresented {
                TabOverview(host: host, motion: motion, dark: dark, reduceMotion: reduceMotion,
                            blankArtwork: blankArtwork)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.identity)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : nil, value: host.overviewPresented)
        .onChange(of: host.overviewPresented) { _, shown in
            if !shown, motion.stageActive || motion.isBusy { motion.abandon() }
            if !shown { motion.query = "" }
        }
    }
}
