import AppKit
import SwiftUI

enum TabEntranceMotion {
    static let animation = Animation.spring(response: 0.30, dampingFraction: 0.92)

    static var reveal: AnyTransition {
        .opacity.combined(with: .offset(y: 5)).animation(animation)
    }
}

/// Pinned icons and ordinary tabs share one row. Rendering it never creates or
/// snapshots a WebView; crowded tabs compress into a single non-scrolling row.
@MainActor struct TabStrip: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @ObservedObject var dragState: TabDragState
    let hoverState: TabHoverState
    var translucentBackground = false
    var glassStrength = 0.0
    var layout: TabLayout = .top
    var sidebarWidth: CGFloat?
    var strongSidebarInk = false
    var photoSidebar = false
    @State private var renderedPinMembership = Set<String>()

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }
    private var density: TabDensity { model.preferences.appearance.tabDensity }
    private var rowHeight: CGFloat { density.rowHeight }
    private var rowAnimation: Animation? {
        guard !reduceMotion, dragState.landing == nil else { return nil }
        return .timingCurve(0.2, 0.75, 0.25, 1, duration: dragState.draggingID == nil ? 0.18 : 0.14)
    }
    private var animatesEntrance: Bool {
        model.preferences.appearance.interfaceAnimations && !reduceMotion &&
            dragState.draggingID == nil && dragState.landing == nil
    }
    private var slotTransition: AnyTransition {
        // Removed controls leave immediately while surviving slots can interpolate.
        .asymmetric(insertion: animatesEntrance ? TabEntranceMotion.reveal : .identity, removal: .identity)
    }

    var body: some View {
        let shortcuts = model.preferences.appearance.showTabNumbers && model.commandKeyDown && model.canSwitchPages
            ? model.tabShortcutNumbers : [:]
        if layout.isVertical {
            sidebar(shortcuts: shortcuts)
        } else {
            horizontalStrip(shortcuts: shortcuts)
        }
    }

    private func horizontalStrip(shortcuts: [String: Int]) -> some View {
        GeometryReader { geometry in
            let allPins = dragState.rowSlots(pinned: true, in: model)
            let allPages = dragState.rowSlots(pinned: false, in: model)
            let allSlots = allPins + allPages
            let utilityTabs = model.openUtilityTabs
            let utilityReserve = utilityTabs.reduce(CGFloat.zero) { $0 + utilityTabWidth($1) + 4 }
            let rowWidth = max(0, geometry.size.width - 32 - utilityReserve)
            // Reserve extra room for the selected ordinary tab and, when necessary,
            // a menu that can reach every tab without scrolling the row.
            let activeOrdinary = allPages.contains { $0.page?.id == model.selectedTabID }
            let activeExtra: CGFloat = activeOrdinary ? 40 : 0
            let fullMinimum = CGFloat(allSlots.count) * 36 - (allSlots.isEmpty ? 0 : 4) + activeExtra
            let hasOverflow = fullMinimum > rowWidth
            let capacity = hasOverflow ? max(1, Int(max(0, rowWidth - 36 - activeExtra + 4) / 36)) : allSlots.count
            let visible = visibleSlots(allSlots, capacity: capacity)
            let visibleIDs = Set(visible.map(\.id))
            let pins = allPins.filter { visibleIDs.contains($0.id) }
            let pages = allPages.filter { visibleIDs.contains($0.id) }
            let count = pages.count
            let gaps = CGFloat(max(0, pins.count + count - 1)) * 4
            let available = max(0, rowWidth - CGFloat(pins.count) * 32 - gaps - (hasOverflow ? 36 : 0))
            let equalWidth = count > 0 ? available / CGFloat(count) : 0
            let compact = equalWidth < 110 && count > 1
            let remainingCount = CGFloat(max(1, count - 1))
            let activeRoom: CGFloat = available - remainingCount * 32
            let activeWidth: CGFloat = compact ? min(144, max(72, activeRoom)) : min(172, equalWidth)
            let narrowRoom: CGFloat = (available - activeWidth) / remainingCount
            let inactiveWidth: CGFloat = compact ? min(72, max(32, narrowRoom)) : activeWidth
            let pinMembership = Set(model.topLevelPages.filter(\.pinned).map(\.id))
            let transfersPin = pinMembership != renderedPinMembership
            let animation: Animation? = transfersPin && !reduceMotion
                ? .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.28) : rowAnimation
            HStack(spacing: 4) {
                ForEach(allSlots.filter { visibleIDs.contains($0.id) }) { slot in
                    let shortcut = slot.page.flatMap { shortcuts[$0.id] }
                    tabSlot(slot, pinnedGap: allPins.contains { $0.page == nil },
                            activeWidth: activeWidth, inactiveWidth: inactiveWidth, compact: compact, shortcut: shortcut)
                }
                if hasOverflow {
                    overflowMenu
                }
                ForEach(utilityTabs, id: \.self) { tab in
                    utilityTab(tab, width: utilityTabWidth(tab), shortcut: shortcuts[tab.rawValue])
                }
                Spacer(minLength: 0)
            }
            .frame(height: rowHeight)
            .backgroundPreferenceValue(TabSelectionAnchorKey.self) {
                selectionBackground($0, pinned: pinMembership.contains(model.activeTabID))
            }
            .modifier(TopTabRowSurface(palette: palette, glassStrength: glassStrength,
                                       translucentBackground: translucentBackground))
            .frame(height: density.stripHeight, alignment: .top)
            .background {
                GeometryReader { viewport in
                    Color.clear.preference(key: TabViewportsKey.self,
                        value: [true: viewport.frame(in: .named("aer-tabs")), false: viewport.frame(in: .named("aer-tabs"))])
                }
            }
            .animation(animation, value: pins.map(\.id))
            .animation(animation, value: pages.map(\.id))
            .animation(animation, value: activeWidth)
            .animation(animation, value: inactiveWidth)
            .animation(animation, value: pinMembership)
            .padding(.horizontal, 16)
            .onPreferenceChange(TabFramesKey.self) { frames in
                dragState.setLayout(frames: frames, bounds: geometry.frame(in: .named("aer-tabs")))
                hoverState.setLayout(frames: frames, bounds: geometry.frame(in: .named("aer-tabs")), pages: model.topLevelPages)
            }
            .onPreferenceChange(TabViewportsKey.self) { viewports in
                dragState.setViewports(viewports)
                hoverState.setViewports(viewports)
            }
            .onPreferenceChange(TabGapFrameKey.self) { dragState.setGap($0) }
            .onPreferenceChange(TabCaptureFramesKey.self) { dragState.setCaptureFrames($0) }
            .onPreferenceChange(TabPresentedFramesKey.self) { dragState.setPresentedFrames($0) }
            .onPreferenceChange(TabMovingCloseFramesKey.self) { dragState.setMovingCloseFrames($0) }
        }
        .frame(height: density.stripHeight)
        .inspectTabsLayout("tab-strip")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerText.openPages)
        .onAppear { renderedPinMembership = Set(model.topLevelPages.filter(\.pinned).map(\.id)) }
        .onChange(of: model.topLevelPages.map(\.id)) { _, _ in
            dragState.tabsChanged(in: model)
            hoverState.cancel()
        }
        .onChange(of: model.topLevelPages.filter(\.pinned).map(\.id)) { _, ids in
            dragState.tabsChanged(in: model)
            hoverState.cancel()
            renderedPinMembership = Set(ids)
        }
        .onDisappear { dragState.cancel(); dragState.clearPointerGeometry(); hoverState.cancel() }
    }

    private func sidebar(shortcuts: [String: Int]) -> some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 24)
            let pins = dragState.rowSlots(pinned: true, in: model)
            let pages = dragState.rowSlots(pinned: false, in: model)
            let pinMembership = Set(model.topLevelPages.filter(\.pinned).map(\.id))
            let animation: Animation? = pinMembership != renderedPinMembership && !reduceMotion
                ? .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.28) : rowAnimation
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(pins + pages) { slot in
                            let shortcut = slot.page.flatMap { shortcuts[$0.id] }
                            sidebarSlot(slot, width: width, shortcut: shortcut)
                                .padding(.top, slot.id == pages.first?.id && !pins.isEmpty ? 8 : 0)
                                .overlay(alignment: .top) {
                                    if slot.id == pages.first?.id && !pins.isEmpty {
                                        Rectangle().fill(palette.ink.opacity(0.10)).frame(height: 1)
                                            .padding(.horizontal, 6)
                                            .padding(.top, 3)
                                            .allowsHitTesting(false)
                                    }
                                }
                        }
                        ForEach(model.openUtilityTabs, id: \.self) { tab in
                            utilityTab(tab, width: width, shortcut: shortcuts[tab.rawValue])
                                .id(tab.rawValue)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .animation(rowAnimation, value: dragState.insertion)
                    .animation(animation, value: pins.map(\.id))
                    .animation(animation, value: pages.map(\.id))
                    .animation(animation, value: pinMembership)
                }
                .scrollIndicators(layout == .icons ? .hidden : .automatic)
                .onChange(of: model.selectedTabID, initial: true) { _, id in scroll.scrollTo(id) }
                .onPreferenceChange(TabFramesKey.self) { frames in
                    let bounds = geometry.frame(in: .named("aer-tabs"))
                    dragState.setLayout(frames: frames, bounds: bounds, vertical: true)
                    hoverState.setLayout(frames: frames, bounds: bounds, pages: model.topLevelPages)
                    let viewports = sidebarViewports(frames: frames, bounds: bounds)
                    dragState.setViewports(viewports)
                    hoverState.setViewports(viewports)
                }
                .onPreferenceChange(TabGapFrameKey.self) { dragState.setGap($0) }
                .onPreferenceChange(TabCaptureFramesKey.self) { dragState.setCaptureFrames($0) }
                .onPreferenceChange(TabPresentedFramesKey.self) { dragState.setPresentedFrames($0) }
                .onPreferenceChange(TabMovingCloseFramesKey.self) { dragState.setMovingCloseFrames($0) }
                .onChange(of: dragState.landing?.token) { _, token in
                    guard token != nil, let id = dragState.landingRevealID(pinned: true) ?? dragState.landingRevealID(pinned: false) else { return }
                    scroll.scrollTo(id)
                }
            }
        }
        .frame(width: sidebarWidth ?? layout.sidebarWidth)
        .inspectTabsLayout("tab-strip")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerText.openPages)
        .onAppear { renderedPinMembership = Set(model.topLevelPages.filter(\.pinned).map(\.id)) }
        .onChange(of: model.topLevelPages.map(\.id)) { _, _ in
            dragState.tabsChanged(in: model)
            hoverState.cancel()
        }
        .onChange(of: model.topLevelPages.filter(\.pinned).map(\.id)) { _, ids in
            dragState.tabsChanged(in: model)
            hoverState.cancel()
            renderedPinMembership = Set(ids)
        }
        .onDisappear { dragState.cancel(); dragState.clearPointerGeometry(); hoverState.cancel() }
    }

    private func sidebarViewports(frames: [String: CGRect], bounds: CGRect) -> [Bool: CGRect] {
        let pinned = model.topLevelPages.filter(\.pinned)
        let ordinary = model.topLevelPages.filter { !$0.pinned }
        if pinned.isEmpty { return [false: bounds] }
        if ordinary.isEmpty { return [true: bounds] }
        let pinEnd = pinned.compactMap { frames[$0.id]?.maxY }.max()
        let tabStart = ordinary.compactMap { frames[$0.id]?.minY }.min()
        let boundary: CGFloat
        switch (pinEnd, tabStart) {
        case let (end?, start?): boundary = (end + start) / 2
        case let (end?, nil): boundary = end + 4
        case let (nil, start?): boundary = start - 4
        case (nil, nil): return [:]
        }
        let divider = min(bounds.maxY, max(bounds.minY, boundary))
        return [
            true: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: divider - bounds.minY),
            false: CGRect(x: bounds.minX, y: divider, width: bounds.width, height: bounds.maxY - divider)
        ]
    }

    @ViewBuilder private func sidebarSlot(_ slot: TabStripSlot, width: CGFloat, shortcut: Int?) -> some View {
        if let page = slot.page {
            tab(page, width: width, compact: layout == .icons, shortcut: shortcut)
                .transition(reduceMotion || dragState.draggingID != nil || dragState.landing != nil
                            ? .identity : .asymmetric(insertion: animatesEntrance ? TabEntranceMotion.reveal : .identity,
                                                      removal: .opacity))
        } else if let insertion = dragState.insertion {
            TabInsertionGap(insertion: insertion, palette: palette)
                .frame(width: width, height: rowHeight)
        }
    }

    private func visibleSlots(_ slots: [TabStripSlot], capacity: Int) -> [TabStripSlot] {
        var result = Array(slots.prefix(capacity))
        if let active = slots.first(where: { $0.page?.id == model.activeTabID }),
           !result.contains(where: { $0.page?.id == model.activeTabID }), !result.isEmpty {
            result[result.count - 1] = active
        }
        return result
    }

    @ViewBuilder private func tabSlot(_ slot: TabStripSlot, pinnedGap: Bool, activeWidth: CGFloat,
                                      inactiveWidth: CGFloat, compact: Bool, shortcut: Int?) -> some View {
        let pinned = slot.page?.pinned ?? pinnedGap
        let selected = slot.page?.id == model.activeTabID
        let width: CGFloat = pinned ? 32 : (selected ? activeWidth : inactiveWidth)
        if let page = slot.page {
            tab(page, width: width, compact: compact && !selected, shortcut: shortcut).transition(slotTransition)
        } else if let insertion = dragState.insertion {
            TabInsertionGap(insertion: insertion, palette: palette)
                .frame(width: width, height: rowHeight).transition(.identity)
        }
    }

    private var overflowMenu: some View {
        Menu {
            ForEach(model.topLevelPages) { page in
                Button(overflowTitle(page)) { model.activateTab(page.id) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.subtle)
                .frame(width: 32, height: rowHeight)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .frame(width: 32, height: rowHeight)
        .accessibilityLabel(AerText.openPages)
        .help(AerText.openPages)
        .inspectTabsLayout("tab-overflow")
    }

    private func overflowTitle(_ page: PageRecord) -> String {
        if !page.title.isEmpty { return page.title }
        return page.url.isEmpty ? AerText.newPage : page.url.displayHost
    }

    private func utilityTabWidth(_ tab: BrowserModel.UtilityTab) -> CGFloat {
        model.selectedTabID == tab.rawValue ? 132 : 104
    }

    private func utilityTab(_ tab: BrowserModel.UtilityTab, width: CGFloat, shortcut: Int?) -> some View {
        let layoutID: String
        switch tab {
        case .settings: layoutID = "settings-tab"
        case .downloads: layoutID = "downloads-tab"
        case .browserImport: layoutID = "import-tab"
        }
        let title = tab.title
        let selected = model.selectedTabID == tab.rawValue
        let close = { model.closeTab(tab.rawValue) }
        return HStack(spacing: 0) {
            Button(action: { model.activateTab(tab.rawValue) }) {
                HStack(spacing: 7) {
                    Image(systemName: tab.symbol).font(.system(size: 13))
                        .overlay {
                            if let shortcut { TabShortcutBadge(number: shortcut, palette: palette) }
                        }
                    if layout != .icons {
                        Text(title).font(.system(size: 11, weight: selected ? .medium : .regular))
                            .lineLimit(1)
                    }
                }
                .padding(.leading, layout == .icons ? 0 : 10)
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: layout == .icons ? .center : .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("aer-browser-\(layoutID)")
            .help(title)
            if selected && layout != .icons {
                Button(action: close) {
                    AerIcon(.close).frame(width: 10, height: 10)
                        .frame(width: 25, height: rowHeight).contentShape(Rectangle())
                }
                .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 5))
                .accessibilityLabel(AerL10n.format("Close tab: %@", title))
            }
        }
        .foregroundStyle(selected || strongSidebarInk ? palette.ink : palette.subtle)
        .shadow(color: photoSidebar ? palette.canvas.opacity(0.85) : .clear, radius: 2, y: 1)
        .frame(width: width, height: rowHeight)
        .background {
            if layout.isVertical {
                SidebarTabHighlight(palette: palette, opacity: selected ? 0.12 : 0)
            } else {
                let shape = RoundedRectangle(cornerRadius: 8)
                shape.fill(palette.accent.opacity(selected ? 0.13 : 0))
                    .overlay { shape.strokeBorder(palette.accent.opacity(selected ? 0.42 : 0)) }
                    .allowsHitTesting(false)
            }
        }
        .contextMenu { Button(AerText.closePage, action: close) }
        .inspectTabsLayout(layoutID)
    }

    private func tab(_ page: PageRecord, width: CGFloat, compact: Bool, shortcut: Int?) -> some View {
        let appearance = model.preferences.appearance
        let paneCount = model.tabPaneCount(page.id)
        let unreadCount: Int?
        if page.pinned && appearance.showPinnedUnreadCount {
            let focusedPage = paneCount == 1 ? page : model.pages.first { $0.id == model.tabFocusedPageID(page.id) }
            unreadCount = focusedPage?.leadingUnreadCount
        } else {
            unreadCount = nil
        }
        let site = model.isPrivate || !model.canManageWebsites ? nil : BrowserModel.tabSleepSite(URL(string: page.url))
        let sleepMenu: (title: String, action: () -> Void)? = site.map { site in
            let staysAwake = model.preferences.appearance.tabSleepExceptions.contains(site)
            return (AerL10n.string(staysAwake ? "Allow this site to sleep" : "Keep this site awake"), {
                model.setTabSleepException(site, keepsAwake: !staysAwake)
            })
        }
        return TabStripItem(page: page, icon: model.tabIcon(page.id), paneCount: paneCount,
                     active: page.id == model.selectedTabID, compact: compact, pinned: page.pinned, palette: palette,
                     vertical: layout.isVertical, strongInk: strongSidebarInk, photoSidebar: photoSidebar,
                     useSiteIcons: appearance.showSiteIcons,
                     showActiveDomain: appearance.showActiveTabDomain, unreadCount: unreadCount,
                     pressed: dragState.pressedTabID == page.id,
                     readingProgress: page.id == model.selectedTabID ? model.activeReadingProgress : nil,
                     resourceState: model.tabResourceState(page.id) ?? .unloaded,
                     dimSleepingTabs: appearance.dimSleepingTabs,
                     isVisible: model.tabIsVisible(page.id),
                     activate: { model.activateTab(page.id) }, close: { model.closeTab(page.id) },
                     pin: { model.togglePagePin(page.id) },
                     returnToPinnedAddress: model.canReturnPinnedTab(page.id) ? { model.returnPinnedTab(page.id) } : nil,
                     canCopyLink: model.tabLink(page.id) != nil,
                     copyLink: { model.copyTabLink(page.id) }, canDuplicate: model.canDuplicatePage(page.id),
                     duplicate: { model.duplicatePage(page.id) }, canCloseOthers: model.canCloseOtherPages(page.id),
                     closeOthers: { model.closeOtherPages(page.id) }, canCloseToRight: model.canClosePagesToRight(of: page.id),
                     closeToRight: { model.closePagesToRight(of: page.id) },
                     targetSpaces: model.previewSpaces.filter { $0.id != model.previewSpaceID },
                     moveToSpace: { model.moveTab(page.id, to: $0) }, rowHeight: rowHeight, shortcut: shortcut, sleepMenu: sleepMenu)
            .frame(width: width, height: rowHeight)
            .id(page.id)
            .reorderableTab(page, width: width, height: rowHeight, state: dragState, model: model, palette: palette)
            .anchorPreference(key: SnowEdges.self, value: .bounds) { layout.isVertical ? [:] : [page.id: $0] }
            .anchorPreference(key: TabSelectionAnchorKey.self, value: .bounds) { [page.id: $0] }
            .zIndex(page.pinned ? 1 : 0)
    }

    private func selectionBackground(_ anchors: [String: Anchor<CGRect>], pinned: Bool) -> some View {
        GeometryReader { geometry in
            let id = model.selectedTabID
            let hiddenByDrag = dragState.draggingID == id && !dragState.isPaneDrag
            let hiddenByLanding = dragState.landing?.page.id == id && dragState.landing?.revealing == false
            if !hiddenByDrag, !hiddenByLanding, let anchor = anchors[id] {
                TabSelectionHighlight(frame: geometry[anchor], pinned: pinned, palette: palette)
                    .animation(reduceMotion || dragState.draggingID != nil || dragState.landing != nil ? nil :
                               .timingCurve(0.2, 0.8, 0.25, 1, duration: 0.14), value: id)
                    .transition(.identity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

}

struct TabRowPreview: View {
    let palette: AerPalette
    let glassStrength: Double

    var body: some View {
        HStack(spacing: 4) {
            previewTab("Active tab", active: true)
            previewTab("Website", active: false)
        }
        .modifier(TopTabRowSurface(palette: palette, glassStrength: glassStrength, translucentBackground: false))
    }

    private func previewTab(_ title: String, active: Bool) -> some View {
        HStack(spacing: 7) {
            AerIcon(.globe)
                .frame(width: 14, height: 14)
                .foregroundStyle(active ? palette.accent : palette.subtle)
            Text(AerL10n.string(title))
                .font(.system(size: 11, weight: active ? .medium : .regular))
                .foregroundStyle(active ? palette.ink : palette.subtle)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(minWidth: 100, alignment: .leading)
        .frame(height: TabDensity.standard.rowHeight)
        .background {
            if active {
                GeometryReader { geometry in
                    TabSelectionHighlight(frame: CGRect(origin: .zero, size: geometry.size), pinned: false, palette: palette)
                }
            }
        }
    }
}

private struct TopTabRowSurface: ViewModifier {
    let palette: AerPalette
    let glassStrength: Double
    let translucentBackground: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        if glassStrength > 0, !reduceTransparency, #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(palette.floating.opacity(0.82 * (1 - glassStrength))), in: shape)
        } else {
            content.background {
                Group {
                    if !reduceTransparency && (glassStrength > 0 || translucentBackground) {
                        shape.fill(.regularMaterial)
                    } else {
                        shape.fill(palette.ink.opacity(0.07))
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

@MainActor private struct TabStripItem: View {
    let page: PageRecord
    let icon: NSImage?
    let paneCount: Int
    let active: Bool
    let compact: Bool
    let pinned: Bool
    let palette: AerPalette
    let vertical: Bool
    let strongInk: Bool
    let photoSidebar: Bool
    let useSiteIcons: Bool
    let showActiveDomain: Bool
    let unreadCount: Int?
    let pressed: Bool
    let readingProgress: Double?
    let resourceState: TabResourceState
    let dimSleepingTabs: Bool
    let isVisible: Bool
    let activate: () -> Void
    let close: () -> Void
    let pin: () -> Void
    let returnToPinnedAddress: (() -> Void)?
    let canCopyLink: Bool
    let copyLink: () -> Void
    let canDuplicate: Bool
    let duplicate: () -> Void
    let canCloseOthers: Bool
    let closeOthers: () -> Void
    let canCloseToRight: Bool
    let closeToRight: () -> Void
    let targetSpaces: [BrowserSpace]
    let moveToSpace: (String) -> Void
    let rowHeight: CGFloat
    let shortcut: Int?
    let sleepMenu: (title: String, action: () -> Void)?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }
    @State private var hovered = false

    private var title: String { page.tabStripTitle(showDomain: false, paneCount: paneCount) }
    private var contentOpacity: Double { dimSleepingTabs && resourceState == .sleeping && !isVisible ? 0.55 : 1 }
    private var titleWeight: Font.Weight {
        if photoSidebar { return active ? .semibold : .medium }
        return active ? .medium : .regular
    }

    private var accessibilityValue: String {
        let info = TabHoverInfo(page: page, state: resourceState, isVisible: isVisible, paneCount: paneCount)
        guard let unreadCount else { return info.accessibilityValue }
        return info.accessibilityValue + ". " + AerL10n.format("Unread count: %@", String(unreadCount))
    }

    private var siteLetter: String {
        let host = page.url.displayHost
        let name = host.lowercased().hasPrefix("www.") ? host.dropFirst(4) : host[...]
        return String(name.prefix(1)).uppercased()
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: activate) {
                let iconOnly = (pinned && !vertical) || compact
                HStack(spacing: 0) {
                    siteIcon
                        .opacity(contentOpacity)
                        .overlay {
                            if let shortcut {
                                TabShortcutBadge(number: shortcut, palette: palette)
                                    .inspectTabsLayout("tab-number-" + page.id)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if shortcut == nil, let unreadCount {
                                Text(unreadCount > 99 ? "99+" : String(unreadCount))
                                    .font(.system(size: 8, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(palette.ink)
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 1)
                                    .background(palette.floating, in: Capsule())
                                    .overlay { Capsule().strokeBorder(palette.rule) }
                                    .fixedSize()
                                    .offset(x: 6, y: -4)
                                    .inspectTabsLayout("tab-unread-" + page.id)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.trailing, iconOnly ? 0 : 7)
                    HStack(spacing: 3) {
                        Text(page.tabStripTitle(showDomain: showActiveDomain && active && !hovered, paneCount: paneCount))
                            .font(.system(size: 11, weight: titleWeight))
                            .opacity(contentOpacity)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if paneCount > 1 {
                            Image(systemName: "rectangle.split.2x1").font(.system(size: 8))
                            Text("\(paneCount)").font(.system(size: 9, weight: .medium).monospacedDigit())
                        }
                    }
                    .frame(width: iconOnly ? 0 : nil)
                    .opacity(iconOnly ? 0 : 1)
                    .clipped()
                }
                .foregroundStyle(active || strongInk ? palette.ink : palette.subtle)
                .shadow(color: photoSidebar ? palette.canvas.opacity(0.85) : .clear, radius: 2, y: 1)
                .padding(.leading, iconOnly ? 0 : 10)
                .padding(.trailing, iconOnly ? 0 : 3)
                .frame(maxWidth: .infinity, alignment: iconOnly ? .center : .leading)
                .frame(height: rowHeight)
                .offset(y: pressed && !reduceMotion ? 1.5 : 0)
                .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: pressed)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AerL10n.format(pinned ? "Pinned tab: %@" : (active ? "Active tab: %@" : "Tab: %@"), title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(TabHoverInfo(page: page, state: resourceState, isVisible: isVisible).detail)
            .inspectTabsLayout((pinned ? "pinned-" : "tab-select-") + page.id)
            .tabCaptureTarget(page.id)

            if !pinned && !compact { Button(action: close) {
                AerIcon(.close)
                    .frame(width: 10, height: 10)
                    .foregroundStyle(palette.subtle)
                    .frame(width: 20, height: 20)
                    .frame(width: 25, height: rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 5, highlightInset: CGSize(width: 2.5, height: 6)))
            .opacity(active || hovered ? 1 : 0)
            .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
            .allowsHitTesting(active || hovered)
            .accessibilityHidden(!active && !hovered)
            .accessibilityLabel(AerL10n.format("Close tab: %@", title))
            .help(AerText.closePage)
            .inspectTabsLayout("tab-close-" + page.id)
            .tabMovingCloseTarget(page.id, enabled: active || hovered)
            .transition(.identity) }
        }
        .background {
            Group {
                if vertical {
                    SidebarTabHighlight(palette: palette, opacity: active ? 0.12 : hovered ? 0.06 : 0)
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.accent.opacity(hovered && !active ? 0.045 : 0))
                }
            }
            .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
        }
        .background(alignment: .leading) {
            if let readingProgress {
                RoundedRectangle(cornerRadius: 8).fill(palette.accent.opacity(0.20))
                    .scaleEffect(x: readingProgress, y: 1, anchor: .leading)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if pinned && paneCount > 1 {
                Text("\(paneCount)")
                    .font(.system(size: 8, weight: .semibold).monospacedDigit())
                    .foregroundStyle(active ? palette.accent : palette.ink)
                    .padding(.horizontal, 2)
                    .background(palette.floating, in: RoundedRectangle(cornerRadius: 3))
                    .offset(x: 1, y: 1)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .trailing) {
            if !active && !pinned && !vertical {
                RoundedRectangle(cornerRadius: 0.5)
                    .fill(palette.ink.opacity(0.23))
                    .frame(width: 1, height: 14)
                    .offset(x: 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovered = $0 }
        .contextMenu {
            Button(action: copyLink) {
                Label { Text(AerText.copyLink) } icon: { AerIcon(.copy).frame(width: 14, height: 14) }
            }
            .disabled(!canCopyLink)
            Button(AerL10n.string("Duplicate Tab"), action: duplicate)
                .disabled(!canDuplicate)
            if !targetSpaces.isEmpty {
                Menu(AerL10n.string("Move to Space")) {
                    ForEach(targetSpaces) { space in Button(space.name) { moveToSpace(space.id) } }
                }
            }
            if let sleepMenu { Button(sleepMenu.title, action: sleepMenu.action) }
            Divider()
            if let returnToPinnedAddress {
                Button(AerL10n.string(paneCount > 1 ? "Return to Original Addresses" : "Return to Original Address"),
                       action: returnToPinnedAddress)
            }
            Button(action: pin) {
                Label { Text(pinned ? AerText.unpinTab : AerText.pinTab) } icon: { AerIcon(pinned ? .pinFilled : .pin).frame(width: 14, height: 14) }
            }
            Button(action: close) {
                Label { Text(AerText.closePage) } icon: { AerIcon(.close).frame(width: 14, height: 14) }
            }
            Button(AerL10n.string("Close Other Tabs"), action: closeOthers)
                .disabled(!canCloseOthers)
            Button(AerL10n.string("Close Tabs to the Right"), action: closeToRight)
                .disabled(!canCloseToRight)
        }
    }

    @ViewBuilder private var siteIcon: some View {
        if useSiteIcons, let icon {
            Image(nsImage: icon).resizable().scaledToFit().frame(width: pinned ? 16 : 14, height: pinned ? 16 : 14)
        } else {
            ZStack {
                AerIcon(page.url.isEmpty ? .plus : .globe)
                    .opacity((pinned || !useSiteIcons) && !page.url.isEmpty ? 0 : 1)
                Text(siteLetter)
                    .font(.system(size: 13, weight: .medium))
                    .opacity((pinned || !useSiteIcons) && !page.url.isEmpty ? 1 : 0)
            }
            .frame(width: pinned ? 16 : 14, height: pinned ? 16 : 14)
            .foregroundStyle(active ? palette.accent : palette.subtle)
        }
    }
}

extension PageRecord {
    func tabStripTitle(showDomain: Bool, paneCount: Int) -> String {
        if showDomain, let url = URL(string: url), !url.isFileURL, let host = url.host, !host.isEmpty {
            return host
        }
        if paneCount == 1 && url.isEmpty { return AerText.newPage }
        let title = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? (url.isEmpty ? AerText.newPage : url.displayHost) : title
    }

    var leadingUnreadCount: Int? {
        let title = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.first == "(", let end = title.firstIndex(of: ")") else { return nil }
        let digits = title[title.index(after: title.startIndex)..<end]
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let count = Int(digits), count > 0 else { return nil }
        return count
    }
}

private struct SidebarTabHighlight: View {
    let palette: AerPalette
    let opacity: Double

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(LinearGradient(colors: [palette.ink.opacity(opacity), palette.ink.opacity(opacity * 0.42)],
                                 startPoint: .top, endPoint: .bottom))
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.12),
                                       .init(color: .white, location: 0.88), .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .allowsHitTesting(false)
    }
}

private struct TabShortcutBadge: View {
    let number: Int
    let palette: AerPalette

    var body: some View {
        Text("\(number)")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(palette.ink)
            .frame(width: 17, height: 17)
            .background(palette.floating, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(palette.rule))
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

private struct TabSelectionAnchorKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// One paint layer per native scroll group moves independently of the actual
/// buttons. Its interpolated body never changes native hit targets or pages.
private struct TabSelectionHighlight: View, Animatable {
    var frame: CGRect
    let pinned: Bool
    let palette: AerPalette

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(frame.origin.x, frame.origin.y), .init(frame.width, frame.height)) }
        set {
            frame = CGRect(x: newValue.first.first, y: newValue.first.second,
                           width: newValue.second.first, height: newValue.second.second)
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: pinned ? .circular : .continuous)
            .fill(palette.accent.opacity(pinned ? 0.10 : 0.09))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: pinned ? .circular : .continuous)
                    .strokeBorder(palette.accent.opacity(pinned ? 0.52 : 0.42), lineWidth: 1)
            }
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
            .transaction { $0.animation = nil }
    }
}
