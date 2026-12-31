import AppKit
import SwiftUI

enum TabEntranceMotion {
    static let slide = Animation.timingCurve(0.22, 0.66, 0.32, 1, duration: 0.24)

    // The new slot starts just beyond the old row. Its selection follows
    // the same bounds anchor, so only the slot needs a transition.
    static func fromRight(_ width: CGFloat) -> AnyTransition {
        .asymmetric(insertion: .offset(x: width + 4).animation(slide), removal: .identity)
    }

    static let animation = Animation.spring(response: 0.30, dampingFraction: 0.92)

    static var reveal: AnyTransition {
        .opacity.combined(with: .offset(y: 5)).animation(animation)
    }
}

enum TopTabBackdrop: Equatable {
    case standard, lightSite, darkSite, darkWallpaper

    init(site: Bool, wallpaper: Bool, scheme: ColorScheme) {
        if wallpaper && scheme == .dark { self = .darkWallpaper }
        else if site { self = scheme == .light ? .lightSite : .darkSite }
        else { self = .standard }
    }

    var rowOpacity: Double {
        switch self {
        case .lightSite: return 0.095
        case .darkSite: return 0.075
        default: return 0
        }
    }
}

// Keep the contrast treatment on glyphs so the glass and its reflection stay intact.
private struct GlassTabTitle: ViewModifier {
    let strongInk: Bool
    let selected: Bool
    @Environment(\.topTabBackdrop) private var backdrop

    func body(content: Content) -> some View {
        if strongInk && (backdrop == .lightSite || backdrop == .darkSite) {
            let dark = backdrop == .darkSite
            content
                .fontWeight(selected ? .semibold : .medium)
                .foregroundStyle(dark ? Color.white : Color.black)
                .shadow(color: dark ? .black.opacity(0.85) : .white.opacity(0.65), radius: 1)
        } else {
            content
        }
    }
}

private struct TopTabBackdropKey: EnvironmentKey {
    static let defaultValue = TopTabBackdrop.standard
}

private extension EnvironmentValues {
    var topTabBackdrop: TopTabBackdrop {
        get { self[TopTabBackdropKey.self] }
        set { self[TopTabBackdropKey.self] = newValue }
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
    var backdrop: TopTabBackdrop = .standard
    var glass = AerGlass(strength: 0, frosted: false)
    var layout: TabLayout = .top
    var sidebarWidth: CGFloat?
    var strongInk = false
    var onPhoto = false
    @State private var shortcutsRevealed = false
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
        let holdingCommand = model.preferences.appearance.showTabNumbers && model.commandKeyDown && model.canSwitchPages
        let shortcuts = holdingCommand && shortcutsRevealed ? model.tabShortcutNumbers : [:]
        Group {
            if layout.isVertical {
                sidebar(shortcuts: shortcuts)
            } else {
                horizontalStrip(shortcuts: shortcuts)
            }
        }
        .task(id: holdingCommand) {
            shortcutsRevealed = false
            guard holdingCommand else { return }
            // Short Command chords should leave site icons undisturbed.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            shortcutsRevealed = true
        }
    }

