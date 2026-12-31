import AppKit
import SwiftUI

struct TabInsertion: Equatable {
    let targetID: String
    let after: Bool
}

/// A provisional row has one real slot per page and, for a pane extraction,
/// one separate empty slot. It never changes the persisted page collection.
struct TabStripSlot: Identifiable {
    enum ID: Hashable { case page(String), gap }
    let page: PageRecord?
    var id: ID { page.map { .page($0.id) } ?? .gap }
}

struct TabGapGeometry: Equatable {
    let insertion: TabInsertion
    let frame: CGRect
}

struct TabGapFrameKey: PreferenceKey {
    static var defaultValue: TabGapGeometry? = nil
    static func reduce(value: inout TabGapGeometry?, nextValue: () -> TabGapGeometry?) {
        if let next = nextValue() { value = next }
    }
}

struct TabFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// Capture the activation label separately from close/menu controls, so a
/// close target can never accidentally start a tab drag.
struct TabCaptureFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// Presented full slots seed lifting and reject invisible final native targets.
struct TabPresentedFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct TabMovingCloseGeometry: Equatable {
    let presented: CGRect
    let target: CGRect
    var isMoving: Bool {
        max(abs(presented.minX - target.minX), abs(presented.minY - target.minY),
            abs(presented.width - target.width), abs(presented.height - target.height)) > 0.5
    }
}

