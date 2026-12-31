import AppKit
import SwiftUI

/// Hovering never requests a WebView, a preview or work from page JavaScript.
/// Native process memory is sampled separately only while the card is visible.
@MainActor final class TabHoverState: ObservableObject {
    @Published private(set) var pageID: String?
    @Published private(set) var anchor: CGRect?
    private var frames: [String: CGRect] = [:]
    private var viewports: [Bool: CGRect] = [:]
    private var rowBounds = CGRect.zero
    private var pages: [PageRecord] = []
    private var candidateID: String?
    private var pointer: CGPoint?
    private var dwell: Task<Void, Never>?
    private var windowActive = false
    private var suppressed = false
    var coveredArea = CGRect.null {
        didSet { if let pointer, coveredArea.contains(pointer) { cancel() } }
    }

    func setLayout(frames: [String: CGRect], bounds: CGRect, pages: [PageRecord]) {
        self.frames = frames
        rowBounds = bounds
        self.pages = pages
        revalidate()
    }

    func setViewports(_ viewports: [Bool: CGRect]) {
        self.viewports = viewports
        revalidate()
    }

    func setWindowActive(_ active: Bool) {
        windowActive = active
        if !active { cancel() }
    }

    func setSuppressed(_ suppressed: Bool) {
        self.suppressed = suppressed
        if suppressed { cancel() }
    }

    func move(to point: CGPoint) {
        guard windowActive, !suppressed, point.x.isFinite, point.y.isFinite,
              let id = source(at: point) else { cancel(); return }
        if candidateID != id { cancel() }
        pointer = point
        guard candidateID != id else { return }
        candidateID = id
        dwell = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) }
            catch { return }
            guard let self, !Task.isCancelled, self.windowActive, !self.suppressed,
                  self.candidateID == id, let pointer = self.pointer,
                  self.source(at: pointer) == id, let frame = self.visibleFrame(for: id) else { return }
            self.anchor = frame
            self.pageID = id
            self.dwell = nil
        }
    }

    func cancel() {
        dwell?.cancel()
        dwell = nil
        candidateID = nil
        pointer = nil
        if pageID != nil { pageID = nil }
        if anchor != nil { anchor = nil }
    }

    private func visibleFrame(for id: String) -> CGRect? {
        guard let page = pages.first(where: { $0.id == id }) else { return nil }
        return visibleFrame(for: page)
    }

    private func visibleFrame(for page: PageRecord) -> CGRect? {
        guard let frame = frames[page.id],
              frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
              let viewport = viewports[page.pinned] else { return nil }
        let visible = frame.intersection(viewport).intersection(rowBounds)
        return visible.isNull || visible.isEmpty ? nil : visible
    }

    private func source(at point: CGPoint) -> String? {
        guard rowBounds.contains(point), !coveredArea.contains(point) else { return nil }
        return pages.first { visibleFrame(for: $0)?.contains(point) == true }?.id
    }

    private func revalidate() {
        guard let candidateID, let pointer else { return }
        guard source(at: pointer) == candidateID, let visible = visibleFrame(for: candidateID) else {
            cancel()
            return
        }
        if pageID == candidateID, anchor != visible { anchor = visible }
    }

    deinit { dwell?.cancel() }
}

enum TabHoverLayout {
    static func cardFrame(anchor: CGRect, canvas: CGSize, showsMemory: Bool = false) -> CGRect {
        let width = min(258, max(0, canvas.width - 24))
        // Reserve room for a wrapped title and the optional focused-pane caption.
        let height: CGFloat = showsMemory ? 116 : 96
        let left = min(max(12, anchor.minX), max(12, canvas.width - width - 12))
        let top = min(anchor.maxY + 7, max(0, canvas.height - height - 12))
        return CGRect(x: left, y: top, width: width, height: height)
    }
}

struct TabHoverInfo {
    let page: PageRecord
    let state: TabResourceState
    var isVisible = false
    var memory: TabMemorySample? = nil
    var paneCount = 1
    var focusedPage: PageRecord? = nil

    var title: String {
        if paneCount == 1 && page.url.isEmpty { return AerText.newPage }
        let title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? (page.url.isEmpty ? AerText.newPage : domain) : title
    }