    private var rowSurface: some View {
        Color.clear.frame(height: rowHeight)
            .modifier(TopTabRowSurface(palette: palette, glass: glass,
                                       translucentBackground: translucentBackground))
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
            let selectedID = model.selectedTabID
            let dividers: Set<TabStripSlot.ID> = onPhoto ? [] : Set(zip(pages, pages.dropFirst()).compactMap { left, right -> TabStripSlot.ID? in
                guard let first = left.page, let second = right.page,
                      first.id != selectedID, second.id != selectedID else { return nil }
                return left.id
            })
            let count = pages.count
            let gaps = CGFloat(max(0, pins.count + count - 1)) * 4
            let available = max(0, rowWidth - CGFloat(pins.count) * 32 - gaps - (hasOverflow ? 36 : 0))
            let equalWidth = count > 0 ? available / CGFloat(count) : 0
            // Share the whole row. When the title and close button no longer fit,
            // give the selection extra room without shrinking any icon below 32pt.
            let remainingCount = CGFloat(max(0, count - 1))
            let activeRoom = max(0, available - remainingCount * 32)
            let activeWidth = min(max(88, equalWidth), activeRoom)
            let inactiveWidth = activeOrdinary && count > 1
                ? (available - activeWidth) / remainingCount : equalWidth
            let pinMembership = Set(model.topLevelPages.filter(\.pinned).map(\.id))
            let transfersPin = pinMembership != renderedPinMembership
            let slidesIn = animatesEntrance && model.lastNewTabID == model.selectedTabID &&
                pages.last?.page?.id == model.selectedTabID && !hasOverflow && utilityTabs.isEmpty
            let animation: Animation? = transfersPin && !reduceMotion
                ? .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.28) : rowAnimation
            HStack(spacing: 4) {
                ForEach(allSlots.filter { visibleIDs.contains($0.id) }) { slot in
                    let shortcut = slot.page.flatMap { shortcuts[$0.id] }
                    tabSlot(slot, pinnedGap: allPins.contains { $0.page == nil },
                            activeWidth: activeWidth, inactiveWidth: inactiveWidth, slidesIn: slidesIn, shortcut: shortcut)
                        .overlay(alignment: .trailing) {
                            if dividers.contains(slot.id), let page = slot.page {
                                RoundedRectangle(cornerRadius: 0.5)
                                    .fill(palette.ink.opacity(0.23))
                                    .frame(width: 1, height: 14)
                                    .inspectTabsLayout("tab-divider-" + page.id)
                                    .offset(x: 2)
                                    .allowsHitTesting(false)
                            }
                        }
                }
                if hasOverflow {
                    overflowMenu
                }
                ForEach(utilityTabs, id: \.self) { tab in
                    utilityTab(tab, width: utilityTabWidth(tab), shortcut: shortcuts[tab.rawValue])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: rowHeight)
            .backgroundPreferenceValue(TabSelectionAnchorKey.self) { anchors in
                selectionBackground(anchors, pinned: pinMembership.contains(model.activeTabID))
            }
            .clipped()
            .background {
                HStack(spacing: 4) {
                    ForEach(pins) { _ in
                        rowSurface.frame(width: 32)
                    }
                    if !pages.isEmpty || hasOverflow || !utilityTabs.isEmpty {
                        rowSurface
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
            }
            .environment(\.topTabBackdrop, backdrop)
            .frame(height: density.stripHeight, alignment: .top)
            .background {
                GeometryReader { viewport in
                    Color.clear.preference(key: TabViewportsKey.self,
                        value: [true: viewport.frame(in: .named("aer-tabs")), false: viewport.frame(in: .named("aer-tabs"))])
                }
            }
            .animation(slidesIn ? TabEntranceMotion.slide : nil, value: model.lastNewTabID)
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
                    .backgroundPreferenceValue(TabSelectionAnchorKey.self) { anchors in
                        selectionBackground(anchors, pinned: false)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .animation(rowAnimation, value: dragState.insertion)
                    .animation(animation, value: pins.map(\.id))
                    .animation(animation, value: pages.map(\.id))
                    .animation(animation, value: pinMembership)
                }
                .scrollIndicators(layout == .icons ? .never : .automatic)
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
                                      inactiveWidth: CGFloat, slidesIn: Bool, shortcut: Int?) -> some View {
        let pinned = slot.page?.pinned ?? pinnedGap
        let selected = slot.page?.id == model.selectedTabID
        let width: CGFloat = pinned ? 32 : (selected ? activeWidth : inactiveWidth)
        if let page = slot.page {
            tab(page, width: width, compact: width <= 54 && !selected, shortcut: shortcut)
                .transition(slidesIn && selected ? TabEntranceMotion.fromRight(width) : slotTransition)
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
                        .overlay(alignment: .topTrailing) {
                            if let shortcut { TabShortcutBadge(number: shortcut, palette: palette).offset(x: 5, y: -4) }
                        }
                    if layout != .icons {
                        Text(title).font(.system(size: 11, weight: selected ? (layout.isVertical ? .semibold : .medium) : .regular))
                            .modifier(GlassTabTitle(strongInk: strongInk, selected: selected))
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
        .foregroundStyle(selected || strongInk ? palette.ink : palette.subtle)
        .shadow(color: onPhoto ? palette.canvas.opacity(0.85) : .clear, radius: 2, y: 1)
        .frame(width: width, height: rowHeight)
        .background {
            if !layout.isVertical {
                TopTabSelection(palette: palette)
                    .opacity(selected ? 1 : 0)
            }
        }
        .contextMenu { Button(AerText.closePage, action: close) }
        .inspectTabsLayout(layoutID)
        .anchorPreference(key: TabSelectionAnchorKey.self, value: .bounds) { layout.isVertical ? [tab.rawValue: $0] : [:] }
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
            return (AerL10n.string(staysAwake ? "Allow automatic sleep for this site" : "Exclude site from automatic sleep"), {
                model.setTabSleepException(site, keepsAwake: !staysAwake)
            })
        }
        let pair: [SplitTabMember] = paneCount == 2 ? (model.tabOverviewSplitLayout(for: page.id)?.pageIDs ?? []).compactMap { id in
            guard let member = model.pages.first(where: { $0.id == id }) else { return nil }
            return SplitTabMember(page: member, icon: model.pageIcons[id], focused: id == model.tabFocusedPageID(page.id))
        } : []
        return TabStripItem(page: page, icon: model.tabIcon(page.id), paneCount: paneCount,
                     pair: pair, animatesFeedback: animatesEntrance, selectPane: { model.activatePage($0) },
                     active: page.id == model.selectedTabID, compact: compact, slotWidth: width, pinned: page.pinned, palette: palette,
                     vertical: layout.isVertical, strongInk: strongInk, onPhoto: onPhoto,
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
                     moveToSpace: { model.moveTab(page.id, to: $0) }, rowHeight: rowHeight, shortcut: shortcut,
                     sleepMenu: sleepMenu, canSleepBackgroundTabs: model.hasLoadedBackgroundTabs && !model.puttingTabsToSleep,
                     sleepBackgroundTabs: { Task { await model.sleepInactivePages(manually: true) } })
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
                TabSelectionHighlight(frame: geometry[anchor], pinned: pinned, vertical: layout.isVertical, palette: palette)
                    .animation(animatesEntrance ? .timingCurve(0.2, 0.8, 0.25, 1, duration: 0.14) : nil, value: id)
                    .id(model.lastNewTabID)
                    .transition(.identity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

}

struct TabRowPreview: View {
    let palette: AerPalette
    let glass: AerGlass

    var body: some View {
        HStack(spacing: 4) {
            previewTab("Active tab", active: true)
            previewTab("Website", active: false)
        }
        .modifier(TopTabRowSurface(palette: palette, glass: glass, translucentBackground: false))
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
                    TabSelectionHighlight(frame: CGRect(origin: .zero, size: geometry.size), pinned: false, vertical: false, palette: palette)
                }
            }
        }
    }
}

// Keep the moving selection inside the row's glass without adding a second blur.
private struct TopTabSelection: View {
    static let inset: CGFloat = 2
    let palette: AerPalette
    var pinned = false
    @Environment(\.colorSchemeContrast) private var contrast

    @Environment(\.topTabBackdrop) private var backdrop

    private var fill: LinearGradient {
        let colors: [Color]
        switch backdrop {
        case .lightSite:
            colors = [.white.opacity(0.98), .white.opacity(0.86)]
        case .darkWallpaper:
            colors = [palette.floating.opacity(0.76), palette.canvas.opacity(0.84)]
        case .darkSite:
            colors = [.white.opacity(0.19), .white.opacity(0.13)]
        case .standard:
            colors = [palette.accent.opacity(pinned ? 0.12 : 0.10),
                      palette.accent.opacity(pinned ? 0.22 : 0.18)]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }

    var body: some View {
        let shape = Capsule(style: .circular)
        let edge = contrast == .increased ? 0.65 : (backdrop == .lightSite ? 0.15 : 0.22)
        shape.fill(fill)
            .overlay { shape.strokeBorder(palette.ink.opacity(edge), lineWidth: contrast == .increased ? 1 : 0.5) }
            .shadow(color: backdrop == .lightSite ? .black.opacity(0.16) : palette.shadow, radius: 1.5, y: 1)
            .padding(Self.inset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct TopTabRowSurface: ViewModifier {
    let palette: AerPalette
    let glass: AerGlass
    let translucentBackground: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @Environment(\.topTabBackdrop) private var backdrop

    func body(content: Content) -> some View {
        let shape = Capsule(style: .circular)
        return material(content.background {
            let onGlass = glass.strength > 0 && !reduceTransparency
            let fill = onGlass && backdrop == .darkSite ? Color.black.opacity(0.25 * glass.transmission)
                : palette.ink.opacity(backdrop.rowOpacity)
            shape.fill(fill)
                .allowsHitTesting(false)
        }, shape: shape)
        .overlay {
            shape.strokeBorder(palette.ink.opacity(backdrop.rowOpacity > 0 ? 0.15 : 0), lineWidth: 0.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func material(_ content: some View, shape: Capsule) -> some View {
        if glass.strength > 0, !reduceTransparency, #available(macOS 26.0, *) {
            content.modifier(AerGlassTint(shape: shape, color: palette.floating, opacity: 0.82 * (1 - glass.transmission)))
        } else {
            content.background {
                Group {
                    if !reduceTransparency && (glass.strength > 0 || translucentBackground) {
                        shape.fill(glass.strength > 0 ? glass.fallback : .regularMaterial)
                            .id(glass.frosted).transition(.opacity)
                            .overlay { shape.strokeBorder(palette.rule.opacity(0.75), lineWidth: 0.5) }
                    } else {
                        shape.fill(palette.ink.opacity(backdrop.rowOpacity > 0 ? 0 : 0.07))
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct SplitTabMember: Identifiable {
    let page: PageRecord
    let icon: NSImage?
    let focused: Bool
    var id: String { page.id }
}

@MainActor private struct TabStripItem: View {
    let page: PageRecord
    let icon: NSImage?
    let paneCount: Int
    let pair: [SplitTabMember]
    let animatesFeedback: Bool
    let selectPane: (String) -> Void
    let active: Bool
    let compact: Bool
    let slotWidth: CGFloat
    let pinned: Bool
    let palette: AerPalette
    let vertical: Bool
    let strongInk: Bool
    let onPhoto: Bool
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
    let canSleepBackgroundTabs: Bool
    let sleepBackgroundTabs: () -> Void
    @State private var hovered = false
    private var hoverFeedback: Animation? {
        guard animatesFeedback else { return nil }
        return .easeOut(duration: hovered ? 0.11 : 0.16)
    }
    private var pressFeedback: Animation? {
        guard animatesFeedback else { return nil }
        return pressed ? .easeOut(duration: 0.065) : .spring(response: 0.24, dampingFraction: 0.83)
    }

    private var title: String { page.tabStripTitle(showDomain: false, paneCount: paneCount) }
    private var contentOpacity: Double { dimSleepingTabs && resourceState == .sleeping && !isVisible ? 0.55 : 1 }
    private var titleWeight: Font.Weight {
        if vertical && active { return .semibold }
        if onPhoto { return .medium }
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
        let hasClose = !pinned && !compact && (vertical || active || slotWidth >= 96)
        let iconOnly = (pinned && !vertical) || compact
        let titleVisibility = vertical || active ? 1.0 : min(1, max(0, (slotWidth - 54) / 22))
        // Release the close button's space gradually as background tabs shrink.
        let reserve = min(1, max(0, (slotWidth - 72) / 24))
        let leading: CGFloat = vertical ? 10 : (hasClose ? min(28, max(9, slotWidth - 94)) : 6 + 3 * reserve)
        let trailing: CGFloat = vertical ? (hasClose && (active || hovered) ? 3 : 9) : (hasClose ? 3 : 6 + 22 * reserve)
        HStack(spacing: 0) {
            Group {
                if pair.count == 2 {
                    splitLabel(iconOnly: iconOnly, hasClose: hasClose)
                        .transition(animatesFeedback ? .opacity.combined(with: .scale(scale: 0.96)) : .identity)
                } else {
                    ordinaryLabel(iconOnly: iconOnly, titleVisibility: titleVisibility, leading: leading, trailing: trailing)
                        .transition(animatesFeedback ? .opacity : .identity)
                }
            }
            .animation(animatesFeedback ? .easeInOut(duration: 0.18) : nil, value: pair.map(\.id))
            .inspectTabsLayout((pinned ? "pinned-" : "tab-select-") + page.id)
            .tabCaptureTarget(page.id)

            if hasClose { Button(action: close) {
                AerIcon(.close)
                    .frame(width: 10, height: 10)
                    .animation(hoverFeedback) {
                        $0.scaleEffect(animatesFeedback && !vertical && !active && !hovered ? 0.78 : 1)
                    }
                    .foregroundStyle(palette.subtle)
                    .frame(width: 20, height: 20)
                    .frame(width: 25, height: rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: vertical ? 5 : 10, highlightInset: CGSize(width: 2.5, height: 6)))
            .opacity(active || hovered ? 1 : 0)
            .animation(hoverFeedback, value: hovered)
            .allowsHitTesting(active || hovered)
            .accessibilityHidden(!active && !hovered)
            .accessibilityLabel(AerL10n.format("Close tab: %@", title))
            .help(AerText.closePage)
            .inspectTabsLayout("tab-close-" + page.id)
            .tabMovingCloseTarget(page.id, enabled: active || hovered)
            .frame(width: vertical && !active && !hovered ? 0 : nil)
            .transition(.identity) }
        }
        .background {
            Group {
                if vertical {
                    SidebarTabHighlight(palette: palette, selected: false, hovered: hovered && !active)
                } else {
                    Capsule(style: .circular).inset(by: TopTabSelection.inset)
                        .fill(palette.ink.opacity(hovered && !active ? 0.065 : 0))
                }
            }
            .animation(hoverFeedback, value: hovered)
        }
        .background(alignment: .leading) {
            if let readingProgress {
                Group {
                    if vertical {
                        RoundedRectangle(cornerRadius: 8).fill(palette.accent.opacity(0.20))
                            .scaleEffect(x: readingProgress, y: 1, anchor: .leading)
                    } else {
                        Rectangle().fill(palette.accent.opacity(0.20))
                            .scaleEffect(x: readingProgress, y: 1, anchor: .leading)
                            .clipShape(Capsule(style: .circular).inset(by: TopTabSelection.inset))
                    }
                }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if pinned && paneCount > 2 {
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
            Button(AerL10n.string("Sleep All Background Tabs"), action: sleepBackgroundTabs)
                .disabled(!canSleepBackgroundTabs)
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

    @ViewBuilder private var tabBadge: some View {
        if let shortcut {
            TabShortcutBadge(number: shortcut, palette: palette)
                .inspectTabsLayout("tab-number-" + page.id)
                .offset(x: 5, y: -4)
        } else if let unreadCount {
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

    private func splitLabel(iconOnly: Bool, hasClose: Bool) -> some View {
        let available = slotWidth - (hasClose ? 25 : 0)
        let labels = !iconOnly && available >= 100
        let size: CGFloat = available < 44 ? 10 : (labels && vertical ? 16 : 13)
        return HStack(spacing: 0) {
            ForEach(pair) { member in
                let selected = active && member.focused
                let name = member.page.tabStripTitle(showDomain: selected && showActiveDomain && !hovered, paneCount: 1)
                Button { selectPane(member.id) } label: {
                    HStack(spacing: 5) {
                        Group {
                            if useSiteIcons, let icon = member.icon {
                                Image(nsImage: icon).resizable().scaledToFit()
                            } else {
                                let host = member.page.url.displayHost
                                let initial = (host.isEmpty ? name : host).prefix(1).uppercased()
                                Text(initial)
                                    .font(.system(size: size * 0.8, weight: .semibold))
                                    .background { RoundedRectangle(cornerRadius: 3).fill(palette.ink.opacity(0.08)).frame(width: size, height: size) }
                            }
                        }
                        .frame(width: size, height: size)
                        .overlay(alignment: .topTrailing) {
                            if member.id == pair.first?.id { tabBadge }
                        }
                        if labels {
                            Text(name)
                                .font(.system(size: vertical ? 12 : 11, weight: selected ? .semibold : .regular))
                                .modifier(GlassTabTitle(strongInk: strongInk, selected: selected))
                                .lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, labels ? 6 : 0)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .frame(height: rowHeight)
                    .contentShape(Rectangle())
                    .foregroundStyle(selected || strongInk ? palette.ink : palette.subtle)
                    .background {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(palette.ink.opacity(selected ? 0.09 : 0))
                            .padding(.horizontal, 2).padding(.vertical, 4)
                    }
                    .animation(animatesFeedback ? .easeOut(duration: 0.14) : nil, value: selected)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(name)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .inspectTabsLayout("tab-pane-" + member.id)
            }
        }
        .opacity(contentOpacity)
        .shadow(color: onPhoto ? palette.canvas.opacity(0.85) : .clear, radius: 2, y: 1)
        .offset(y: pressed && animatesFeedback ? 1 : 0)
        .animation(pressFeedback, value: pressed)
    }

    private func ordinaryLabel(iconOnly: Bool, titleVisibility: CGFloat, leading: CGFloat, trailing: CGFloat) -> some View {
        Button(action: activate) {
            HStack(spacing: 0) {
                siteIcon
                    .inspectTabsLayout("tab-icon-" + page.id)
                    .opacity(contentOpacity)
                    .overlay(alignment: .topTrailing) { tabBadge }
                    .padding(.trailing, iconOnly ? 0 : 7 * titleVisibility)
                HStack(spacing: 3) {
                    Text(page.tabStripTitle(showDomain: showActiveDomain && active && !hovered, paneCount: paneCount))
                        .font(.system(size: vertical ? 12 : 11, weight: titleWeight))
                        .inspectTabsLayout("tab-title-" + page.id)
                        .opacity(contentOpacity)
                        .modifier(GlassTabTitle(strongInk: strongInk, selected: active))
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: vertical ? .infinity : nil, alignment: .leading)
                    if paneCount > 1 {
                        Image(systemName: "rectangle.split.2x1").font(.system(size: 8))
                        Text("\(paneCount)").font(.system(size: 9, weight: .medium).monospacedDigit())
                    }
                }
                .frame(width: iconOnly ? 0 : nil)
                .opacity(iconOnly ? 0 : titleVisibility)
                .clipped()
            }
            .foregroundStyle(active || strongInk ? palette.ink : palette.subtle)
            .shadow(color: onPhoto ? palette.canvas.opacity(0.85) : .clear, radius: 2, y: 1)
            .padding(.leading, iconOnly ? 0 : leading)
            .padding(.trailing, iconOnly ? 0 : trailing)
            .frame(maxWidth: .infinity, alignment: vertical && !iconOnly ? .leading : .center)
            .frame(height: rowHeight)
            .offset(y: pressed && animatesFeedback ? 1 : 0)
            .animation(pressFeedback, value: pressed)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AerL10n.format(pinned ? "Pinned tab: %@" : (active ? "Active tab: %@" : "Tab: %@"), title))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(TabHoverInfo(page: page, state: resourceState, isVisible: isVisible).detail)
    }

    @ViewBuilder private var siteIcon: some View {
        if vertical && page.url.isEmpty {
            // Keep titles and shortcut badges aligned with the other sidebar rows.
            Color.clear.frame(width: 16, height: 16)
                .overlay {
                    if compact { Image(systemName: "rectangle").font(.system(size: 13)) }
                }
                .accessibilityHidden(true)
        } else if useSiteIcons, let icon {
            Image(nsImage: icon).resizable().scaledToFit().frame(width: vertical || pinned ? 16 : 14, height: vertical || pinned ? 16 : 14)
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

struct SidebarTabHighlight: View {
    let palette: AerPalette
    let selected: Bool
    var hovered = false
    var cornerRadius: CGFloat = 10

    var body: some View {
        let opacity = selected ? 0.17 : hovered ? 0.06 : 0
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(LinearGradient(colors: [palette.ink.opacity(opacity * 1.25), palette.ink.opacity(opacity * 0.75)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                shape.strokeBorder(palette.ink.opacity(selected ? 0.23 : 0), lineWidth: 0.75)
            }
            .allowsHitTesting(false)
    }
}

private struct TabShortcutBadge: View {
    let number: Int
    let palette: AerPalette

    var body: some View {
        Text("\(number)")
            .font(.system(size: 8, weight: .semibold).monospacedDigit())
            .foregroundStyle(palette.ink)
            .frame(width: 11, height: 11)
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
    let vertical: Bool
    let palette: AerPalette

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(frame.origin.x, frame.origin.y), .init(frame.width, frame.height)) }
        set {
            frame = CGRect(x: newValue.first.first, y: newValue.first.second,
                           width: newValue.second.first, height: newValue.second.second)
        }
    }

    var body: some View {
        Group {
            if vertical {
                SidebarTabHighlight(palette: palette, selected: true)
            } else {
                TopTabSelection(palette: palette, pinned: pinned)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .inspectTabsLayout("tab-selection")
        .position(x: frame.midX, y: frame.midY)
        .transaction { $0.animation = nil }
    }
}