struct TabMovingCloseFramesKey: PreferenceKey {
    static var defaultValue: [String: TabMovingCloseGeometry] = [:]
    static func reduce(value: inout [String: TabMovingCloseGeometry], nextValue: () -> [String: TabMovingCloseGeometry]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct TabViewportsKey: PreferenceKey {
    static var defaultValue: [Bool: CGRect] = [:]
    static func reduce(value: inout [Bool: CGRect], nextValue: () -> [Bool: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// Pointer-only updates redraw the lifted card, not the browser's whole root.
@MainActor final class TabDragMotion: ObservableObject {
    @Published fileprivate(set) var frame: CGRect?
}

private enum TabDropMotion {
    static let flight: TimeInterval = 0.08
    static let reveal: TimeInterval = 0.02
}

struct TabLandingPresentation {
    let token = UUID()
    let page: PageRecord
    let icon: NSImage?
    let sourceFrame: CGRect
    let selectedTabID: String
    let paneCount: Int
    let preparedTargetFrame: CGRect?
    var targetFrame: CGRect?
    var revealing = false
}

@MainActor final class TabDragState: ObservableObject {
    var coveredArea = CGRect.null
    @Published private(set) var insertion: TabInsertion?
    @Published private(set) var draggingID: String?
    @Published private(set) var isPaneDrag = false
    @Published private(set) var splitPreview: SplitDropPreview?
    @Published private(set) var landing: TabLandingPresentation?
    @Published fileprivate(set) var pressedTabID: String?
    let motion = TabDragMotion()
    var placement: SplitDropPlacement? { splitPreview?.placement }
    private var frames: [String: CGRect] = [:]
    private var captureFrames: [String: CGRect] = [:]
    private var presentedFrames: [String: CGRect] = [:]
    private var movingCloseFrames: [String: TabMovingCloseGeometry] = [:]
    private var gapGeometry: TabGapGeometry?
    private var paneHandles: [String: CGRect] = [:]
    private var paneGroupID: String?
    private var paneMembers = Set<String>()
    private var panePinned: Bool?
    private var rowBounds = CGRect.zero
    private var vertical = false
    private var contentBounds = CGRect.zero
    private var viewports: [Bool: CGRect] = [:]
    private var cancelledSourceID: String?
    private var escapeMonitor: Any?
    private var gestureGeneration = 0
    private var liftedSourceFrame: CGRect?
    private var grabOffset = CGSize.zero
    private weak var dragModel: BrowserModel?
    private var layoutRevision = 0
    private var landingLayoutRevision = 0
    private var landingTimer: Timer?
    private var landingLayoutDeadline: TimeInterval = 0
    private var landingDeadline: TimeInterval = 0
    private var landingFlightStarted: TimeInterval?

    deinit {
        landingTimer?.invalidate()
        if let escapeMonitor {
            if Thread.isMainThread { NSEvent.removeMonitor(escapeMonitor) }
            else { DispatchQueue.main.async { NSEvent.removeMonitor(escapeMonitor) } }
        }
    }

    func setLayout(frames: [String: CGRect], bounds: CGRect, vertical: Bool = false) {
        self.frames = frames
        rowBounds = bounds
        self.vertical = vertical
        layoutRevision += 1
        if let target = landing?.targetFrame, landingTarget() != target { clearLanding() }
    }

    func setViewports(_ viewports: [Bool: CGRect]) { self.viewports = viewports }
    func setGap(_ gap: TabGapGeometry?) { gapGeometry = gap }
    func setCaptureFrames(_ frames: [String: CGRect]) { captureFrames = frames }
    func setPresentedFrames(_ frames: [String: CGRect]) { presentedFrames = frames }
    func setMovingCloseFrames(_ frames: [String: TabMovingCloseGeometry]) { movingCloseFrames = frames }
    func clearPointerGeometry() {
        captureFrames = [:]
        presentedFrames = [:]
        movingCloseFrames = [:]
    }
    fileprivate func presentedFrame(_ id: String) -> CGRect? { presentedFrames[id] ?? frames[id] }
    fileprivate func isCurrentGesture(_ generation: Int) -> Bool { generation == gestureGeneration }

    func rowSlots(pinned: Bool, in model: BrowserModel) -> [TabStripSlot] {
        let original = model.topLevelPages.filter { $0.pinned == pinned }
        guard let sourceID = draggingID, let insertion,
              model.pages.first(where: { $0.id == sourceID })?.pinned == pinned else {
            return original.map { TabStripSlot(page: $0) }
        }
        var proposed = isPaneDrag ? original : original.filter { $0.id != sourceID }
        guard let target = proposed.firstIndex(where: { $0.id == insertion.targetID }) else {
            return original.map { TabStripSlot(page: $0) }
        }
        let index = target + (insertion.after ? 1 : 0)
        if isPaneDrag {
            var slots = proposed.map { TabStripSlot(page: $0) }
            slots.insert(TabStripSlot(page: nil), at: index)
            return slots
        }
        guard let source = original.first(where: { $0.id == sourceID }) else {
            return original.map { TabStripSlot(page: $0) }
        }
        proposed.insert(source, at: index)
        return proposed.map { TabStripSlot(page: $0) }
    }
    func setContentBounds(_ bounds: CGRect) {
        if contentBounds != bounds { clearLanding() }
        contentBounds = bounds
    }
    func setPaneHandles(_ frames: [String: CGRect]) { paneHandles = frames }

    fileprivate func paneSource(at point: CGPoint, in model: BrowserModel) -> String? {
        guard point.x.isFinite, point.y.isFinite,
              !model.searchExpanded, !model.welcomePresented, !model.preparingWelcome,
              !model.dataImportBusy, model.panel == nil, !model.tabsPresented else { return nil }
        return model.visiblePageIDs.first { id in
            model.tabPaneCount(id) > 1 && paneHandles[id]?.contains(point) == true
        }
    }

    fileprivate func source(at point: CGPoint, in model: BrowserModel, wholeTab: Bool = false) -> String? {
        guard point.x.isFinite, point.y.isFinite, rowBounds.contains(point),
              !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy,
              model.panel == nil, !model.tabsPresented else { return nil }
        return model.topLevelPages.first { page in
            let targets = wholeTab ? presentedFrames : captureFrames
            guard let frame = targets[page.id], let viewport = viewports[page.pinned] else { return false }
            return frame.intersection(viewport).contains(point)
        }?.id
    }

    // Drag and middle-click still own the group. Only a completed primary
    // click addresses one half of the label, excluding the close button.
    fileprivate func activateLabel(_ id: String, at point: CGPoint, in model: BrowserModel) {
        guard let frame = captureFrames[id], let panes = model.tabOverviewSplitLayout(for: id)?.pageIDs,
              panes.count == 2 else {
            model.activateTab(id)
            return
        }
        model.activatePage(panes[point.x < frame.midX ? 0 : 1])
    }

    fileprivate func closeSource(at point: CGPoint, movingOnly: Bool, in model: BrowserModel) -> String? {
        guard point.x.isFinite, point.y.isFinite, rowBounds.contains(point),
              !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy,
              model.panel == nil, !model.tabsPresented else { return nil }
        return model.topLevelPages.first { page in
            guard let geometry = movingCloseFrames[page.id], !movingOnly || geometry.isMoving,
                  let viewport = viewports[page.pinned] else { return false }
            return geometry.presented.intersection(viewport).contains(point)
        }?.id
    }

    fileprivate func shieldsFinalTarget(at point: CGPoint, in model: BrowserModel) -> Bool {
        // A stable visible close retains native ownership. All visible label
        // targets have already been resolved before this fallback is queried.
        guard closeSource(at: point, movingOnly: false, in: model) == nil,
              point.x.isFinite, point.y.isFinite, rowBounds.contains(point),
              !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy,
              model.panel == nil, !model.tabsPresented else { return false }
        return model.topLevelPages.contains { page in
            guard let target = frames[page.id], let presented = presentedFrames[page.id],
                  let viewport = viewports[page.pinned],
                  TabMovingCloseGeometry(presented: presented, target: target).isMoving else { return false }
            return target.intersection(viewport).contains(point) && !presented.intersection(viewport).contains(point)
        }
    }

    func beginOrUpdate(sourceID: String, location: CGPoint, startLocation: CGPoint? = nil,
                       fromPane: Bool = false, sourceFrame: CGRect? = nil, in model: BrowserModel) {
        guard location.x.isFinite, location.y.isFinite else { return }
        if let startLocation, !startLocation.x.isFinite || !startLocation.y.isFinite { return }
        guard cancelledSourceID != sourceID else { return }
        guard model.pages.contains(where: { $0.id == sourceID }) else {
            if draggingID == sourceID { cancel() }
            return
        }
        if fromPane {
            guard model.tabPaneCount(sourceID) > 1, model.visiblePageIDs.contains(sourceID),
                  !model.searchExpanded, !model.welcomePresented, !model.preparingWelcome,
                  !model.dataImportBusy, model.panel == nil, !model.tabsPresented else { cancel(); return }
            if draggingID == sourceID && isPaneDrag && !validPaneSource(sourceID, in: model) { cancel(); return }
        }
        if draggingID != sourceID {
            clearLanding()
            removeEscapeMonitor()
            clearPresentation()
            cancelledSourceID = nil
            insertion = nil
            draggingID = sourceID
            dragModel = model
            isPaneDrag = fromPane
            if fromPane {
                paneGroupID = model.tabID(for: sourceID)
                paneMembers = Set(model.visiblePageIDs)
                panePinned = model.pages.first(where: { $0.id == sourceID })?.pinned
                let height = model.preferences.appearance.tabDensity.rowHeight
                liftedSourceFrame = CGRect(origin: location, size: CGSize(width: 172, height: height))
                grabOffset = CGSize(width: 86, height: height / 2)
            } else if let frame = sourceFrame ?? presentedFrames[sourceID] ?? frames[sourceID], frame.minX.isFinite, frame.minY.isFinite,
               frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0 {
                liftedSourceFrame = frame
                let start = startLocation ?? CGPoint(x: frame.midX, y: frame.midY)
                grabOffset = CGSize(width: start.x - frame.minX, height: start.y - frame.minY)
            }
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, let self, self.draggingID != nil else { return event }
                self.cancel()
                return nil
            }
        }
        if let frame = liftedSourceFrame {
            var x = location.x - grabOffset.width
            var y = location.y - grabOffset.height
            if isPaneDrag {
                x = min(max(0, x), max(0, max(rowBounds.maxX, contentBounds.maxX) - frame.width))
            } else if rowBounds.contains(location), let source = model.pages.first(where: { $0.id == sourceID }),
               let viewport = viewports[source.pinned], viewport.minX.isFinite, viewport.maxX.isFinite {
                if vertical {
                    y = min(max(viewport.minY, y), max(viewport.minY, viewport.maxY - frame.height))
                } else {
                    x = min(max(viewport.minX, x), max(viewport.minX, viewport.maxX - frame.width))
                }
            }
            motion.frame = CGRect(x: x, y: y,
                                  width: frame.width, height: frame.height)
        }
        let nextPreview = resolveSplit(sourceID: sourceID, location: location, in: model)
        if splitPreview != nextPreview { splitPreview = nextPreview }
        let next = nextPreview == nil ?
            (isPaneDrag ? paneDestination(sourceID: sourceID, location: location, in: model) :
                destination(sourceID: sourceID, location: location, in: model)) : nil
        if insertion != next { insertion = next; gapGeometry = nil }
    }

    @discardableResult
    func finish(sourceID: String, location: CGPoint, animatePane: Bool = false, in model: BrowserModel) -> Bool {
        guard draggingID == sourceID || cancelledSourceID == sourceID else { return false }
        defer { endGesture(sourceID: sourceID) }
        guard cancelledSourceID == nil else { return false }
        if isPaneDrag {
            guard validPaneSource(sourceID, in: model) else { return false }
            if let preview = resolveSplit(sourceID: sourceID, location: location, in: model) {
                return model.placePage(sourceID, on: preview.placement.side, fraction: preview.placement.fraction,
                                       relativeTo: preview.targetID)
            }
            guard let target = paneDestination(sourceID: sourceID, location: location, in: model) else { return false }
            let page = model.pages.first(where: { $0.id == sourceID })
            let frame = motion.frame
            let icon = model.pageIcons[sourceID]
            let detached = model.detachSplitPage(sourceID, relativeTo: target.targetID, after: target.after)
            if detached, animatePane, let page, let frame {
                startLanding(page: page, icon: icon, from: frame, destination: target, in: model)
            }
            return detached
        }
        if let preview = resolveSplit(sourceID: sourceID, location: location, in: model) {
            return model.placePage(sourceID, on: preview.placement.side, fraction: preview.placement.fraction,
                                   relativeTo: preview.targetID)
        }
        guard let target = destination(sourceID: sourceID, location: location, in: model) else { return false }
        let page = model.topLevelPages.first(where: { $0.id == sourceID })
        let frame = motion.frame
        let icon = model.tabIcon(sourceID)
        let hasPreparedSlot = gapGeometry?.insertion == target
        let moved = model.moveTab(sourceID, relativeTo: target.targetID, after: target.after)
        if moved, animatePane, let page, let frame {
            startLanding(page: page, icon: icon, from: frame, destination: target, rowAlreadyPrepared: hasPreparedSlot, in: model)
        }
        return moved
    }

    func cancel() {
        if pressedTabID != nil { pressedTabID = nil }
        // Invalidate captured clicks too, before they cross the drag threshold.
        gestureGeneration += 1
        clearLanding()
        if isPaneDrag { NSCursor.arrow.set() }
        if let draggingID { cancelledSourceID = draggingID }
        draggingID = nil
        insertion = nil
        splitPreview = nil
        clearPresentation()
        removeEscapeMonitor()
    }

    fileprivate func resetForNewGesture() -> Int {
        clearLanding()
        draggingID = nil
        cancelledSourceID = nil
        insertion = nil
        splitPreview = nil
        clearPresentation()
        removeEscapeMonitor()
        gestureGeneration += 1
        return gestureGeneration
    }

    fileprivate func endGesture(sourceID: String, generation: Int? = nil) {
        guard generation == nil || generation == gestureGeneration,
              draggingID == sourceID || cancelledSourceID == sourceID else { return }
        draggingID = nil
        cancelledSourceID = nil
        insertion = nil
        splitPreview = nil
        clearPresentation()
        removeEscapeMonitor()
    }

    private func clearPresentation() {
        motion.frame = nil
        liftedSourceFrame = nil
        grabOffset = .zero
        dragModel = nil
        isPaneDrag = false
        paneGroupID = nil
        paneMembers.removeAll()
        panePinned = nil
        gapGeometry = nil
    }

    /// Row changes caused by the completed detach keep its cosmetic handoff.
    /// Other edits or a new gesture must never leave the real header hidden.
    func tabsChanged(in model: BrowserModel) {
        if landing != nil { validateLanding(in: model) }
        else { cancel() }
    }

    func selectionChanged(in model: BrowserModel) {
        if landing != nil { validateLanding(in: model) }
        else { cancel() }
    }

    func validateLanding(in model: BrowserModel) {
        if landing != nil && !landingIsValid(in: model) { clearLanding() }
    }

    private func landingIsValid(in model: BrowserModel?) -> Bool {
        guard let landing, let model else { return false }
        return model.activeTabID == landing.selectedTabID &&
            model.tabPaneCount(landing.page.id) == landing.paneCount &&
            model.topLevelPages.contains { $0.id == landing.page.id && $0.pinned == landing.page.pinned } &&
            !model.welcomePresented && !model.preparingWelcome && !model.dataImportBusy &&
            model.panel == nil && !model.tabsPresented && !model.searchExpanded
    }

    /// A drop can leave an inactive header at a clipped scroll edge. Reveal
    /// only that destination, without changing document selection or moving a
    /// slot which was already fully visible under the pointer.
    func landingRevealID(pinned: Bool) -> String? {
        guard let landing, landing.page.pinned == pinned,
              let frame = frames[landing.page.id], let viewport = viewports[pinned] else { return nil }
        let visible = frame.intersection(viewport).intersection(rowBounds)
        return visible.isNull || extent(visible) < min(extent(frame), extent(viewport)) - 0.5 ? landing.page.id : nil
    }

    private func landingTarget() -> CGRect? {
        guard let landing, let viewport = viewports[landing.page.pinned],
              let frame = (layoutRevision >= landingLayoutRevision ? frames[landing.page.id] : nil) ?? landing.preparedTargetFrame,
              frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite else { return nil }
        let visible = frame.intersection(viewport).intersection(rowBounds)
        guard !visible.isNull, !visible.isEmpty,
              extent(visible) >= min(extent(frame), extent(viewport)) - 0.5 else { return nil }
        return visible
    }

    private func startLanding(page: PageRecord, icon: NSImage?, from frame: CGRect,
                              destination: TabInsertion, rowAlreadyPrepared: Bool = false, in model: BrowserModel) {
        clearLanding()
        let prepared = gapGeometry?.insertion == destination ? gapGeometry?.frame : nil
        let presentation = TabLandingPresentation(page: page, icon: icon, sourceFrame: frame,
                                                  selectedTabID: model.activeTabID, paneCount: model.tabPaneCount(page.id),
                                                  preparedTargetFrame: prepared)
        // A reordered header already occupies its final provisional slot. A
        // new physical pane still needs the real post-detach page identity.
        landingLayoutRevision = layoutRevision + (rowAlreadyPrepared ? 0 : 1)
        landing = presentation
        let now = ProcessInfo.processInfo.systemUptime
        landingLayoutDeadline = now + 0.08
        landingDeadline = now + 0.15
        landingFlightStarted = nil
        let token = presentation.token
        // Native control tracking can hold its enclosing MainActor callback
        // on the stack. A common-mode clock still runs there; a new Task may
        // not resume until the pointer/control tracking ends.
        let timer = Timer(timeInterval: 0.008, repeats: true) { [weak self, weak model] _ in
            MainActor.assumeIsolated { self?.advanceLanding(token: token, in: model) }
        }
        landingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advanceLanding(token: UUID, in model: BrowserModel?) {
        guard landing?.token == token else { return }
        guard landingIsValid(in: model) else { clearLanding(); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < landingDeadline else { clearLanding(); return }
        if let started = landingFlightStarted {
            if now >= started + TabDropMotion.flight + TabDropMotion.reveal { clearLanding() }
            else if now >= started + TabDropMotion.flight, landing?.revealing == false { landing?.revealing = true }
        } else if let target = landingTarget() {
            landingFlightStarted = now
            landing?.targetFrame = target
        } else if now >= landingLayoutDeadline { clearLanding() }
    }

    private func clearLanding() {
        landingTimer?.invalidate()
        landingTimer = nil
        landingFlightStarted = nil
        if landing != nil { landing = nil }
    }

    private func insertionInsideGap(at point: CGPoint) -> TabInsertion? {
        guard let gapGeometry, gapGeometry.insertion == insertion,
              gapGeometry.frame.contains(point) else { return nil }
        return insertion
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    private func validPaneSource(_ id: String, in model: BrowserModel) -> Bool {
        model.tabPaneCount(id) > 1 && model.tabID(for: id) == paneGroupID &&
        Set(model.visiblePageIDs) == paneMembers &&
        model.pages.first(where: { $0.id == id })?.pinned == panePinned &&
        !model.searchExpanded && !model.welcomePresented && !model.preparingWelcome &&
        !model.dataImportBusy && model.panel == nil && !model.tabsPresented
    }

    private func paneDestination(sourceID: String, location: CGPoint, in model: BrowserModel) -> TabInsertion? {
        guard location.x.isFinite, location.y.isFinite, rowBounds.contains(location),
              let source = model.pages.first(where: { $0.id == sourceID }),
              let ownViewport = viewports[source.pinned] else { return nil }
        // A pin-only row has unused space beyond its compact icon viewport.
        // Otherwise keep the existing separation between pin sections.
        let viewport = viewports[!source.pinned] == nil ? rowBounds : ownViewport.intersection(rowBounds)
        guard !viewport.isNull, !viewport.isEmpty, viewport.contains(location) else { return nil }
        if let held = insertionInsideGap(at: location) { return held }
        let candidates = model.topLevelPages.compactMap { page -> (String, CGRect, CGFloat)? in
            guard page.pinned == source.pinned, let frame = frames[page.id],
                  frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite else { return nil }
            let visible = frame.intersection(ownViewport).intersection(rowBounds)
            return visible.isNull || visible.isEmpty ? nil : (page.id, visible, vertical ? frame.midY : frame.midX)
        }
        guard let (id, _, midpoint) = candidates.first(where: { $0.1.contains(location) }) ?? candidates.min(by: {
            distance(from: location, to: $0.1) < distance(from: location, to: $1.1)
        }) else { return nil }
        return TabInsertion(targetID: id, after: (vertical ? location.y : location.x) >= midpoint)
    }

    private func resolveSplit(sourceID: String, location: CGPoint, in model: BrowserModel) -> SplitDropPreview? {
        guard contentBounds.contains(location), location.x.isFinite, location.y.isFinite,
              let target = model.splitGeometry(in: contentBounds).pages.first(where: { $0.frame.contains(location) }),
              isPaneDrag || model.tabID(for: sourceID) != model.tabID(for: target.id),
              model.canPlacePage(sourceID, relativeTo: target.id),
              let placement = SplitDropPlacement.resolve(at: location, in: target.frame) else { return nil }
        // Pick the hovered page before moving anything. Removing a visible
        // sibling may expand it; preview the rectangle the drop will use.
        let bounds = model.splitLayout?.removingPage(sourceID)?.geometry(in: contentBounds)
            .pages.first(where: { $0.id == target.id })?.frame ?? target.frame
        return SplitDropPreview(targetID: target.id, placement: placement, bounds: bounds)
    }

    private func destination(sourceID: String, location: CGPoint, in model: BrowserModel) -> TabInsertion? {
        guard location.x.isFinite, location.y.isFinite,
              let source = model.pages.first(where: { $0.id == sourceID }),
              let groupViewport = viewports[source.pinned] else { return nil }
        let viewport = groupViewport.intersection(rowBounds)
        guard !viewport.isNull, !viewport.isEmpty, viewport.contains(location) else { return nil }
        if let held = insertionInsideGap(at: location) { return held }
        let candidates = model.topLevelPages.compactMap { page -> (String, CGRect, CGFloat)? in
            guard page.pinned == source.pinned, let frame = frames[page.id],
                  frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite else { return nil }
            let visible = frame.intersection(viewport)
            return visible.isNull || visible.isEmpty ? nil : (page.id, visible, vertical ? frame.midY : frame.midX)
        }
        if insertion == nil, frames[sourceID]?.intersection(viewport).contains(location) == true { return nil }
        let neighbors = candidates.filter { $0.0 != sourceID }
        let target = neighbors.first(where: { $0.1.contains(location) }) ?? neighbors.min {
            distance(from: location, to: $0.1) < distance(from: location, to: $1.1)
        }
        guard let (id, _, midpoint) = target, id != sourceID else { return nil }
        return TabInsertion(targetID: id, after: (vertical ? location.y : location.x) >= midpoint)
    }

    private func extent(_ frame: CGRect) -> CGFloat { vertical ? frame.height : frame.width }

    private func distance(from point: CGPoint, to frame: CGRect) -> CGFloat {
        let dx = max(max(frame.minX - point.x, point.x - frame.maxX), 0)
        let dy = max(max(frame.minY - point.y, point.y - frame.maxY), 0)
        return dx * dx + dy * dy
    }
}

/// AppKit routes drags crossing a WKWebView away from the SwiftUI tab control.
/// Observe the same unmodified events to keep a single local gesture across it.
@MainActor struct TabDragWindowBridge: NSViewRepresentable {
    let state: TabDragState
    let model: BrowserModel
    let contentBounds: CGRect
    var commandMenuPresented = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }

    func makeCoordinator() -> Coordinator { Coordinator(state: state, model: model) }
    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        context.coordinator.view = view
        context.coordinator.commandMenuPresented = commandMenuPresented
        context.coordinator.reduceMotion = reduceMotion
        state.setContentBounds(contentBounds)
        context.coordinator.start()
        return view
    }
    func updateNSView(_ view: TrackingView, context: Context) {
        context.coordinator.commandMenuPresented = commandMenuPresented
        context.coordinator.reduceMotion = reduceMotion
        state.setContentBounds(contentBounds)
    }
    static func dismantleNSView(_ view: TrackingView, coordinator: Coordinator) { coordinator.stop() }

    final class TrackingView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor final class Coordinator {
        let state: TabDragState
        weak var model: BrowserModel?
        weak var view: TrackingView?
        var commandMenuPresented = false
        private var monitor: Any?
        private var resignation: NSObjectProtocol?
        private var windowResignation: NSObjectProtocol?
        private var sourceID: String?
        private var sourceIsPane = false
        private var sourceIsClose = false
        private var sourceFrame: CGRect?
        private var ownsGesture = false
        // Keep consuming a cancelled middle press through its matching up.
        private var middlePress: (id: String?, origin: CGPoint)?
        private var sourceGeneration: Int?
        private var startPoint = CGPoint.zero
        private var moved = false
        var reduceMotion = false

        init(state: TabDragState, model: BrowserModel) { self.state = state; self.model = model }
        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp,
                                                                  .otherMouseDown, .otherMouseDragged, .otherMouseUp, .keyDown]) { [weak self] event in
                self?.receive(event) == true ? nil : event
            }
            resignation = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if self?.sourceIsPane == true { NSCursor.arrow.set() }
                    self?.middlePress?.id = nil
                    self?.sourceID = nil
                    self?.moved = false
                    self?.state.cancel()
                }
            }
            windowResignation = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] notification in
                // System panels are unrelated to the browser's tab gesture.
                guard !(notification.object is NSSavePanel) else { return }
                MainActor.assumeIsolated {
                    guard let self, notification.object as? NSWindow === self.view?.window else { return }
                    self.middlePress?.id = nil
                    guard self.ownsGesture else { return }
                    self.state.cancel()
                    self.sourceID = nil
                    self.moved = false
                    NSCursor.arrow.set()
                }
            }
        }

        private func receive(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, let model else { return false }
            if event.type == .otherMouseDown || event.type == .otherMouseDragged || event.type == .otherMouseUp {
                guard event.buttonNumber == 2 else { return false }
                if event.type == .otherMouseDown { middlePress = nil }
                let point = view.convert(event.locationInWindow, from: nil)
                let eligible = event.window === window && window.isKeyWindow && NSApp.isActive &&
                    window.attachedSheet == nil && NSApp.modalWindow == nil && !ownsGesture &&
                    state.draggingID == nil && state.landing == nil && !commandMenuPresented &&
                    !model.searchExpanded && !state.coveredArea.contains(point) &&
                    event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty
                if event.type == .otherMouseDown {
                    guard eligible, let id = state.source(at: point, in: model, wholeTab: true) else { return false }
                    middlePress = (id, point)
                    return true
                }
                guard let press = middlePress else { return false }
                if event.type == .otherMouseUp { middlePress = nil }
                guard eligible, let id = press.id,
                      hypot(point.x - press.origin.x, point.y - press.origin.y) < 6,
                      state.source(at: point, in: model, wholeTab: true) == id else {
                    middlePress?.id = nil
                    return true
                }
                if event.type == .otherMouseUp { model.closeTab(id) }
                return true
            }
            if event.type == .leftMouseDown { middlePress?.id = nil }
            if event.type == .leftMouseDown, ownsGesture {
                state.cancel()
                resetCapture()
            }
            guard event.window === window else {
                // Never leak the tail of a sequence whose down we consumed.
                // A foreign/nil-window tail has no trustworthy drop position.
                if ownsGesture, event.type == .leftMouseDragged || event.type == .leftMouseUp {
                    state.cancel()
                    sourceID = nil
                    moved = false
                    if event.type == .leftMouseUp { resetCapture() }
                    return true
                }
                return false
            }
            let point = view.convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDown:
                state.cancel()
                resetCapture()
                // A background activation click, close button, scrollbar or
                // native control-click menu keeps its complete native sequence.
                guard window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil,
                      NSApp.modalWindow == nil, !event.modifierFlags.contains(.control) else { return false }
                // Local monitors precede SwiftUI hit testing. The command menu
                // owns its rows and the outside click that dismisses it.
                guard !commandMenuPresented, !state.coveredArea.contains(point) else { return false }
                let pane = state.paneSource(at: point, in: model)
                let close = state.closeSource(at: point, movingOnly: true, in: model)
                sourceID = close ?? pane ?? state.source(at: point, in: model)
                sourceIsPane = pane != nil
                sourceIsClose = close != nil
                sourceFrame = sourceID.flatMap { state.presentedFrame($0) }
                ownsGesture = sourceID != nil || state.shieldsFinalTarget(at: point, in: model)
                startPoint = point
                if ownsGesture { sourceGeneration = state.resetForNewGesture() }
                if !sourceIsPane && !sourceIsClose && model.preferences.appearance.interfaceAnimations && !reduceMotion {
                    state.pressedTabID = sourceID
                }
                // Owning down is essential: forwarding it starts SwiftUI/native
                // control tracking, which can consume up outside local monitors.
                return ownsGesture
            case .leftMouseDragged:
                guard ownsGesture else { return false }
                guard let sourceID, let sourceGeneration, state.isCurrentGesture(sourceGeneration) else { return true }
                if sourceIsClose { return true }
                if hypot(point.x - startPoint.x, point.y - startPoint.y) >= 6 { moved = true }
                if moved {
                    if state.pressedTabID != nil { state.pressedTabID = nil }
                    state.beginOrUpdate(sourceID: sourceID, location: point, startLocation: startPoint, fromPane: sourceIsPane, sourceFrame: sourceFrame, in: model)
                    if sourceIsPane {
                        if state.isPaneDrag { NSCursor.closedHand.set() }
                        else { NSCursor.arrow.set() }
                    }
                }
                return true
            case .leftMouseUp:
                guard ownsGesture else { return false }
                defer { resetCapture() }
                guard let sourceID, let sourceGeneration, state.isCurrentGesture(sourceGeneration),
                      window.isKeyWindow, NSApp.isActive else { return true }
                // Native close tracking uses final SwiftUI geometry. Only a
                // moving close needs this bridge; settled buttons stay native.
                if sourceIsClose {
                    let clicked = state.closeSource(at: point, movingOnly: false, in: model) == sourceID
                    state.cancel()
                    if clicked { model.closeTab(sourceID) }
                    return true
                }
                // The final position can be newer than the last dragged event.
                if !moved, hypot(point.x - startPoint.x, point.y - startPoint.y) >= 6 {
                    moved = true
                    state.beginOrUpdate(sourceID: sourceID, location: point, startLocation: startPoint, fromPane: sourceIsPane, sourceFrame: sourceFrame, in: model)
                }
                if moved {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = reduceMotion
                    withTransaction(transaction) { _ = state.finish(sourceID: sourceID, location: point, animatePane: !reduceMotion, in: model) }
                } else {
                    let clicked = !sourceIsPane && state.source(at: point, in: model) == sourceID
                    state.cancel()
                    if clicked { state.activateLabel(sourceID, at: point, in: model) }
                }
                return true
            case .keyDown:
                if event.keyCode == 53, middlePress?.id != nil {
                    middlePress?.id = nil
                    return true
                }
                if event.keyCode == 53, ownsGesture || state.landing != nil {
                    state.cancel()
                    sourceID = nil
                    moved = false
                    NSCursor.arrow.set()
                    return true
                }
            default: break
            }
            return false
        }

        private func resetCapture() {
            if state.pressedTabID != nil { state.pressedTabID = nil }
            if sourceIsPane { NSCursor.arrow.set() }
            sourceID = nil
            sourceIsPane = false
            sourceIsClose = false
            sourceFrame = nil
            ownsGesture = false
            sourceGeneration = nil
            moved = false
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignation { NotificationCenter.default.removeObserver(resignation) }
            if let windowResignation { NotificationCenter.default.removeObserver(windowResignation) }
            if sourceIsPane { NSCursor.arrow.set() }
            monitor = nil
            resignation = nil
            windowResignation = nil
            middlePress = nil
            resetCapture()
            // SwiftUI is tearing down its graph here. Publishing into that
            // graph would re-enter GraphHost.invalidate and violate exclusivity.
            // The root owns the drag state; its deinit removes its own monitor.
        }
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignation { NotificationCenter.default.removeObserver(resignation) }
            if let windowResignation { NotificationCenter.default.removeObserver(windowResignation) }
        }
    }
}