    var domain: String {
        let page = focusedPage ?? page
        guard !page.url.isEmpty else { return AerText.blankPage }
        guard let url = URL(string: page.url) else { return AerText.blankPage }
        if url.isFileURL { return AerL10n.string("Local file") }
        if let host = url.host, !host.isEmpty { return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
        return url.scheme == "about" ? AerText.blankPage : (url.scheme ?? AerText.blankPage)
    }

    var status: String {
        switch state {
        case .empty: return AerText.newPage
        case .loaded: return AerL10n.string(isVisible ? "Active" : "Background")
        case .unloaded: return AerL10n.string("Not loaded")
        case .sleeping: return AerL10n.string("Unloaded")
        }
    }

    var detail: String {
        state == .unloaded || state == .sleeping ? AerL10n.string("Loads when selected") : ""
    }

    var memoryText: String? {
        guard state == .loaded, let memory, memory.processID > 0, memory.bytes > 0 else { return nil }
        let value = Double(memory.bytes)
        if value >= 1_000_000_000 {
            let locale = Locale(identifier: AerL10n.language == "ru" ? "ru_RU" : "en_US_POSIX")
            return "≈ " + String(format: "%.1f", locale: locale, value / 1_000_000_000) + " " + AerL10n.string("GB")
        }
        return "≈ \(Int(max(1, (value / 1_000_000).rounded()))) " + AerL10n.string("MB")
    }

    var sharedMemoryLabel: String? { memoryText != nil && memory?.isShared == true ? AerL10n.string("Shared") : nil }
    var memoryLabel: String? { paneCount > 1 && memoryText != nil ? AerL10n.string("Focused pane memory") : nil }
    var accessibilityValue: String {
        [paneCount > 1 ? AerL10n.format("%d panes", paneCount) : nil,
         domain, status, memoryLabel, memoryText, sharedMemoryLabel].compactMap { $0 }.joined(separator: ". ")
    }

}

/// One cancellable observer belongs to the visible card, not to each tab.
/// Only value samples survive a refresh; neither a WebView nor a model is owned.
@MainActor final class TabMemoryMonitor: ObservableObject {
    @Published private(set) var pageID: String?
    @Published private(set) var sample: TabMemorySample?
    private weak var model: BrowserModel?
    private var task: Task<Void, Never>?

    func watch(_ id: String?, in model: BrowserModel) {
        if id == pageID, self.model === model, task != nil { _ = refresh(); return }
        stop()
        guard let id, model.pageResourceState(id) == .loaded else { return }
        self.model = model
        pageID = id
        guard refresh() else { stop(); return }
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard !Task.isCancelled else { return }
                guard self?.refresh() == true else { self?.stop(); return }
            }
        }
    }

    private func refresh() -> Bool {
        guard let pageID, let model, model.pageResourceState(pageID) == .loaded else {
            if sample != nil { sample = nil }
            return false
        }
        let next = model.pageMemorySample(pageID)
        if next != sample { sample = next }
        return true
    }

    func stop() {
        task?.cancel()
        task = nil
        model = nil
        pageID = nil
        if sample != nil { sample = nil }
    }

    deinit { task?.cancel() }
}

/// One small passive root layer escapes the tab ScrollViews' clipping without
/// introducing a separate panel or changing native focus and keyboard routing.
@MainActor struct TabHoverLayer: View {
    @ObservedObject var state: TabHoverState
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var memory = TabMemoryMonitor()

    private var glass: AerGlass {
        let appearance = model.preferences.appearance
        return AerGlass(strength: reduceTransparency ? 0 : Double(appearance.glassStrength) / 100,
                        frosted: appearance.frostedGlass)
    }

    private var focusedPageID: String? { state.pageID.map { model.tabFocusedPageID($0) } }