@MainActor private struct TabReorderModifier: ViewModifier {
    let page: PageRecord
    @ObservedObject var state: TabDragState
    let model: BrowserModel
    let palette: AerPalette
    let width: CGFloat
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }

    func body(content: Content) -> some View {
        content
            .opacity((!state.isPaneDrag && state.draggingID == page.id) ||
                     (state.landing?.page.id == page.id && state.landing?.revealing == false) ? 0 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: TabDropMotion.reveal), value: state.landing?.revealing)
            .frame(width: width, height: height)
            .background {
                if !state.isPaneDrag, state.draggingID == page.id, let insertion = state.insertion {
                    TabInsertionGap(insertion: insertion, palette: palette)
                }
            }
            .inspectTabsLayout("tab-slot-" + page.id)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: TabFramesKey.self, value: [page.id: geometry.frame(in: .named("aer-tabs"))])
                        .background {
                            TabAnimatedFrameReporter<TabPresentedFramesKey>(id: page.id, frame: geometry.frame(in: .named("aer-tabs")))
                        }
                }
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named("aer-tabs"))
                    // Suppress the tab's click after a drag. The window bridge
                    // alone owns its lifetime across native WebKit boundaries.
                    .onChanged { _ in }
            )
    }
}

@MainActor extension View {
    func tabCaptureTarget(_ id: String) -> some View {
        background {
            GeometryReader { geometry in
                TabAnimatedFrameReporter<TabCaptureFramesKey>(id: id, frame: geometry.frame(in: .named("aer-tabs")))
            }
        }
    }

    func tabMovingCloseTarget(_ id: String, enabled: Bool) -> some View {
        background {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named("aer-tabs"))
                // Preserve interpolation while hidden so activating a moving
                // tab doesn't create a close target at its final position.
                TabMovingCloseReporter(id: id, frame: frame, target: frame, enabled: enabled)
            }
        }
    }

    func reorderableTab(_ page: PageRecord, width: CGFloat, height: CGFloat, state: TabDragState, model: BrowserModel, palette: AerPalette) -> some View {
        modifier(TabReorderModifier(page: page, state: state, model: model, palette: palette, width: width, height: height))
    }
}

/// Layout/drop targets stay at their final positions. Pointer capture follows
/// the row's inherited animation so a visible moving label is clickable now.
private struct TabAnimatedFrameReporter<Key: PreferenceKey>: View, Animatable where Key.Value == [String: CGRect] {
    let id: String
    var frame: CGRect

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(frame.origin.x, frame.origin.y), .init(frame.size.width, frame.size.height)) }
        set {
            frame = CGRect(x: newValue.first.first, y: newValue.first.second,
                           width: newValue.second.first, height: newValue.second.second)
        }
    }

    var body: some View {
        Color.clear.preference(key: Key.self, value: [id: frame])
    }
}

private struct TabMovingCloseReporter: View, Animatable {
    let id: String
    var frame: CGRect
    let target: CGRect
    let enabled: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(frame.origin.x, frame.origin.y), .init(frame.size.width, frame.size.height)) }
        set {
            frame = CGRect(x: newValue.first.first, y: newValue.first.second,
                           width: newValue.second.first, height: newValue.second.second)
        }
    }

    var body: some View {
        Color.clear.preference(key: TabMovingCloseFramesKey.self,
                               value: enabled ? [id: TabMovingCloseGeometry(presented: frame, target: target)] : [:])
    }
}