    var body: some View {
        GeometryReader { geometry in
            if let id = state.pageID, let anchor = state.anchor,
               let page = model.topLevelPages.first(where: { $0.id == id }),
               let focusedID = focusedPageID,
               let focusedPage = model.pages.first(where: { $0.id == focusedID }),
               let resource = model.pageResourceState(focusedID) {
                let frame = TabHoverLayout.cardFrame(anchor: anchor, canvas: geometry.size, showsMemory: resource == .loaded)
                TabHoverCard(info: TabHoverInfo(page: page, state: resource, isVisible: model.tabIsVisible(id),
                                               memory: memory.pageID == focusedID ? memory.sample : nil,
                                               paneCount: model.tabPaneCount(id), focusedPage: focusedPage),
                             icon: model.tabIcon(id), palette: palette, glass: glass)
                    .frame(width: frame.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(x: frame.minX, y: frame.minY)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: -3)),
                        removal: .opacity.animation(.easeOut(duration: 0.10))))
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.15), value: state.pageID)
        .onChange(of: focusedPageID, initial: true) { _, id in memory.watch(id, in: model) }
        .onChange(of: focusedPageID.flatMap { model.pageResourceState($0) }) { _, _ in memory.watch(focusedPageID, in: model) }
        .onDisappear { memory.stop() }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct TabHoverCard: View {
    let info: TabHoverInfo
    let icon: NSImage?
    let palette: AerPalette

    let glass: AerGlass

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Group {
                    if let icon {
                        Image(nsImage: icon).resizable().scaledToFit()
                    } else {
                        AerIcon(info.state == .empty ? .plus : .globe)
                    }
                }
                .frame(width: 18, height: 18)
                .frame(width: 32, height: 32)
                .background(palette.ink.opacity(0.065), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(info.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(2).truncationMode(.tail)
                    Text(info.domain)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.subtle)
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if info.paneCount > 1 {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.split.2x1")
                        Text("\(info.paneCount)").monospacedDigit()
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(palette.subtle)
                    .fixedSize()
                }
            }
            HStack(spacing: 5) {
                HStack(spacing: 5) {
                    Circle().fill(info.isVisible && info.state == .loaded ? palette.success : palette.subtle.opacity(0.65))
                        .frame(width: 5, height: 5)
                    Text(info.status)
                }
                .padding(.horizontal, 8)
                .frame(height: 19)
                .background(palette.ink.opacity(0.06), in: Capsule())
                Spacer(minLength: 0)
                if let value = info.memoryText {
                    Image(systemName: "memorychip")
                    Text(value).monospacedDigit()
                    if let shared = info.sharedMemoryLabel { Text(shared) }
                }
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(palette.subtle)
            if let label = info.memoryLabel {
                Text(label).font(.system(size: 10)).foregroundStyle(palette.subtle)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .foregroundStyle(palette.ink)
        .background {
            if glass.strength == 0 {
                shape.fill(palette.floating)
            } else if #available(macOS 26.0, *) {
                Color.clear.modifier(AerGlassTint(shape: shape, color: palette.floating,
                                                  opacity: 0.92 - 0.62 * glass.transmission))
            } else {
                shape.fill(glass.fallback)
                    .overlay(shape.fill(palette.floating.opacity(1 - glass.transmission)))
            }
        }
        .overlay(shape.strokeBorder(palette.ink.opacity(0.12), lineWidth: 0.5))
        .shadow(color: palette.shadow, radius: 14, y: 5)
    }
}

@MainActor struct TabHoverWindowBridge: NSViewRepresentable {
    let state: TabHoverState
    func makeNSView(context: Context) -> TabHoverTrackingView { TabHoverTrackingView(state: state) }
    func updateNSView(_ view: TabHoverTrackingView, context: Context) {}
    static func dismantleNSView(_ view: TabHoverTrackingView, coordinator: ()) { view.stop() }
}

/// Observe original events without taking their target. The root-sized native
/// tracking area enables movement only while this window owns native input.
@MainActor final class TabHoverTrackingView: NSView {
    let state: TabHoverState
    private var area: NSTrackingArea?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(state: TabHoverState) {
        self.state = state
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { return nil }

    override func updateTrackingAreas() {
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        area = next
        addTrackingArea(next)
        super.updateTrackingAreas()
    }

    // AppKit can deliver tracking-area movement directly to its owner.
    // move(to:) deduplicates it against the window monitor by tab ID.
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        guard event.window === window, NSEvent.pressedMouseButtons == 0 else { return }
        state.move(to: convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) { state.cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard let window else { return }
        state.setWindowActive(window.isKeyWindow && NSApp.isActive)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown,
                                                             .otherMouseDown, .leftMouseDragged, .rightMouseDragged,
                                                             .keyDown, .scrollWheel]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type == .mouseMoved { self.state.move(to: self.convert(event.locationInWindow, from: nil)) }
            else { self.state.cancel() }
            return event
        }
        observe(NSWindow.didResignKeyNotification, object: window) { [weak self] in self?.state.setWindowActive(false) }
        observe(NSWindow.willCloseNotification, object: window) { [weak self] in self?.state.setWindowActive(false) }
        observe(NSWindow.didBecomeKeyNotification, object: window) { [weak self] in
            guard let self else { return }
            self.state.setWindowActive(self.window?.isKeyWindow == true && NSApp.isActive)
        }
        observe(NSApplication.didResignActiveNotification, object: nil) { [weak self] in self?.state.setWindowActive(false) }
        observe(NSApplication.didBecomeActiveNotification, object: nil) { [weak self] in
            guard let self else { return }
            self.state.setWindowActive(self.window?.isKeyWindow == true)
        }
    }

    private func observe(_ name: Notification.Name, object: AnyObject?, action: @escaping @MainActor () -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        })
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        // Root onDisappear owns state cancellation. Publishing while SwiftUI
        // dismantles this native view would re-enter the graph being removed.
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }
}