@MainActor struct TabDragPreviewLayer: View {
    @ObservedObject var state: TabDragState
    @ObservedObject var model: BrowserModel
    @ObservedObject private var motion: TabDragMotion
    let palette: AerPalette
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }

    init(state: TabDragState, model: BrowserModel, palette: AerPalette) {
        self.state = state
        self.model = model
        self.palette = palette
        _motion = ObservedObject(wrappedValue: state.motion)
    }

    var body: some View {
        GeometryReader { _ in
            if let id = state.draggingID, let frame = motion.frame,
               let page = (state.isPaneDrag ? model.pages : model.topLevelPages).first(where: { $0.id == id }) {
                LiftedTabCard(page: page, icon: state.isPaneDrag ? model.pageIcons[id] : model.tabIcon(id),
                              iconOnly: page.pinned && !state.isPaneDrag, size: frame.size,
                              palette: palette, reduceMotion: reduceMotion, placement: state.placement)
                    .position(x: frame.midX, y: frame.midY - (reduceMotion ? 0 : 2))
                    // The pointer must never chase an interpolated position.
                    .transaction { $0.animation = nil }
            }
            if let landing = state.landing {
                TabLandingCard(landing: landing, palette: palette)
                    .id(landing.token)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor private struct TabLandingCard: View {
    let landing: TabLandingPresentation
    let palette: AerPalette
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }

    var body: some View {
        let frame = landing.targetFrame ?? landing.sourceFrame
        LiftedTabCard(page: landing.page, icon: landing.icon,
                      iconOnly: landing.page.pinned && landing.targetFrame != nil,
                      size: frame.size, palette: palette, reduceMotion: reduceMotion)
            .inspectTabsLayout("pane-landing-" + landing.page.id)
            .position(x: frame.midX, y: frame.midY - (landing.targetFrame == nil && !reduceMotion ? 2 : 0))
            .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: TabDropMotion.flight), value: landing.targetFrame)
            .opacity(landing.revealing ? 0 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: TabDropMotion.reveal), value: landing.revealing)
    }
}

@MainActor private struct LiftedTabCard: View {
    let page: PageRecord
    let icon: NSImage?
    let iconOnly: Bool
    let size: CGSize
    let palette: AerPalette
    let reduceMotion: Bool

    var placement: SplitDropPlacement? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let compact = iconOnly || size.width <= 54
        let iconSize: CGFloat = compact ? 16 : 14
        let shape = Capsule()
        let strong = contrast == .increased
        let dark = scheme == .dark
        let ink = Color(white: dark ? 0.97 : 0.12)
        let silver = Color(white: dark ? 0.26 : 0.81)
        HStack(spacing: compact ? 0 : 7) {
            if let icon {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: iconSize, height: iconSize)
            } else {
                AerIcon(page.url.isEmpty ? .plus : .globe).frame(width: iconSize, height: iconSize)
            }
            if !compact {
                Text(page.tabStripTitle(showDomain: false, paneCount: 1))
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.tail)
                if let placement, size.width >= 112 {
                    SplitDragGlyph(placement: placement)
                        .frame(width: 19, height: 14)
                        .fixedSize()
                        .inspectTabsLayout("split-drag-glyph")
                }
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, compact ? 0 : min(14, size.width * 0.1))
        .frame(width: size.width, height: size.height)
        .background {
            ZStack {
                if opaque || strong {
                    shape.fill(silver)
                } else {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(silver.opacity(0.36))
                }
                shape.strokeBorder(ink.opacity(strong ? 0.6 : 0.18), lineWidth: strong ? 1 : 0.5)
                shape.inset(by: 0.5).strokeBorder(
                    LinearGradient(colors: [.white.opacity(dark ? 0.24 : 0.68), .clear],
                                   startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .shadow(color: reduceMotion ? .clear : palette.shadow, radius: 6, y: 3)
        }
    }
}

/// A quiet, full-size vacancy, measured in final layout coordinates. The row
/// animates into that layout, while the pointer uses gap-aware hit testing.
@MainActor struct TabInsertionGap: View {
    let insertion: TabInsertion
    let palette: AerPalette

    var body: some View {
        Capsule()
            .fill(palette.ink.opacity(0.06))
            .overlay { Capsule().strokeBorder(palette.ink.opacity(0.14), lineWidth: 0.5) }
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: TabGapFrameKey.self,
                                           value: TabGapGeometry(insertion: insertion,
                                                                 frame: geometry.frame(in: .named("aer-tabs"))))
                }
            }
            .inspectTabsLayout("tab-insertion-gap")
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
