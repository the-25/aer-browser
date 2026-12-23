import AppKit
import Combine
import SwiftUI
import WebKit

@MainActor
private struct BrowserImportTabView: View {
    let model: BrowserModel
    let palette: AerPalette
    @StateObject private var session = BrowserImportSession(automaticallyImportProfiles: true)

    var body: some View {
        BrowserImportStage(palette: palette) {
            BrowserImportView(model: model, session: session, palette: palette)
        }
        .padding(16)
        .background(palette.canvas)
        .onChange(of: session.importing) { _, applying in model.isImportTabApplying = applying }
        .onDisappear {
            session.resetReview()
            model.isImportTabApplying = false
        }
    }
}

@MainActor
struct BrowserRootView: View {
    private enum SiteInformationLocation { case menu, address }

    struct UpdateControl {
        enum Phase: Equatable {
            case ready, downloading(Int), verifying, installing, restarting

            var step: Int {
                switch self {
                case .ready: return 0
                case .downloading: return 1
                case .verifying: return 2
                case .installing: return 3
                case .restarting: return 4
                }
            }

            var isCancellable: Bool {
                switch self {
                case .downloading, .verifying: return true
                case .ready, .installing, .restarting: return false
                }
            }
        }

        @MainActor final class Status: ObservableObject {
            @Published var phase: Phase?
        }

        let status: Status
        let action: () -> Void
        let cancel: () -> Void
    }

    @ObservedObject var model: BrowserModel
    var settings: SettingsRootView? = nil
    var updateControl: UpdateControl? = nil
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var powerLimitsMotion = Self.systemLimitsMotion
    @State private var showingSpacesMenu = false
    @State private var showingSpaceAppearance = false
    @State private var newSpaceName = ""
    @State private var editingSpaceID: String?
    @State private var spaceToRemove: BrowserSpace?
    @State private var newSpaceSymbol = "square.stack.3d.up.fill"
    @State private var newSpaceColor = 0
    @State private var useSpaceColor = false
    @State private var spaceTransitionOffset: CGFloat = 0
    @State private var spaceTransitionImage: NSImage?
    @State private var spaceTransitionOpacity = 0.0
    @State private var spaceTransitionToken = 0
    @State private var spaceDirection: CGFloat = 1
    @State private var spaceTabsVisible = true
    private let spaceColors = SpaceMarkers.colors
    private let spaceSymbols = SpaceMarkers.symbols
    @State private var selectedResult: String?
    @State private var hoveredResult: String?
    @State private var addressFocused = false
    @State private var draftHomeInk: HomeInk?
    @State private var toolbarAddressSlot: CGRect = .zero
    @State private var toolbarSettledDocking: Bool?
    @State private var toolbarCompositorRunning = false
    @State private var openSettingsAfterGuide = false
    @State private var sidebarWidthDraft: CGFloat?
    @State private var fieldSessionToken = 0
    @State private var bookmarksPresented = false
    @State private var siteInformationLocation: SiteInformationLocation?
    @State private var siteDataAlert: BrowserModel.SiteDataScope.ClearTarget?
    @StateObject private var importSession = BrowserImportSession(automaticallyImportProfiles: true)
    @StateObject private var tabDrag = TabDragState()
    @StateObject private var tabHover = TabHoverState()
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    @StateObject private var overviewSnapshots = TabOverviewSnapshots()
    @StateObject private var overviewArrangement = TabOverviewArrangement()
    @State private var overviewItems: [TabOverviewItem] = []
    @State private var overviewFocusedID = ""
    @State private var overviewContentBounds: CGRect = .zero
    @State private var overviewLastContentSize = CGSize(width: 1000, height: 650)
    @State private var overviewCanvasSize: CGSize = .zero
    @State private var overviewWallpaper: NSImage?
    @State private var overviewWallpaperRenderedKey: OverviewWallpaperKey?
    @State private var overviewProgress: CGFloat = 0
    @State private var overviewHoveredID: String?
    @State private var overviewReverseID: String?
    @State private var overviewSettling = false
    @State private var overviewOpenAfterMount = false
    @State private var overviewPinchBeforeMount: CGFloat?
    @State private var overviewRevision = 0
    @State private var overviewCaptureTask: Task<Void, Never>?
    #endif

    private var showsTabOverview: Bool {
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        !overviewItems.isEmpty
        #else
        false
        #endif
    }

    private var toolbarHeight: CGFloat { 56 }
    private var appearance: BrowserAppearance { model.preferences.appearance }
    private var glassStrength: Double { reduceTransparency ? 0 : Double(appearance.glassStrength) / 100 }
    private var usesGlass: Bool { glassStrength > 0 }
    private var toolbarInteraction: AerToolbarInteraction {
        AerToolbarInteraction(animates: appearance.interfaceAnimations && !reduceMotion,
                              opaqueHighlight: reduceTransparency)
    }
    private static var systemLimitsMotion: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }
    private var reduceMotion: Bool { systemReduceMotion || (appearance.savePower && powerLimitsMotion) }
    private var customizesNewTab: Bool {
        model.isNewPage && !model.isPrivate && !model.isUtilityTabSelected && model.splitLayout == nil
    }
    private func showsConfiguredToolbarItem(_ item: HomeChromeItem) -> Bool {
        guard !model.isPrivate, !model.isUtilityTabSelected else { return true }
        return appearance.isToolbarItemEnabled(item)
    }
    private var showsNavigation: Bool {
        showsConfiguredToolbarItem(.back) || showsConfiguredToolbarItem(.forward) || showsConfiguredToolbarItem(.reload)
    }
    private var showsBookmarksButton: Bool { !model.isPrivate && (showsConfiguredToolbarItem(.bookmarks) || bookmarksPresented) }
    private var showsDownloadsButton: Bool { showsConfiguredToolbarItem(.downloads) || model.panel == .downloads }
    private var showsToolbarActions: Bool {
        showsBookmarksButton || showsDownloadsButton || showsConfiguredToolbarItem(.newTab) || showsConfiguredToolbarItem(.menu)
    }
    private var showsSpacesButton: Bool { model.hasCustomSpaces && showsConfiguredToolbarItem(.spaces) }
    private var showsToolbar: Bool {
        // Websites keep their header and address/update affordances even if all buttons are hidden.
        !model.isNewPage || showsNavigation || showsSpacesButton || showsToolbarActions ||
            (!model.isPrivate && model.hasInstalledExtensions)
    }
    private var centersHomeField: Bool {
        customizesNewTab && !appearance.showHomeLogo && !showsToolbar && !showsTabStrip && !showsBookmarksBar
    }
    private var showsTabStrip: Bool {
        showsConfiguredToolbarItem(.tabs) && (appearance.alwaysShowTabs || appearance.tabLayout.isVertical ||
            model.selectableTabCount > 1 || !model.pinnedPages.isEmpty ||
            model.topLevelPages.contains { model.tabPaneCount($0.id) > 1 })
    }
    private var showsTopTabs: Bool { showsTabStrip && appearance.tabLayout == .top }
    private var canDockToolbar: Bool { showsTabStrip && appearance.tabLayout.hasResizableSidebar }
    private var docksToolbar: Bool { canDockToolbar && appearance.docksToolbarButtons }
    private var showsBookmarksBar: Bool { !model.isPrivate && appearance.isToolbarItemEnabled(.bookmarksBar) }
    private func sidebarWidth(in size: CGSize) -> CGFloat {
        guard showsTabStrip, appearance.tabLayout.isVertical else { return 0 }
        let layout = appearance.tabLayout
        guard layout.hasResizableSidebar else { return layout.sidebarWidth }
        let preferred = sidebarWidthDraft ?? appearance.tabSidebarWidth.map { CGFloat($0) } ?? layout.sidebarWidth
        return min(TabSidebarWidth.maximum(in: size.width), max(CGFloat(TabSidebarWidth.minimum), preferred))
    }
    private var pageCardInset: CGFloat {
        showsTabStrip && appearance.tabLayout.isVertical && !model.isNewPage && !model.isUtilityTabSelected ? 10 : 0
    }
    private var topTabHeight: CGFloat { showsTopTabs ? appearance.tabDensity.stripHeight : 0 }
    private var headerHeight: CGFloat {
        (showsToolbar ? toolbarHeight : 0) + topTabHeight + (showsBookmarksBar ? BrowserBookmarksBar.height : 0)
    }
    private var layoutAnimation: Animation? {
        AerControlMotion.pageLayout(reduceMotion: reduceMotion)
    }

    private var preferredScheme: ColorScheme? { model.isPrivate ? .dark : nil }

    private var palette: AerPalette {
        AerPalette(preferredScheme ?? systemScheme, isPrivate: model.isPrivate, neutral: true)
    }
    private var homeBackground: HomeBackground {
        HomeBackground.selected(in: model.preferences)
    }
    private var homeArtwork: some View {
        Group {
            if homeBackground.colorMode != .preset {
                HomeColorPreviewLayer(preview: model.homeColorPreview, stored: appearance.homeColors) {
                    homeArtworkSurface($0)
                }
            } else {
                homeArtworkSurface(appearance.homeColors)
            }
        }
            .id(homeBackground)
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.38), value: homeBackground)
            .allowsHitTesting(false)
    }
    private func homeArtworkSurface(_ colors: HomeBackgroundColors) -> some View {
        HomeBackgroundView(background: homeBackground, palette: palette,
                           dark: (preferredScheme ?? systemScheme) == .dark,
                           customImage: model.customHomeImage, customColors: colors)
    }

    private struct HomeInk: Equatable {
        let chrome: ColorScheme?
        let search: ColorScheme?
    }

    private func homeInk(_ colors: HomeBackgroundColors) -> HomeInk {
        let fraction: CGFloat = colors.direction == .vertical ? 0 : colors.direction == .horizontal ? 0.5 : 0.25
        return HomeInk(chrome: homeBackground.colorScheme(for: colors, at: fraction),
                       search: homeBackground.colorScheme(for: colors, at: 0.5))
    }

    private func updateDraftHomeInk(_ draft: HomeBackgroundColors?) {
        var next: HomeInk?
        if showsCustomHomeColors, !model.isUtilityTabSelected,
           let draft, draft.mode == appearance.homeColors.mode {
            let candidate = homeInk(draft)
            if candidate != homeInk(appearance.homeColors) { next = candidate }
        }
        // Only an actual contrast threshold crossing should wake the whole
        // chrome; live color rendering stays inside the wallpaper otherwise.
        if draftHomeInk != next { draftHomeInk = next }
    }

    private var showsCustomHomeImage: Bool {
        model.isNewPage && !model.isPrivate && !model.isDownloadsTabSelected && homeBackground == .custom && model.customHomeImage != nil
    }
    private var showsCustomHomeColors: Bool {
        model.isNewPage && !model.isPrivate && !model.isDownloadsTabSelected && (homeBackground.colorMode != .preset || homeBackground.isWinter)
    }
    private var showsCustomHomeSurface: Bool { showsCustomHomeImage || showsCustomHomeColors }
    private var chromeScheme: ColorScheme {
        if showsCustomHomeImage { return model.customHomeUsesDarkControls ? .light : .dark }
        if showsCustomHomeColors,
           let scheme = draftHomeInk?.chrome ?? homeInk(appearance.homeColors).chrome { return scheme }
        guard let color = siteThemeColor else {
            return preferredScheme ?? systemScheme
        }
        return SearchPageColor.isDark(color) ? .dark : .light
    }
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW
    private struct EdgeRequest: Equatable {
        let id: String
        let url: URL
        let scroll: PageScrollPosition?
        let loading: Bool
    }
    @AppStorage(ToolbarPageEdgeColor.enabledKey) private var softensToolbarEdge = ToolbarPageEdgeColor.enabledByDefault
    @State private var sampledToolbarEdge: (request: EdgeRequest, color: NSColor)?

    private var edgeRequest: EdgeRequest? {
        guard softensToolbarEdge, !showsTabStrip, !showsBookmarksBar, !model.isPrivate, !model.isUtilityTabSelected,
              model.splitLayout == nil, !appearance.darkenLightPages,
              let link = model.currentPageLink, let url = URL(string: link),
              url.scheme == "http" || url.scheme == "https" else { return nil }
        return EdgeRequest(id: model.activeID, url: url, scroll: model.activePage?.scrollPosition, loading: model.loading)
    }

    private var matchingToolbarEdge: NSColor? {
        guard let request = edgeRequest, let sample = sampledToolbarEdge,
              sample.request.id == request.id, sample.request.url == request.url else { return nil }
        return sample.color
    }

    private func sampleToolbarEdge() async {
        guard let request = edgeRequest else { sampledToolbarEdge = nil; return }
        guard !request.loading else { return }
        // Wait for navigation or scrolling to settle; no work during a drag.
        try? await Task.sleep(for: .milliseconds(170))
        guard !Task.isCancelled, edgeRequest == request, let web = model.webView(for: request.id),
              web.url == request.url else { return }
        let color = await ToolbarPageEdgeColor.read(from: web)
        guard !Task.isCancelled, edgeRequest == request, web.url == request.url else { return }
        sampledToolbarEdge = color.map { (request, $0) }
    }
    #endif

    private var siteThemeColor: NSColor? {
        guard !model.isNewPage, !model.isPrivate, !model.isDownloadsTabSelected,
              let color = model.pageThemeColor?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { return nil }
        return color
    }
    private var chromePalette: AerPalette {
        AerPalette(chromeScheme, isPrivate: model.isPrivate, neutral: true)
    }
    private var siteBackground: NSColor? {
        guard !model.isNewPage, !model.isPrivate, !model.isUtilityTabSelected,
              let color = model.pageBackgroundColor?.usingColorSpace(.sRGB), color.alphaComponent > 0.99 else { return nil }
        return color
    }
    private var pageCanvas: Color {
        if let siteBackground { return Color(nsColor: siteBackground) }
        return model.isUtilityTabSelected ? palette.canvas : chromePalette.canvas
    }
    private var sidebarScheme: ColorScheme {
        if let siteBackground { return SearchPageColor.isDark(siteBackground) ? .dark : .light }
        if sidebarPhotoGlass { return chromeScheme }
        return preferredScheme ?? systemScheme
    }
    private var sidebarWallpaperGlass: Double {
        model.isNewPage && !model.isPrivate && !model.isUtilityTabSelected ? glassStrength : 0
    }
    private var sidebarPhotoGlass: Bool {
        showsCustomHomeImage && !model.isUtilityTabSelected && !reduceTransparency
    }
    private var searchScheme: ColorScheme {
        if showsCustomHomeColors,
           let scheme = draftHomeInk?.search ?? homeInk(appearance.homeColors).search { return scheme }
        return model.isNewPage ? (preferredScheme ?? systemScheme) : chromeScheme
    }
    private var searchPalette: AerPalette {
        if showsCustomHomeColors { return AerPalette(searchScheme, neutral: true) }
        return model.isNewPage || model.isPrivate ? palette : chromePalette
    }
    private var searchSurface: Color? {
        let dark = searchScheme == .dark
        let base = NSColor(srgbRed: dark ? 0.13 : 0.98, green: dark ? 0.13 : 0.98, blue: dark ? 0.13 : 0.98, alpha: 1)
        return siteThemeColor.flatMap { base.blended(withFraction: dark ? 0.22 : 0.12, of: $0) }.map { Color(nsColor: $0) }
    }
    private var searchShade: Color {
        // Keep the page visible; the opaque search surfaces provide contrast.
        Color.black.opacity(searchScheme == .dark ? 0.20 : 0.12)
    }
    private var showsField: Bool { !model.isUtilityTabSelected && (model.isNewPage || model.searchExpanded) }
    private var showsToolbarAddress: Bool { model.persistentToolbarAddress != nil }
    private var suppressesTabHover: Bool {
        showsTabOverview || model.searchExpanded || model.tabsPresented || model.panel != nil || model.welcomePresented ||
        model.preparingWelcome || model.dataImportBusy || siteInformationLocation != nil || showingSpacesMenu ||
        tabDrag.draggingID != nil || tabDrag.landing != nil
    }
    private var movesSearchField: Bool { !reduceMotion && appearance.animateSearchField }
    private var searchFieldAnimation: Animation? {
        SearchMotion.animation(reduceMotion: !movesSearchField)
    }
    private var results: [SearchResult] {
        let query = model.searchEdited ? model.searchText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        func matches(_ title: String, _ url: String) -> Bool {
            query.isEmpty || title.localizedCaseInsensitiveContains(query) || url.localizedCaseInsensitiveContains(query)
        }
        var items = model.filteredPages.map { SearchResult(key: "page:\($0.id)", kind: .page, id: $0.id, title: $0.title, url: $0.url) }
        var seen = Set<String>()
        if !model.isPrivate {
            items += model.bookmarks.filter { matches($0.title, $0.url) }.prefix(12).map {
                SearchResult(key: "bookmark:\($0.id)", kind: .bookmark, id: $0.id, title: $0.title, url: $0.url)
            }
            items += model.history.filter { matches($0.title, $0.url) && seen.insert($0.url).inserted }.prefix(6).map {
                SearchResult(key: "visit:\($0.id)", kind: .visit, id: $0.id, title: $0.title, url: $0.url)
            }
        }
        return items
    }

    @AppStorage("winterGarlandEnabled") private var garlandEnabled = true
    @AppStorage("winterSnowEnabled") private var snowEnabled = true

    private var browserCanvas: some View {
        GeometryReader { geometry in
            let width = sidebarWidth(in: geometry.size)
            let leftTabWidth = appearance.tabLayout == .right ? 0 : width
            let rightTabWidth = appearance.tabLayout == .right ? width : 0
            let room = max(0,geometry.size.width - width)
            let panelWidth: CGFloat = model.extensionPanelOpen && !model.isPrivate && !model.isUtilityTabSelected
                ? min(380,max(274,room * 0.34),room * 0.56) : 0
            let contentShift = (leftTabWidth - rightTabWidth - panelWidth) / 2
            let toolbarAddress = model.persistentToolbarAddress
            let maximumSidebarWidth = TabSidebarWidth.maximum(in: geometry.size.width)
            let contentBounds = CGRect(x: leftTabWidth + pageCardInset, y: headerHeight + pageCardInset,
                                       width: max(0, geometry.size.width - width - panelWidth - pageCardInset * 2),
                                       height: max(0, geometry.size.height - headerHeight - pageCardInset * 2))
            ZStack(alignment: .top) {
                (model.isNewPage ? palette.canvas : pageCanvas).ignoresSafeArea()
                if model.isNewPage && !model.isPrivate && !model.isDownloadsTabSelected {
                    homeArtwork
                        .ignoresSafeArea()
                }
                VStack(spacing: 0) {
                    header
                    HStack(spacing: 0) {
                        sideTabs(width: leftTabWidth, maximumWidth: maximumSidebarWidth, onRight: false)
                        pageSurface
                        if #available(macOS 15.4, *), panelWidth > 0,
                           let library = model.extensionHost as? ExtensionLibrary {
                            StorePanelShelf(library:library).frame(width:panelWidth).clipped()
                        }
                        sideTabs(width: rightTabWidth, maximumWidth: maximumSidebarWidth, onRight: true)
                    }
                }
                .overlayPreferenceValue(ToolbarDockSlotsKey.self) { anchors in
                    if canDockToolbar {
                        GeometryReader { slots in dockableToolbar(anchors, in: slots) }
                    }
                }
                if !model.isNewPage {
                    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW
                    // Dim the existing browser chrome and page as one backdrop.
                    // Keep the click target below the toolbar, independent of the drawing.
                    searchShade
                        .opacity(model.searchExpanded ? 1 : 0)
                        .animation(AerControlMotion.panel(reduceMotion: reduceMotion), value: model.searchExpanded)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    #endif
                    Group {
                        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW
                        Color.clear
                        #else
                        searchShade
                        #endif
                    }
                        .contentShape(Rectangle())
                        .onTapGesture { dismissSearch() }
                        // The shade handles page clicks without passing them to WebKit.
                        .searchClickTarget(model.searchExpanded)
                        .padding(.top, headerHeight)
                        .padding(.leading, leftTabWidth)
                        .padding(.trailing, rightTabWidth)
                        .opacity(model.searchExpanded ? 1 : 0)
                        .allowsHitTesting(model.searchExpanded)
                        .animation(AerControlMotion.panel(reduceMotion: reduceMotion), value: model.searchExpanded)
                }
                // Results are prepared while hidden, outside the per-frame shell.
                // Opening search only reveals them; it does not mount a new list.
                searchResults(in: geometry.size)
                    .offset(x: contentShift)
                    .environment(\.colorScheme, searchScheme)
                    .opacity(model.searchExpanded ? 1 : 0)
                    .offset(y: movesSearchField && !model.searchExpanded ? -12 : 0)
                    .allowsHitTesting(model.searchExpanded && !model.tabsPinned)
                    .accessibilityHidden(!model.searchExpanded || model.tabsPinned)
                    // Suggestions also open on the home page, where the field
                    // is already expanded. Animate their own presentation state.
                    .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.25, 1, duration: 0.20),
                               value: model.searchExpanded)
                    .zIndex(2)
                searchExtras(in: geometry.size)
                    .offset(x: contentShift)
                    .environment(\.colorScheme, searchScheme)
                    .opacity(showsField ? 1 : 0)
                    .allowsHitTesting(showsField && !model.tabsPinned)
                    .accessibilityHidden(!showsField || model.tabsPinned)
                    .animation(searchFieldAnimation, value: showsField)
                    .zIndex(2)
                SearchMorph(
                    progress: showsField ? 1 : 0,
                    collapsedCenterY: toolbarHeight / 2,
                    expandedWidth: searchWidth(in: geometry.size),
                    expandedCenterY: searchCenterY(in: geometry.size),
                    canvasWidth: geometry.size.width,
                    expanded: showsField,
                    focused: addressFocused,
                    palette: searchPalette,
                    surfaceColor: searchSurface,
                    neutralOutline: model.isNewPage && !model.isPrivate,
                    subtleOutline: model.isPrivate,
                    usesGlass: usesGlass,
                    glassStrength: glassStrength,
                    loading: model.loading,
                    loadingProgress: model.progress,
                    siteHost: SearchSiteLabel.host(for: model.currentPageLink),
                    siteIsUnsecured: currentSiteURL?.scheme?.lowercased() == "http",
                    collapsedShift: toolbarAddress == nil ? navigationShift(in: geometry.size) : toolbarAddressShift(in: geometry.size),
                    expandedShift: contentShift,
                    siteInformationControl: addressSiteInformation,
                    showsPointerFeedback: !model.isUtilityTabSelected,
                    collapsedAddress: toolbarAddress,
                    collapsedAddressWidth: toolbarAddress.map { toolbarAddressWidth($0, in: geometry.size) },
                    open: model.openSearch,
                    content: Group {
                        if !model.isUtilityTabSelected { addressEntry }
                    }
                )
                .environment(\.colorScheme, searchScheme)
                .environment(\.aerToolbarInteraction, toolbarInteraction)
                .animation(searchFieldAnimation, value: showsField)
                .transaction(value: showsField) { transaction in
                    if !movesSearchField {
                        // Return starts loading and collapses the field in the same update.
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                }
                .opacity(model.isUtilityTabSelected ? 0 : 1)
                .allowsHitTesting(!model.isUtilityTabSelected)
                .accessibilityHidden(model.isUtilityTabSelected)
                #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
                .modifier(TabOverviewToolbarArrival(progress: showsField ? 0 : overviewToolbarProgress))
                #endif
                .zIndex(2)
                statusMessages
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(18)
                    .zIndex(3)
                if centersHomeField && appearance.showHomeSettingsButton {
                    homeSettingsButton
                        .padding(.top, 12)
                        .padding(.trailing, 18)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                SplitPlacementOverlay(preview: tabDrag.splitPreview)
                    .zIndex(8)
                TabDragPreviewLayer(state: tabDrag, model: model, palette: palette)
                    .zIndex(9)
                #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
                if showsTabOverview {
                    TabOverviewSurface(items: overviewItems, focusedID: overviewFocusedID,
                                       progress: overviewProgress,
                                       contentBounds: overviewContentBounds.isEmpty ? contentBounds : overviewContentBounds,
                                       palette: palette, reduceMotion: !overviewAnimates,
                                       wallpaper: overviewArtwork,
                                       choose: { finishTabOverview(choosing: $0) },
                                       dismiss: { finishTabOverview() },
                                       hover: tabOverviewHover, arrangement: overviewArrangement,
                                       returnBounds: overviewSettling || overviewReverseID != nil ? contentBounds : nil,
                                       returnMatte: pageCanvas, returningHeaderHeight: headerHeight, applyWallpaperBlur: false)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .allowsHitTesting(!overviewSettling)
                        .onAppear {
                            overviewContentBounds = contentBounds
                            guard overviewOpenAfterMount else { return }
                            let revision = overviewRevision
                            DispatchQueue.main.async {
                                guard overviewRevision == revision else { return }
                                overviewOpenAfterMount = false
                                animateTabOverviewEntry()
                            }
                        }
                        .onChange(of: geometry.size) { _, _ in
                            if !overviewSettling { overviewContentBounds = contentBounds }
                        }
                        .zIndex(12)
                }
                #endif
            }
            .animation(layoutAnimation, value: appearance.tabLayout)
            .coordinateSpace(name: "aer-tabs")
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
            .onAppear {
                overviewLastContentSize = contentBounds.size
                overviewCanvasSize = geometry.size
            }
            .onChange(of: geometry.size) { _, size in overviewCanvasSize = size }
            .onChange(of: contentBounds.size) { _, size in
                if size.width > 0 && size.height > 0 { overviewLastContentSize = size }
            }
            .background {
                TabOverviewInput(
                    direction: { point, modifiers in
                        overviewDirection(at: point, modifiers: modifiers, size: geometry.size)
                    },
                    progress: { direction, value, point in
                        updateOverviewPinch(direction, value: value, at: point, size: geometry.size,
                                            contentBounds: overviewContentBounds.isEmpty ? contentBounds : overviewContentBounds)
                    },
                    finish: finishOverviewPinch,
                    escape: {
                        guard showsTabOverview else { return false }
                        finishTabOverview()
                        return true
                    },
                    pointerTarget: { point in
                        guard showsTabOverview, overviewProgress >= 0.99, !overviewSettling, overviewReverseID == nil else { return nil }
                        return overviewTarget(at: point, size: geometry.size,
                                              contentBounds: overviewContentBounds.isEmpty ? contentBounds : overviewContentBounds)
                    },
                    pointerDrag: { target, delta in
                        overviewArrangement.drag(id: target.id, translation: delta, slots: target.slots)
                    },
                    pointerRelease: { target, delta, moved in
                        if moved { overviewArrangement.finishDrag(id: target.id, translation: delta, slots: target.slots) }
                        else { finishTabOverview(choosing: target.id) }
                    },
                    pointerCancel: overviewArrangement.cancelDrag
                )
                .accessibilityHidden(true)
            }
            #endif
            .coordinateSpace(name: "aer-toolbar-address")
            .onPreferenceChange(ToolbarAddressSlotKey.self) { toolbarAddressSlot = $0 }
            .onChange(of: canDockToolbar) { _, eligible in
                if !eligible { toolbarSettledDocking = nil; toolbarCompositorRunning = false }
            }
            .onPreferenceChange(PaneDragFramesKey.self) { tabDrag.setPaneHandles($0) }
            .onChange(of: model.activeTabID) { _, _ in tabDrag.validateLanding(in: model) }
            .onChange(of: appearance.tabLayout) { _, _ in
                sidebarWidthDraft = nil
                tabDrag.cancel()
                tabHover.cancel()
            }
            .background { TabDragWindowBridge(state: tabDrag, model: model, contentBounds: model.isUtilityTabSelected ? .zero : contentBounds) }
            .background { TabHoverWindowBridge(state: tabHover) }
            .overlay(alignment: .top) {
                if customizesNewTab && !showsTabOverview && !model.tabsPresented &&
                    !model.welcomePresented && !model.preparingWelcome {
                    let motion = appearance.interfaceAnimations && !reduceMotion
                    ZStack {
                        Color.clear
                        if garlandEnabled {
                            WinterGarland(animated: motion)
                                .transition(.offset(y: -86))
                        }
                    }
                        .frame(height: 86)
                        .clipped()
                        .animation(motion ? (garlandEnabled ? .spring(duration: 0.58, bounce: 0.22)
                                                             : .easeIn(duration: 0.32)) : nil, value: garlandEnabled)
                        .padding(.top, headerHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlayPreferenceValue(SnowEdges.self) { anchors in
                if !model.isPrivate && !showsTabOverview && !model.tabsPresented &&
                    !model.welcomePresented && (customizesNewTab || headerHeight > 0) {
                    GeometryReader { proxy in
                        let w = searchWidth(in: geometry.size)
                        let search = CGRect(x: (geometry.size.width - w) / 2 + contentShift + 21,
                                            y: searchCenterY(in: geometry.size) - 32, width: w - 42, height: 64)
                        let edges = WinterSnow.surfaces(anchors, in: proxy, search: customizesNewTab ? search : nil)
                        WinterSnow(edges: edges, enabled: snowEnabled,
                                   animated: appearance.interfaceAnimations && !reduceMotion)
                            .frame(width: proxy.size.width, height: customizesNewTab ? proxy.size.height : headerHeight)
                            .clipped()
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlay { TabHoverLayer(state: tabHover, model: model, palette: palette) }
            .overlay(alignment: .topTrailing) {
                if !model.isUtilityTabSelected && !model.searchExpanded && model.panel == nil {
                    PageAccessoryView(find: model.pageFind, passwords: model.passwords, palette: palette, isPrivate: model.isPrivate,
                                      fillStyle: .init(glassStrength: glassStrength,
                                                       animates: appearance.interfaceAnimations && !reduceMotion,
                                                       requiresConfirmation: appearance.passwordOptions.requireFillConfirmation))
                        .padding(.top, headerHeight + 10).padding(.trailing, 18 + panelWidth)
                }
            }
            .overlayPreferenceValue(TabsPopupAnchorKey.self) { iconAnchor in
                GeometryReader { popupGeometry in
                    if iconAnchor != nil || model.tabsPresented {
                        let icon = iconAnchor.map { popupGeometry[$0] } ??
                            CGRect(x: popupGeometry.size.width - 56, y: 12, width: 32, height: 32)
                        tabsLayer(in: popupGeometry.size, icon: icon)
                    }
                }
            }
            .overlayPreferenceValue(DownloadShelfAnchorKey.self) { anchor in
                GeometryReader { shelfGeometry in
                    if let anchor {
                        DownloadArrivalLayer(manager: model.downloads, target: shelfGeometry[anchor],
                                             canvasSize: shelfGeometry.size, headerHeight: headerHeight,
                                             palette: palette)
                    }
                }
                .allowsHitTesting(false)
            }
            .opacity(model.welcomePresented || model.preparingWelcome ? 0 : 1)
            .allowsHitTesting(!model.welcomePresented && !model.preparingWelcome)
            .accessibilityElement(children: .contain)
            .accessibilityHidden(model.welcomePresented || model.preparingWelcome)
            .overlay {
                if model.welcomePresented && !model.isPrivate {
                    WelcomeView(
                        preferences: Binding(get: { model.preferences }, set: { model.updatePreferences($0) }),
                        palette: palette,
                        importContent: BrowserImportView(model: model, session: importSession, palette: palette),
                        finishing: model.setupSaving, completionError: model.setupError,
                        busy: importSession.busy,
                        importCompleted: importSession.imported,
                        animatesEntrance: !model.welcomeCanDismiss && appearance.interfaceAnimations && !reduceMotion,
                        finish: { Task { await model.completeSetup() } },
                        dismiss: model.welcomeCanDismiss ? { model.dismissWelcome() } : nil
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                } else if model.preparingWelcome { palette.canvas }
            }
        }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW
        .task(id: edgeRequest) { await sampleToolbarEdge() }
        #endif
        .dismissSearchOnOutsideClick(when: !model.isUtilityTabSelected && model.panel == nil &&
                                    !model.welcomePresented && !model.preparingWelcome && !model.setupGuidePresented &&
                                    !model.tabsPinned && (model.searchExpanded || (model.isNewPage && addressFocused))) { window in
            dismissSearch()
            if model.isNewPage && addressFocused { window.makeFirstResponder(nil) }
        }
    }

    private var currentSiteURL: URL? {
        guard !model.isUtilityTabSelected, let address = model.currentPageLink,
              let url = URL(string: address), SiteOrigin.key(url) != nil else { return nil }
        return url
    }

    private var addressSiteInformation: AnyView? {
        guard appearance.showSiteInformationInAddress, let url = currentSiteURL,
              let origin = SiteOrigin.key(url) else { return nil }
        let isHTTP = url.scheme?.lowercased() == "http"
        let palette = searchPalette
        return AnyView(
            Button { siteInformationLocation = .address } label: {
                Image(systemName: isHTTP ? "exclamationmark.triangle" : "slider.horizontal.3")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHTTP ? Color.orange : palette.ink)
                    .frame(width: 29, height: 29)
                    .contentShape(Rectangle())
            }
            .buttonStyle(AerControlButtonStyle(palette: palette, selected: siteInformationLocation == .address,
                                              hitCornerRadius: 8))
            .help(AerL10n.string(isHTTP ? "Unsecured connection (HTTP)" : "Site information"))
            .accessibilityLabel(AerL10n.string("Site information"))
            .accessibilityIdentifier("aer-site-information")
            .popover(isPresented: siteInformationPresented(at: .address), arrowEdge: .bottom) {
                siteInformationCard(for: url, origin: origin, palette: palette)
            }
            .onDisappear {
                if siteInformationLocation == .address { siteInformationLocation = nil }
            }
        )
    }

    var body: some View {
        browserWithObservers.sheet(isPresented: browserPanelPresented, onDismiss: {
            fieldSessionToken += 1
            if !showsField && !model.welcomePresented { returnFocusToPage() }
        }) {
            Group {
                if model.panel == .createSpace { spaceCreator }
                else { BrowserPanelView(model: model, palette: palette) }
            }
            .preferredColorScheme(preferredScheme)
            .environment(\.locale, Locale(identifier: model.preferences.language == "ru" ? "ru_RU" : "en_US"))
        }
        .sheet(isPresented: Binding(get: { model.setupGuidePresented }, set: { if !$0 { model.dismissSetupGuide() } }),
               onDismiss: {
                   if openSettingsAfterGuide {
                       openSettingsAfterGuide = false
                       model.openSettings()
                   }
               }) {
            SetupGuideView(
                openSettings: {
                    openSettingsAfterGuide = true
                    model.dismissSetupGuide()
                },
                dismiss: model.dismissSetupGuide
            )
            .preferredColorScheme(preferredScheme)
        }
        .alert(siteDataAlert?.title ?? "", isPresented: siteDataAlertPresented,
               presenting: siteDataAlert) { alert in
            switch alert {
            case .empty:
                Button(AerL10n.string("OK"), role: .cancel) {}
            case .record, .cookies:
                Button(AerL10n.string("Cancel"), role: .cancel) {}
                Button(AerL10n.string("Clear"), role: .destructive) {
                    Task { await model.clearWebsiteData(alert) }
                }
            }
        } message: { alert in
            if let message = alert.message { Text(message) }
        }
        .onChange(of: SiteOrigin.key(currentSiteURL)) { _, _ in siteInformationLocation = nil }
        .onChange(of: showsSpacesButton) { _, visible in
            if !visible { showingSpacesMenu = false }
        }
        .onChange(of: showingSpacesMenu) { _, showing in
            if !showing && model.panel != .createSpace { cancelSpaceEditing() }
        }
    }

    private var browserPanelPresented: Binding<Bool> {
        Binding(get: { model.panel != nil && model.panel != .downloads && model.panel != .settings },
                set: { if !$0 && model.panel != .downloads { model.panel = nil } })
    }

    private var siteDataAlertPresented: Binding<Bool> {
        Binding(get: { siteDataAlert != nil }, set: { if !$0 { siteDataAlert = nil } })
    }

    private var browserWithHomeInk: some View {
        browserCanvas
            .onReceive(model.homeColorPreview.$draft) { updateDraftHomeInk($0) }
            .onChange(of: model.isUtilityTabSelected || !showsCustomHomeColors) { _, _ in
                updateDraftHomeInk(model.homeColorPreview.draft)
            }
    }

    @ViewBuilder private var browserWithOverviewObservers: some View {
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        browserWithHomeInk
        .onAppear { scheduleOverviewCapture() }
        .task(id: overviewWallpaperKey) { await warmOverviewWallpaper() }
        .onChange(of: showsTabOverview) { _, shown in
            if !shown { Task { await warmOverviewWallpaper() } }
        }
        .onDisappear { overviewCaptureTask?.cancel(); resetTabOverview() }
        .onChange(of: model.tabOverviewRequest) { _, _ in
            if showsTabOverview { finishTabOverview() }
            else { startTabOverviewEntry() }
        }
        .onChange(of: model.activeID) { _, _ in
            if showsTabOverview && !overviewSettling { resetTabOverview() }
            scheduleOverviewCapture()
        }
        .onChange(of: model.loading) { _, loading in
            if !loading { scheduleOverviewCapture() }
        }
        .onChange(of: model.visiblePageIDs) { _, _ in scheduleOverviewCapture() }
        .onChange(of: model.previewSpaceID) { _, _ in resetTabOverview() }
        .onChange(of: model.isUtilityTabSelected) { _, active in if active { resetTabOverview() } }
        .onChange(of: model.panel) { _, panel in if panel != nil { resetTabOverview() } }
        #else
        browserWithHomeInk
        #endif
    }

    private var browserWithObservers: some View {
        browserWithOverviewObservers
        .foregroundStyle(palette.ink)
        .tint(palette.accent)
        .preferredColorScheme(preferredScheme)
        .frame(minWidth: 700, minHeight: 500)
        .environment(\.locale, Locale(identifier: model.preferences.language == "ru" ? "ru_RU" : "en_US"))
        .environment(\.aerPowerSavingMotion, appearance.savePower && powerLimitsMotion)
        .onReceive(Publishers.Merge(
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange),
            NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
        ).receive(on: RunLoop.main)) { _ in
            powerLimitsMotion = Self.systemLimitsMotion
        }
        .onAppear {
            model.updateWebAppearance(effectiveDark: (preferredScheme ?? systemScheme) == .dark)
            tabHover.setSuppressed(suppressesTabHover)
        }
        .onChange(of: suppressesTabHover) { _, suppressed in tabHover.setSuppressed(suppressed) }
        .onDisappear { tabHover.cancel() }
        .onChange(of: preferredScheme ?? systemScheme) { _, scheme in
            model.updateWebAppearance(effectiveDark: scheme == .dark)
        }
        .onChange(of: model.previewShortcutRequest) { _, id in
            if let id { switchPreviewSpace(id); model.previewShortcutRequest = nil }
        }
        .onChange(of: model.searchText) { _, _ in selectedResult = nil }
        .onChange(of: model.activeID) { _, _ in
            siteInformationLocation = nil
            tabDrag.selectionChanged(in: model)
            tabHover.cancel()
            selectedResult = nil
            if !showsField { returnFocusToPage() }
        }
        .onChange(of: model.isUtilityTabSelected) { _, selected in
            tabHover.cancel()
            if selected {
                if let webView = model.webView(for: model.activeID), let window = webView.window,
                   let responder = window.firstResponder as? NSView,
                   responder === webView || responder.isDescendant(of: webView) {
                    window.makeFirstResponder(nil)
                }
            } else {
                fieldSessionToken += 1
                if !showsField { returnFocusToPage() }
            }
        }
        .onChange(of: model.splitLayout == nil) { _, single in
            if single && !showsField { returnFocusToPage() }
        }
        .onChange(of: model.searchFocusToken) { _, _ in selectedResult = nil }
        .onChange(of: model.searchExpanded) { _, expanded in
            if !expanded { selectedResult = nil }
        }
        .onChange(of: showsField) { _, shown in
            if !shown { returnFocusToPage() }
        }
        .onChange(of: model.tabsPinned) { _, pinned in
            if !pinned && !showsField { returnFocusToPage() }
        }
        .onChange(of: model.panel) { _, panel in
            if panel != nil {
                model.dismissTabs(restoreSearch: false)
                model.dismissPageFind()
            }
        }
        .onChange(of: model.welcomePresented) { _, presented in
            if presented { model.dismissPageFind() }
            if !presented { importSession.resetReview(); fieldSessionToken += 1; if !showsField { returnFocusToPage() } }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onExitCommand(perform: model.tabsPresented ? { model.dismissTabs() } : nil)
        .onChange(of: results.map(\.key)) { _, keys in
            if let selectedResult, !keys.contains(selectedResult) { self.selectedResult = nil }
        }
    }

    private func beginSpaceEditing(_ space: BrowserSpace? = nil) {
        editingSpaceID = space?.id
        newSpaceName = space?.name ?? ""
        newSpaceSymbol = (space?.symbol.isEmpty == false ? space?.symbol : nil) ?? "square.stack.3d.up.fill"
        newSpaceColor = space?.color ?? 0
        useSpaceColor = space?.symbol.isEmpty ?? false
    }

    private func cancelSpaceEditing() {
        showingSpaceAppearance = false
        editingSpaceID = nil
    }

    private func saveSpaceEditing() {
        guard canSaveSpace else { return }
        let symbol = useSpaceColor ? "" : newSpaceSymbol
        if let id = editingSpaceID {
            model.updateSpace(id, name: trimmedSpaceName, symbol: symbol, color: newSpaceColor)
        } else {
            model.previewCreateSpace(name: trimmedSpaceName, symbol: symbol, color: newSpaceColor)
        }
        dismissSpaceEditor()
    }

    private var trimmedSpaceName: String { newSpaceName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSaveSpace: Bool { !trimmedSpaceName.isEmpty && trimmedSpaceName.utf8.count <= 256 }

    private func dismissSpaceEditor() {
        if model.panel == .createSpace { model.panel = nil }
        cancelSpaceEditing()
    }

    private var spaceCreator: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AerL10n.string("New Space")).font(.system(size: 20, weight: .medium))
            inlineSpaceEditor
            HStack {
                Spacer()
                Button(AerL10n.string("Cancel"), action: dismissSpaceEditor)
                    .keyboardShortcut(.cancelAction)
                Button(AerL10n.string("Create"), action: saveSpaceEditing)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSaveSpace)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear { beginSpaceEditing() }
        .onDisappear { cancelSpaceEditing() }
    }

    private var inlineSpaceEditor: some View {
        HStack(spacing: 6) {
            Button { showingSpaceAppearance.toggle() } label: {
                Group {
                    if useSpaceColor { Circle().fill(spaceColors[newSpaceColor]).frame(width: 15, height: 15) }
                    else { Image(systemName: newSpaceSymbol).frame(width: 15, height: 15) }
                }
                .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AerL10n.string("Appearance"))
            .popover(isPresented: $showingSpaceAppearance, arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(AerL10n.string("Icon")).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 2) {
                        ForEach(spaceSymbols, id: \.self) { symbol in
                            Button {
                                newSpaceSymbol = symbol; useSpaceColor = false; showingSpaceAppearance = false
                            } label: {
                                Image(systemName: symbol).frame(width: 28, height: 28).contentShape(Rectangle())
                                    .background(!useSpaceColor && newSpaceSymbol == symbol ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            }.buttonStyle(SpaceChoiceButtonStyle()).help(symbol)
                        }
                    }
                    Text(AerL10n.string("Color")).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 2) {
                        ForEach(spaceColors.indices, id: \.self) { index in
                            Button {
                                newSpaceColor = index; useSpaceColor = true; showingSpaceAppearance = false
                            } label: {
                                Circle().fill(spaceColors[index]).frame(width: 17, height: 17)
                                    .overlay { if useSpaceColor && newSpaceColor == index { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) } }
                                    .frame(width: 28, height: 28).contentShape(Rectangle())
                            }.buttonStyle(SpaceChoiceButtonStyle()).accessibilityLabel(AerL10n.format("Color %d", index + 1))
                        }
                    }
                }.padding(12)
            }
            SpaceNameField(text: $newSpaceName, placeholder: AerL10n.string("Name"), submit: saveSpaceEditing, cancel: dismissSpaceEditor)
                .padding(.horizontal, 8).frame(height: 28)
                .background(palette.shade, in: RoundedRectangle(cornerRadius: 6))
        }
        .onExitCommand(perform: dismissSpaceEditor)
    }

    private var pageSurface: some View {
        Group {
            if model.isNewPage {
                Color.clear
            } else {
                SplitWebContent(model: model, palette: palette)
                    .environment(\.aerLiftedPaneID, tabDrag.isPaneDrag ? tabDrag.draggingID : nil)
                    .transaction { $0.animation = nil }
                    .blur(radius: movesSearchField && !usesGlass && model.searchExpanded ? 3 : 0, opaque: true)
                    .animation(searchFieldAnimation, value: model.searchExpanded)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: pageCardInset > 0 ? 14 : 0, style: .continuous))
        .overlay {
            if pageCardInset > 0 {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder((sidebarScheme == .dark ? Color.white : .black).opacity(0.10))
                    .allowsHitTesting(false)
            }
        }
        .padding(pageCardInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(model.isUtilityTabSelected ? 0 : 1)
        .allowsHitTesting(!model.isUtilityTabSelected)
        .accessibilityHidden(model.isUtilityTabSelected)
        .overlay {
            if let image = spaceTransitionImage {
                Image(nsImage: image).resizable().scaledToFill().frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                    .opacity(spaceTransitionOpacity).offset(x: spaceTransitionOffset).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay {
            if model.hasImportTab {
                BrowserImportTabView(model: model, palette: palette)
                    .opacity(model.isImportTabSelected ? 1 : 0)
                    .allowsHitTesting(model.isImportTabSelected)
                    .accessibilityHidden(!model.isImportTabSelected)
                    .inspectTabsLayout("import-page")
            }
        }
        .overlay {
            if model.isSettingsTabSelected, let settings {
                settings
                    .inspectTabsLayout("settings-page")
            } else if model.isDownloadsTabSelected {
                DownloadsView(manager: model.downloads, palette: palette, expanded: true)
                    .frame(maxWidth: 720)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(palette.floating)
                    .inspectTabsLayout("downloads-page")
            }
        }
    }

    private func sideTabs(width: CGFloat, maximumWidth: CGFloat, onRight: Bool) -> some View {
        let scheme = sidebarScheme
        let sidePalette = AerPalette(scheme, isPrivate: model.isPrivate, neutral: true)
        let innerEdge: Alignment = onRight ? .leading : .trailing
        return ZStack(alignment: innerEdge) {
            if width > 0 {
                ToolbarSidebarReflow(progress: docksToolbar ? 1 : 0) {
                    // The same mounted scroll view gets the remaining space.
                    // The control anchors themselves sit at the fixed edges.
                    TabStrip(model: model, palette: sidePalette, dragState: tabDrag, hoverState: tabHover,
                             layout: appearance.tabLayout, sidebarWidth: width, strongSidebarInk: sidebarPhotoGlass || sidebarWallpaperGlass > 0,
                             photoSidebar: sidebarPhotoGlass)
                    VStack(spacing: 4) {
                        if showsNavigation { toolbarNavigationSlot(mounted: docksToolbar) }
                        if showsSpacesButton { toolbarSpacesSlot(mounted: docksToolbar) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, showsNavigation || showsSpacesButton ? 11 : 0)

                    VStack(spacing: 0) {
                        if showsToolbarActions { toolbarActionsSlot(controlWidth: 28, mounted: docksToolbar) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, showsToolbarActions ? 11 : 0)
                }
                .animation(toolbarInteraction.animates ? ToolbarDockMotion.reflow(entering: docksToolbar) : nil,
                           value: appearance.moveToolbarButtonsWithTabs)
                .background {
                    SidebarCardSurface(palette: sidePalette, dark: scheme == .dark,
                                       wallpaperGlass: sidebarWallpaperGlass, reduceTransparency: reduceTransparency,
                                       photoGlass: sidebarPhotoGlass,
                                       liquidPhotoGlass: appearance.homePhotoSidebarLiquidGlass)
                        .inspectTabsLayout("tab-sidebar-card")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .allowsHitTesting(false)
                }
                .transition(.offset(x: onRight ? 20 : -20, y: 0).combined(with: .opacity))
            }
        }
        .frame(width: width, alignment: innerEdge)
        .overlay(alignment: innerEdge) {
            if width > 0 && appearance.tabLayout.hasResizableSidebar {
                PinnedTabsResizeHandle(width: width, maximumWidth: maximumWidth,
                                       preferredWidth: Binding(get: {
                                           sidebarWidthDraft ?? appearance.tabSidebarWidth.map { CGFloat($0) }
                                       }, set: { sidebarWidthDraft = $0 }),
                                       enabled: !model.tabsPinned && model.panel == nil,
                                       palette: sidePalette, onInteraction: { tabHover.cancel() },
                                       minimumWidth: CGFloat(TabSidebarWidth.minimum), onRight: onRight, isSidebar: true,
                                       onCommit: saveSidebarWidth)
                    .frame(width: 12)
                    .padding(.vertical, 9)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .allowsHitTesting(width > 0)
        .accessibilityHidden(width == 0)
        .environment(\.colorScheme, scheme)
        .environment(\.aerToolbarInteraction, toolbarInteraction)
    }

    private func saveSidebarWidth(_ width: CGFloat?) {
        sidebarWidthDraft = nil
        let savedWidth = width.map { Int($0.rounded()) }
        guard appearance.tabSidebarWidth != savedWidth else { return }
        var preferences = model.preferences
        preferences.appearance.tabSidebarWidth = savedWidth
        model.updatePreferences(preferences)
    }

    private var header: some View {
        let revealsTopTabs = showsTopTabs && model.isNewPage && appearance.interfaceAnimations && !reduceMotion
        return VStack(spacing: 0) {
            if showsToolbar { toolbar }
            ZStack(alignment: .bottom) {
                if showsTopTabs {
                    TabStrip(model: model, palette: chromePalette, dragState: tabDrag, hoverState: tabHover,
                             translucentBackground: showsCustomHomeSurface, glassStrength: glassStrength)
                        .transition(revealsTopTabs ? .asymmetric(insertion: TabEntranceMotion.reveal, removal: .identity) : .opacity)
                        .opacity(spaceTabsVisible ? 1 : 0)
                        .offset(y: spaceTabsVisible || reduceMotion ? 0 : 4)
                }
            }
            .animation(revealsTopTabs ? TabEntranceMotion.animation : nil, value: showsTopTabs)
            .frame(height: topTabHeight, alignment: .bottom)
            .clipped()
            .contentShape(Rectangle())
            .allowsHitTesting(showsTopTabs)
            .accessibilityHidden(!showsTopTabs)
            if showsBookmarksBar {
                BrowserBookmarksBar(model: model, palette: chromePalette, presented: $bookmarksPresented)
                    .inspectTabsLayout("bookmarks-bar")
            }
        }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        .modifier(TabOverviewToolbarArrival(progress: overviewToolbarProgress))
        #endif
        .background {
            if !model.isNewPage {
                chromePalette.canvas
                    .overlay {
                        if let color = siteThemeColor {
                            Color(nsColor: color).opacity(0.85)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: siteThemeColor)
                    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW
                    // Taper only the final points of the toolbar. The native web viewport remains untouched.
                    .overlay(alignment: .bottom) {
                        if let matchingToolbarEdge {
                            let edge = Color(nsColor: matchingToolbarEdge)
                            LinearGradient(stops: [
                                .init(color: edge.opacity(0), location: 0),
                                .init(color: edge.opacity(0.10), location: 0.20),
                                .init(color: edge.opacity(0.50), location: 0.52),
                                .init(color: edge.opacity(0.92), location: 0.83),
                                .init(color: edge, location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                            .frame(height: 6)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: matchingToolbarEdge)
                    #endif
                    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
                    // The buttons move; their base stays flush with the page.
                    .modifier(TabOverviewToolbarArrival(progress: overviewToolbarProgress, lift: 0))
                    .background(pageCanvas)
                    #endif
            }
        }
        .environment(\.colorScheme, chromeScheme)
        .zIndex(1)
    }

    private var toolbar: some View {
        Group {
            if usesGlass, #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 0) { toolbarControls }
            } else {
                toolbarControls
            }
        }
        .frame(height: toolbarHeight)
        .environment(\.aerToolbarInteraction, toolbarInteraction)
    }

    private var toolbarControls: some View {
        let palette = chromePalette
        return GeometryReader { _ in
            HStack(spacing: model.isPrivate ? 4 : 6) {
                if showsNavigation && appearance.navigationOnLeft { headerToolbarItem(.navigation, palette: palette).anchorPreference(key: SnowEdges.self, value: .bounds) { ["navigation": $0] } }
                if showsSpacesButton { headerToolbarItem(.spaces, palette: palette) }
                Spacer(minLength: showsToolbarAddress ? 106 : nil)
                    .background {
                        GeometryReader { gap in
                            Color.clear.preference(key: ToolbarAddressSlotKey.self,
                                                   value: gap.frame(in: .named("aer-toolbar-address")))
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                if showsNavigation && !appearance.navigationOnLeft { headerToolbarItem(.navigation, palette: palette) }
                if model.isPrivate { privateBadge }
                if #available(macOS 15.4, *), !model.isPrivate,
                   let library = model.extensionHost as? ExtensionLibrary {
                    StoreInstallButton(model: model, library: library,
                                       id: StoreSite.extensionID(model.extensionPage?.webView.url),
                                       palette: palette, animates: toolbarInteraction.animates)
                }
                if model.canZoomPage && model.hasPageZoomOverride {
                    PageZoomControl(model: model, palette: palette)
                }
                if let updateControl {
                    ToolbarUpdateButton(control: updateControl, palette: palette, reduceMotion: reduceMotion)
                }
                if showsToolbarActions { headerToolbarItem(.actions, palette: palette).anchorPreference(key: SnowEdges.self, value: .bounds) { ["actions": $0] } }
            }
            .padding(.leading, 112)
            .padding(.trailing, 24)
            .frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private func headerToolbarItem(_ item: ToolbarDockItem, palette: AerPalette) -> some View {
        if canDockToolbar {
            // Reserve the same gap for a persistent URL in either setting, but
            // don't mount a second toolbar or any native view in these slots.
            if !docksToolbar || showsToolbarAddress {
                switch item {
                case .navigation: toolbarNavigationSlot(mounted: !docksToolbar)
                case .spaces: toolbarSpacesSlot(mounted: !docksToolbar)
                case .actions: toolbarActionsSlot(controlWidth: 32, mounted: !docksToolbar)
                }
            }
        } else {
            switch item {
            case .navigation: navigationButtons(palette)
            case .spaces: spacesToolbar(palette)
            case .actions: toolbarActions(palette)
            }
        }
    }

    private func toolbarNavigationSlot(mounted: Bool) -> some View {
        let count = [HomeChromeItem.back, .forward, .reload].filter(showsConfiguredToolbarItem).count
        return Color.clear
            .frame(width: ToolbarDockSlotsKey.capsuleWidth(buttonCount: count, controlWidth: 32), height: 36)
            .modifier(ToolbarDockSlot(item: .navigation, mounted: mounted))
    }

    private func toolbarSpacesSlot(mounted: Bool) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 34, height: 34)
            if appearance.showSpaceButtons && !model.isPrivate {
                let count = model.previewSpaces.count - 1
                ViewThatFits(in: .horizontal) {
                    Color.clear.frame(width: CGFloat(count * 34 + max(0, count - 1) * 2 + 4), height: 34)
                        .fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
        .modifier(ToolbarDockSlot(item: .spaces, mounted: mounted))
    }

    private func toolbarActionsSlot(controlWidth: CGFloat, mounted: Bool) -> some View {
        let otherButtons = [showsBookmarksButton, showsConfiguredToolbarItem(.newTab), showsConfiguredToolbarItem(.menu)].filter { $0 }.count
        return ToolbarDockActionsSlot(manager: model.downloads, otherButtons: otherButtons,
                                      showsDownloads: showsDownloadsButton, visibility: appearance.downloadButtonVisibility,
                                      downloadsPresented: model.panel == .downloads, controlWidth: controlWidth)
            .modifier(ToolbarDockSlot(item: .actions, mounted: mounted))
    }

    private func dockableToolbar(_ anchors: [ToolbarDockItem: Anchor<CGRect>], in space: GeometryProxy) -> some View {
        let docked = docksToolbar
        let scheme = docked ? sidebarScheme : chromeScheme
        let palette = docked ? AerPalette(scheme, isPrivate: model.isPrivate, neutral: true) : chromePalette
        let animates = toolbarInteraction.animates
        let hidesArtwork = animates && (toolbarCompositorRunning || toolbarSettledDocking.map { $0 != docked } == true)
        let canAct: @MainActor () -> Bool = { [weak model] in
            guard let model, model.preferences.appearance.tabLayout.hasResizableSidebar else { return false }
            return model.preferences.appearance.docksToolbarButtons == docked
        }
        let slots = anchors.mapValues { space[$0] }
        let tiles: [ToolbarDockPresentation.Tile] = ToolbarDockItem.allCases.compactMap { item in
            guard let frame = slots[item] else { return nil }
            let capsules = usesGlass ? toolbarDockCapsules(item, size: frame.size) : []
            return ToolbarDockPresentation.Tile(frame: frame, capsules: capsules, artwork: AnyView(
                toolbarDockArtwork(item, palette: palette, docked: docked, width: frame.width)
                    .frame(width: frame.width, height: frame.height)
                    .environment(\.colorScheme, scheme)))
        }
        return ZStack(alignment: .topLeading) {
            ToolbarDockCompositor(presentation: ToolbarDockPresentation(docked: docked, tiles: tiles,
                scheme: scheme, glassStrength: glassStrength, tint: palette.floating, rule: palette.rule),
                animates: animates, paintsLiveControls: !hidesArtwork) { newMode, isRunning in
                    if !isRunning { toolbarSettledDocking = newMode }
                    toolbarCompositorRunning = isRunning
                }
                .frame(width: space.size.width, height: space.size.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            ToolbarDockSlotGate(model: model, docked: docked, canAct: canAct) {
                ZStack(alignment: .topLeading) {
                    ForEach(ToolbarDockItem.allCases, id: \.self) { item in
                        if let frame = slots[item] {
                            toolbarDockControls(item, palette: palette, docked: docked, paint: hidesArtwork ? 0 : 1, canAct: canAct)
                                .frame(width: frame.width, height: frame.height)
                                .position(x: frame.midX, y: frame.midY)
                        }
                    }
                }
            }
            .environment(\.toolbarDockPaintOpacity, hidesArtwork ? 0 : 1)
            .environment(\.toolbarDockOwnsMaterial, true)
            .environment(\.colorScheme, scheme)
            .environment(\.aerToolbarInteraction, toolbarInteraction)
            .animation(nil, value: docked)
        }
        .frame(width: space.size.width, height: space.size.height)
    }

    private func toolbarDockCapsules(_ item: ToolbarDockItem, size: CGSize) -> [CGRect] {
        guard size.width > 0, size.height > 0 else { return [] }
        if item != .spaces { return [CGRect(origin: .zero, size: size)] }
        let shortcuts = max(0, Int((size.width - 36) / 36))
        return [CGRect(x: 0, y: 0, width: 34, height: 34)] + (0..<shortcuts).map {
            CGRect(x: 38 + CGFloat($0) * 36, y: 0, width: 34, height: 34)
        }
    }

    /// Reuses the native toolbar's glyphs and palette; there are no controls,
    /// focus targets, website pixels or retained view screenshots in it.
    private func toolbarDockArtwork(_ item: ToolbarDockItem, palette: AerPalette, docked: Bool, width: CGFloat) -> some View {
        let controlWidth: CGFloat = docked ? 28 : 32
        return Group {
            switch item {
            case .navigation:
                HStack(spacing: 2) {
                    if showsConfiguredToolbarItem(.back) { toolbarArtworkIcon(.back, 18, 32, palette.ink, enabled: model.canGoBack && !model.isUtilityTabSelected) }
                    if showsConfiguredToolbarItem(.forward) { toolbarArtworkIcon(.forward, 18, 32, palette.ink, enabled: model.canGoForward && !model.isUtilityTabSelected) }
                    if showsConfiguredToolbarItem(.reload) {
                        toolbarArtworkIcon(model.loading ? .close : .reload, 18, 32, palette.ink,
                                           enabled: !model.isUtilityTabSelected && !model.isNewPage)
                    }
                }
                .padding(.horizontal, 4).padding(.vertical, 2)
            case .actions:
                HStack(spacing: 2) {
                    if showsBookmarksButton {
                        Image(systemName: "bookmark").font(.system(size: 17, weight: .regular))
                            .foregroundStyle(bookmarksPresented ? palette.accent : palette.subtle)
                            .frame(width: controlWidth, height: 32)
                    }
                    if showsDownloadsButton && appearance.downloadButtonVisibility.showsButton(activeCount: model.downloads.activeCount,
                                                                                              presented: model.panel == .downloads) {
                        toolbarArtworkIcon(.download, 19, controlWidth,
                            model.panel == .downloads || model.isDownloadsTabSelected ? palette.accent : palette.subtle)
                            .overlay(alignment: .topTrailing) {
                                if model.downloads.activeCount > 0 { Circle().fill(palette.accent).frame(width: 5, height: 5).padding(3) }
                            }
                    }
                    if showsConfiguredToolbarItem(.newTab) { toolbarArtworkIcon(.plus, 18, controlWidth, palette.ink) }
                    if showsConfiguredToolbarItem(.menu) { toolbarArtworkIcon(.menu, 19, controlWidth, palette.subtle) }
                }
                .padding(.horizontal, 4).padding(.vertical, 2)
            case .spaces:
                HStack(spacing: 0) {
                    ZStack {
                        if let active = model.previewSpaces.first(where: { $0.id == model.previewSpaceID }) {
                            spaceSwitcherIcon(active).frame(width: 19, height: 26).padding(.trailing, 7)
                        }
                        Image(systemName: "chevron.down").font(.system(size: 6, weight: .semibold))
                            .offset(x: 10)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .frame(width: 34, height: 34)
                    let shortcutSpaces = model.previewSpaces.filter { $0.id != model.previewSpaceID }
                    if appearance.showSpaceButtons && !model.isPrivate && width >= 36 + CGFloat(shortcutSpaces.count) * 36 {
                        HStack(spacing: 2) {
                            ForEach(shortcutSpaces) { item in
                                spaceSwitcherIcon(item).font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(palette.ink).frame(width: 34, height: 34)
                            }
                        }.padding(.leading, 4)
                    }
                }
            }
        }
    }

    private func toolbarArtworkIcon(_ icon: AerIcon.Symbol, _ size: CGFloat, _ width: CGFloat, _ ink: Color,
                                    enabled: Bool = true) -> some View {
        AerIcon(icon).frame(width: size, height: size)
            .foregroundStyle(ink.opacity(enabled ? 1 : 0.4))
            .frame(width: width, height: 32)
    }

    @ViewBuilder private func toolbarDockControls(_ item: ToolbarDockItem, palette: AerPalette, docked: Bool, paint: Double,
                                                 canAct: @escaping @MainActor () -> Bool) -> some View {
        switch item {
        case .navigation:
            navigationButtons(palette)
                .inspectTabsLayout(docked ? "toolbar-sidebar-navigation" : "toolbar-top-navigation")
        case .spaces:
            spacesToolbar(palette, paint: paint, canAct: canAct)
        case .actions:
            toolbarActions(palette, controlWidth: docked ? 28 : 32)
                .inspectTabsLayout(docked ? "toolbar-sidebar-actions" : "toolbar-top-actions")
        }
    }

    private func spacesToolbar(_ palette: AerPalette, paint: Double = 1, canAct: @escaping @MainActor () -> Bool = { true }) -> some View {
        HStack(spacing: 0) {
            spaceSwitcher(palette, paint: paint, canAct: canAct).inspectTabsLayout("spaces-button")
            if appearance.showSpaceButtons && !model.isPrivate { spaceShortcutButtons(palette, paint: paint, canAct: canAct) }
        }
    }

    private func spaceShortcutButtons(_ palette: AerPalette, paint: Double, canAct: @escaping @MainActor () -> Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                ForEach(model.previewSpaces.filter { $0.id != model.previewSpaceID }) { space in
                    Button {
                        guard canAct() else { return }
                        showingSpacesMenu = false
                        switchPreviewSpace(space.id)
                    } label: {
                        spaceSwitcherIcon(space, paint: paint)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.ink.opacity(paint))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                            .modifier(ToolbarGlassSurface(enabled: usesGlass, strength: glassStrength, palette: palette))
                    }
                    .aerInteractive(hitCornerRadius: 17)
                    .help(space.name)
                    .accessibilityLabel(space.name)
                    .accessibilityIdentifier("aer-space-shortcut-\(space.id)")
                    .inspectTabsLayout("space-shortcut-\(space.id)")
                }
            }
            .padding(.leading, 4)
            .fixedSize()
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    @ViewBuilder private func spaceSwitcherIcon(_ space: BrowserSpace, paint: Double = 1) -> some View {
        if space.symbol.isEmpty {
            Circle().fill(spaceColors[space.color].opacity(paint)).frame(width: 11, height: 11)
        } else {
            Image(systemName: space.id == "default" && space.symbol == "house.fill"
                  ? "square.stack.3d.up" : space.symbol)
        }
    }

    private func spaceSwitcher(_ palette: AerPalette, paint: Double, canAct: @escaping @MainActor () -> Bool) -> some View {
        Button { if canAct() { showingSpacesMenu.toggle() } } label: {
            ZStack {
                if let space = model.previewSpaces.first(where: { $0.id == model.previewSpaceID }) {
                    spaceSwitcherIcon(space, paint: paint)
                    .id(space.id)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .offset(y: spaceDirection * 18).combined(with: .opacity),
                        removal: .offset(y: -spaceDirection * 18).combined(with: .opacity)))
                }
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(palette.ink.opacity(paint))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: model.previewSpaceID)
                .frame(width: 19, height: 26)
                .mask(LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.22),
                    .init(color: .black, location: 0.78),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom))
                .padding(.trailing, 7)
                .overlay(alignment: .trailing) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 6, weight: .semibold))
                        .foregroundStyle(palette.ink.opacity(paint))
                }
                .frame(width: 34, height: 34).contentShape(Rectangle())
                .modifier(ToolbarGlassSurface(enabled: usesGlass, strength: glassStrength, palette: palette))
        }
        .aerInteractive(hitCornerRadius: 17)
        .popover(isPresented: $showingSpacesMenu, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(model.previewSpaces, id: \.id) { space in
                    if editingSpaceID == space.id {
                        inlineSpaceEditor
                    } else {
                        Button { showingSpacesMenu = false; switchPreviewSpace(space.id) } label: {
                            HStack {
                                if space.symbol.isEmpty { Circle().fill(spaceColors[space.color]).frame(width: 12, height: 12) }
                                else { Image(systemName: space.symbol).frame(width: 12) }
                                Text(space.name).lineLimit(1)
                                Spacer()
                                if space.id == model.previewSpaceID { Image(systemName: "checkmark") }
                            }
                            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).padding(.horizontal, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .contextMenu {
                            Button(AerL10n.string("Edit Space…")) { beginSpaceEditing(space) }
                            if space.id != "default" {
                                Button(AerL10n.string("Remove Space…")) { showingSpacesMenu = false; spaceToRemove = space }
                            }
                        }
                    }
                }
                if editingSpaceID == nil {
                    Divider().padding(.vertical, 3)
                    if let current = model.previewSpaces.first(where: { $0.id == model.previewSpaceID }) {
                        Button(AerL10n.string("Edit Space…")) { beginSpaceEditing(current) }
                            .buttonStyle(.plain).foregroundStyle(palette.ink).padding(.vertical, 4).padding(.horizontal, 6)
                        if current.id != "default" {
                            Button(AerL10n.string("Remove Space…")) { showingSpacesMenu = false; spaceToRemove = current }
                                .buttonStyle(.plain).foregroundStyle(palette.ink).padding(.vertical, 4).padding(.horizontal, 6)
                        }
                    }
                    Button(AerL10n.string("Create Space…")) {
                        showingSpacesMenu = false
                        model.openSpaceCreator()
                    }
                    .buttonStyle(.plain).foregroundStyle(palette.ink).disabled(!model.canOpenSpaceCreator).padding(.vertical, 4).padding(.horizontal, 6)
                }
            }.padding(8).frame(width: 270)
        }
        .accessibilityLabel(AerL10n.format("Spaces: %@", model.previewSpaces.first(where: { $0.id == model.previewSpaceID })?.name ?? ""))
        .help(AerL10n.string("Spaces · ⌘⌥1–9"))
        .alert(AerL10n.string("Remove Space?"), isPresented: Binding(get: { spaceToRemove != nil }, set: { if !$0 { spaceToRemove = nil } }), presenting: spaceToRemove) { space in
            Button(AerL10n.string("Cancel"), role: .cancel) { spaceToRemove = nil }
            Button(AerL10n.string("Remove"), role: .destructive) { model.removeSpace(space.id); spaceToRemove = nil }
        } message: { _ in Text(AerL10n.string("Its tabs will move to the first space.")) }
    }

    private func toolbarActions(_ palette: AerPalette, controlWidth: CGFloat = 32) -> some View {
        HStack(spacing: 2) {
            if showsBookmarksButton {
                BookmarksButton(model: model, palette: palette, presented: $bookmarksPresented, controlWidth: controlWidth)
                    .inspectTabsLayout("bookmarks-button")
            }
            if showsDownloadsButton {
                DownloadShelfButton(manager: model.downloads, palette: palette,
                                    presented: Binding(get: { model.panel == .downloads }, set: { shown in
                                        if !shown, model.panel == .downloads { model.panel = nil }
                                    }), visibility: appearance.downloadButtonVisibility,
                                    tabSelected: model.isDownloadsTabSelected, controlWidth: controlWidth, open: model.openDownloads)
            }
            if showsConfiguredToolbarItem(.newTab) {
                AerIconButton(symbol: .plus, label: AerText.newPage, palette: palette,
                              isToolbarControl: true, controlWidth: controlWidth, action: model.newPage)
                    .inspectTabsLayout("add-tab")
                    .anchorPreference(key: TabsPopupAnchorKey.self, value: .bounds) { $0 }
            }
            if showsConfiguredToolbarItem(.menu) {
                toolbarMenu(palette, controlWidth: controlWidth)
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .aerToolbarSurface()
        .modifier(ToolbarGlassSurface(enabled: usesGlass, strength: glassStrength, palette: palette))
    }

    private func toolbarMenu(_ palette: AerPalette, controlWidth: CGFloat) -> some View {
        let url = currentSiteURL
        let origin = SiteOrigin.key(url)
        let siteInformation: (() -> Void)? = origin != nil ? { siteInformationLocation = .menu } : nil
        let clearSiteData: (() -> Void)? = model.canManageWebsites && origin != nil ? { requestSiteDataClear() } : nil
        let createSpace: (() -> Void)? = model.canOpenSpaceCreator ? { model.openSpaceCreator() } : nil
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
        let savedTabSets: ((NSWindow) -> Void)? = model.canManageSavedTabSets ? { window in
            SavedTabSetsSheet.present(for: model, in: window)
        } : nil
        #else
        let savedTabSets: ((NSWindow) -> Void)? = nil
        #endif
        return AerToolbarMenu(palette: palette, history: { present(.history) },
                              settings: { present(.settings) }, downloads: model.openDownloads,
                              reopenClosedPage: { model.reopenClosedPage() },
                              canReopenClosedPage: model.canReopenClosedPage,
                              siteInformation: siteInformation, clearSiteData: clearSiteData,
                              createSpace: createSpace, savedTabSets: savedTabSets,
                              newPrivateWindow: model.newPrivateWindow,
                              isPrivate: model.isPrivate, shortcuts: toolbarMenuShortcuts,
                              animatesFeedback: toolbarInteraction.animates, controlWidth: controlWidth)
            .frame(width: controlWidth, height: 32)
            .inspectTabsLayout("toolbar-menu")
            .popover(isPresented: siteInformationPresented(at: .menu), arrowEdge: .bottom) {
                if let url, let origin {
                    siteInformationCard(for: url, origin: origin, palette: palette)
                }
            }
    }

    private func siteInformationPresented(at location: SiteInformationLocation) -> Binding<Bool> {
        Binding(get: { siteInformationLocation == location }, set: { presented in
            if presented { siteInformationLocation = location }
            else if siteInformationLocation == location { siteInformationLocation = nil }
        })
    }

    private func siteInformationCard(for url: URL, origin: String, palette: AerPalette) -> some View {
        SiteInfoPopover(model: model, url: url, origin: origin, palette: palette,
                        dismiss: { siteInformationLocation = nil })
    }

    private func requestSiteDataClear() {
        guard model.canManageWebsites, let url = currentSiteURL else { return }
        let pageID = model.activeID
        let origin = SiteOrigin.key(url)
        Task {
            let scope = await model.websiteDataScope(for: url)
            guard model.canManageWebsites, model.activeID == pageID, SiteOrigin.key(currentSiteURL) == origin else { return }
            siteDataAlert = scope.clearTarget
        }
    }

    private var toolbarMenuShortcuts: [String: (key: String, modifiers: NSEvent.ModifierFlags)] {
        let overrides = appearance.shortcutOverrides
        let ids = ["history", "downloads", AerKeyboardShortcuts.reopenPageID, "settings", "new-private-window"]
        return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
            AerKeyboardShortcuts.bindings(for: id, overrides: overrides).first.map { (id, ($0.menuKey, $0.modifiers)) }
        })
    }

    private func navigationButtons(_ palette: AerPalette) -> some View {
        HStack(spacing: 2) {
            if showsConfiguredToolbarItem(.back) {
                AerIconButton(symbol: .back, label: AerText.back, palette: palette,
                              enabled: !model.isUtilityTabSelected && model.canGoBack,
                              isToolbarControl: true, action: model.goBack)
                    .inspectTabsLayout("toolbar-back")
            }
            if showsConfiguredToolbarItem(.forward) {
                AerIconButton(symbol: .forward, label: AerText.forward, palette: palette,
                              enabled: !model.isUtilityTabSelected && model.canGoForward,
                              isToolbarControl: true, action: model.goForward)
                    .inspectTabsLayout("toolbar-forward")
            }
            if showsConfiguredToolbarItem(.reload) {
                AerIconButton(symbol: model.loading ? .close : .reload, label: model.loading ? AerText.stop : AerText.reload,
                              palette: palette, enabled: !model.isUtilityTabSelected && !model.isNewPage,
                              isToolbarControl: true, action: model.reloadOrStop)
                    .inspectTabsLayout("toolbar-reload")
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .aerToolbarSurface()
        .modifier(ToolbarGlassSurface(enabled: usesGlass, strength: glassStrength, palette: palette))
    }

    private func navigationShift(in size: CGSize) -> CGFloat {
        appearance.navigationOnLeft ? 0 : -max(0, 415 - size.width / 2)
    }

    private func toolbarAddressWidth(_ address: String, in size: CGSize) -> CGFloat {
        let available = toolbarAddressSlot.width > 0 ? toolbarAddressSlot.width : min(300, max(106, size.width - 464))
        return min(540, available, ToolbarAddressMetrics.idealWidth(address))
    }

    private func toolbarAddressShift(in size: CGSize) -> CGFloat {
        guard toolbarAddressSlot.width > 0 else { return navigationShift(in: size) }
        return toolbarAddressSlot.midX - size.width / 2
    }

    private var privateBadge: some View {
        HStack(spacing: 4) {
            AerIcon(.privateWindow).frame(width: 13, height: 13)
            Text(AerText.privateMode)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .foregroundStyle(palette.accent)
        .frame(width: 78, height: 26)
        .background(palette.accent.opacity(0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(palette.accent.opacity(0.18), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AerText.privateMode)
        .accessibilityIdentifier("aer-private-mode")
        .help(AerText.privateHistory)
    }

    private func searchWidth(in size: CGSize) -> CGFloat {
        min(model.isNewPage ? 440 : 560, max(260, size.width - sidebarWidth(in: size) - 112))
    }

    private func searchTop(in size: CGSize) -> CGFloat {
        // Copy link sits 40 points above the expanded field's top. Reserve
        // space below the complete header so it cannot intercept tab clicks.
        let minimum = headerHeight + (model.isNewPage ? 24 : 52)
        return max(minimum, min(210, size.height * 0.22))
    }

    private func searchCenterY(in size: CGSize) -> CGFloat {
        if centersHomeField { return size.height / 2 }
        let homeOffset: CGFloat = model.isNewPage ? (appearance.showHomeLogo ? (model.isPrivate ? 108 : 100) : 58) : 0
        return searchTop(in: size) + homeOffset + 32
    }

    private func switchPreviewSpace(_ id: String) {
        guard id != model.previewSpaceID else { return }
        let fromIndex = model.previewSpaces.firstIndex(where: { $0.id == model.previewSpaceID }) ?? 0
        let toIndex = model.previewSpaces.firstIndex(where: { $0.id == id }) ?? 0
        spaceDirection = toIndex > fromIndex ? 1 : -1
        spaceTransitionToken += 1
        let token = spaceTransitionToken
        guard !reduceMotion, !model.isNewPage, let view = model.webView(for: model.activeID) else {
            spaceTransitionImage = nil
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { performSpaceSwitch(id) }
            return
        }
        let oldID = model.activeID
        let oldSpaceID = model.previewSpaceID
        // A busy WebKit process must not prevent a space switch indefinitely.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard token == spaceTransitionToken, model.activeID == oldID,
                  model.previewSpaceID == oldSpaceID else { return }
            spaceTransitionToken += 1
            spaceTransitionImage = nil
            performSpaceSwitch(id)
        }
        view.takeSnapshot(with: nil) { image, _ in
            guard token == spaceTransitionToken, oldID == model.activeID else { return }
            let fromIndex = model.previewSpaces.firstIndex(where: { $0.id == model.previewSpaceID }) ?? 0
            let toIndex = model.previewSpaces.firstIndex(where: { $0.id == id }) ?? 0
            let direction: CGFloat = toIndex > fromIndex ? -1 : 1
            spaceTransitionOffset = 0
            spaceTransitionImage = image
            spaceTransitionOpacity = image == nil ? 0 : 1
            performSpaceSwitch(id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard token == spaceTransitionToken else { return }
                withAnimation(.easeInOut(duration: 0.25)) { spaceTransitionOpacity = 0; spaceTransitionOffset = direction * 36 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if token == spaceTransitionToken { spaceTransitionImage = nil }
                }
            }
        }
    }

    private func performSpaceSwitch(_ id: String) {
        guard !reduceMotion else { model.previewSwitchSpace(id); return }
        spaceTabsVisible = false
        withAnimation(.easeInOut(duration: 0.24)) { model.previewSwitchSpace(id) }
        let token = spaceTransitionToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            guard token == spaceTransitionToken else { return }
            withAnimation(.easeOut(duration: 0.25)) { spaceTabsVisible = true }
        }
    }

    private var addressEntry: some View {
        HStack(spacing: 14) {
            Color.clear.frame(width: 19, height: 1).accessibilityHidden(true)
            AddressTextField(
                text: Binding(get: { model.searchText }, set: { value in
                    model.searchText = value
                    model.searchEdited = true
                    model.addressError = nil
                    model.searchExpanded = true
                    selectedResult = nil
                }),
                focusToken: "\(model.activeID):\(model.searchFocusToken):\(fieldSessionToken)",
                wantsFocus: showsField && !showsTabOverview && model.panel == nil &&
                    !model.tabsPinned && !model.welcomePresented && !model.preparingWelcome &&
                    !model.setupGuidePresented && !showingSpacesMenu,
                textColor: NSColor(searchPalette.ink),
                placeholderColor: NSColor(searchPalette.subtle),
                placeholderHidden: model.isNewPage,
                submit: submit,
                escape: {
                    if model.tabsPresented { model.dismissTabs() }
                    else { dismissSearch() }
                },
                moveSelection: moveSelection,
                focusChanged: { addressFocused = $0 }
            )
            .frame(height: 30)
            .overlay(alignment: .leading) {
                if model.isNewPage && model.searchText.isEmpty {
                    Text(AerText.address)
                        .font(.system(size: 14))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                        .padding(.leading, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .transaction { $0.animation = nil }
            AerIconButton(symbol: .forward, label: AerText.open, palette: searchPalette, action: submit)
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
        .contentShape(Rectangle())
        .searchClickTarget(showsField)
    }

    private func searchExtras(in size: CGSize) -> some View {
        let width = searchWidth(in: size)
        let listTop = searchCenterY(in: size) + 48
        return ZStack(alignment: .top) {
            if let link = model.currentPageLink {
                HStack {
                    Spacer()
                    CopyLinkButton(link: link, presented: showsField, palette: searchPalette,
                                   copy: { model.copyCurrentPageLink() })
                        .id(model.activeID)
                        .searchClickTarget(showsField)
                        .inspectTabsLayout("copy-link")
                }
                .frame(width: width)
                .position(x: size.width / 2, y: searchCenterY(in: size) - 58)
            }
            if model.isNewPage && appearance.showHomeLogo {
                if model.isPrivate {
                    homeLogo
                        .font(.system(size: 48, weight: .regular))
                        .fixedSize()
                        .frame(height: 88)
                        .position(x: size.width / 2, y: searchTop(in: size) + 44)
                } else {
                    homeLogo
                        .font(.system(size: 64, weight: .regular))
                        .fixedSize()
                        .frame(height: 84)
                        .position(x: size.width / 2, y: searchTop(in: size) + 42)
                }
            }
            if let error = model.addressError {
                Text(AerL10n.string(error))
                    .font(.system(size: 12))
                    .foregroundStyle(searchPalette.ink)
                    .frame(width: width - 16, alignment: .leading)
                    .accessibilityLabel(AerL10n.format("Address error: %@", AerL10n.string(error)))
                    .padding(.top, listTop)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var homeLogo: some View {
        HStack(alignment: .lastTextBaseline, spacing: 3) {
            Text("aer").tracking(-2)
            Text(".").foregroundStyle(showsCustomHomeImage ? Color.white : searchPalette.accent)
        }
        .foregroundStyle(showsCustomHomeImage ? Color.white : searchPalette.ink)
        .shadow(color: showsCustomHomeImage ? .black.opacity(0.75) : .clear, radius: 6, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("aer.")
        .inspectTabsLayout("home-logo")
    }

    private var homeSettingsButton: some View {
        Button { present(.settings) } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(chromePalette.ink)
                .frame(width: 32, height: 32)
                .background(chromePalette.floating.opacity(usesGlass ? 0 : 0.65), in: Circle())
                .modifier(ToolbarGlassSurface(enabled: usesGlass, strength: glassStrength, palette: chromePalette,
                                              interactive: !reduceMotion))
        }
        .buttonStyle(AerControlButtonStyle(palette: chromePalette, cornerRadius: 16, hitCornerRadius: 16))
        .accessibilityLabel(AerText.settings)
        .help("\(AerText.settings) · \(AerKeyboardShortcuts.displayKeys(for: "settings", overrides: appearance.shortcutOverrides))")
        .accessibilityIdentifier("aer-home-settings-recovery")
        .inspectTabsLayout("home-settings-recovery")
    }

    private func searchResults(in size: CGSize) -> some View {
        let width = searchWidth(in: size)
        let listTop = searchCenterY(in: size) + 48
        let errorSpace: CGFloat = model.addressError == nil ? 0 : 42
        let availableHeight = max(0, size.height - listTop - errorSpace - 20)
        let listHeight = model.isPrivate && model.isNewPage ? availableHeight : max(100, availableHeight)
        // A separate root layer hides the complete native accessibility subtree,
        // including NSScrollView descendants, while retaining prepared layout.
        return ZStack(alignment: .top) {
            resultsView(maxHeight: listHeight)
                .frame(width: width)
                .searchClickTarget(model.searchExpanded && !model.tabsPinned)
                .padding(.top, listTop + errorSpace)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func tabsLayer(in size: CGSize, icon: CGRect) -> some View {
        let width: CGFloat = 320
        let left = min(size.width - width - 12, max(12, icon.maxX - width))
        let opensAbove = docksToolbar && icon.midY > size.height / 2
        let minimumTop = toolbarHeight + 6
        let topBelow = max(minimumTop, icon.maxY + 12)
        let bottomAbove = icon.minY - 12
        let availableHeight = opensAbove ? bottomAbove - minimumTop : size.height - topBelow - 12
        let contentHeight = CGFloat(model.topLevelPages.count) * 62 + 122
        let height = max(0, min(392, min(availableHeight, max(184, contentHeight))))
        let top = opensAbove ? bottomAbove - height : topBelow
        // The card grows from the actual toolbar control, even after resizing.
        let origin = UnitPoint(x: (icon.midX - left) / width, y: (icon.midY - top) / max(1, height))
        return ZStack(alignment: .topLeading) {
            if model.tabsPresented && height > 0 {
                if model.tabsPinned {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { model.dismissTabs() }
                        .padding(.top, headerHeight)
                }
                TabsDrawer(model: model, palette: palette, dismiss: { model.dismissTabs() }, openOverview: tabDrawerOverviewAction)
                    .frame(height: height)
                    .inspectTabsLayout("popup")
                    .shadow(color: palette.shadow, radius: 14, x: 0, y: 7)
                    .transition(tabsTransition(origin: origin))
                    .padding(.top, 12)
                    .contentShape(Rectangle())
                    .onHover(perform: model.hoverTabsPopup)
                    .padding(.top, top - 12)
                    .padding(.leading, left)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .animation(AerControlMotion.panel(reduceMotion: reduceMotion), value: model.tabsPresented)
    }

    private var tabDrawerOverviewAction: (() -> Void)? {
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        model.canOpenTabOverview ? { model.toggleTabOverview() } : nil
        #else
        nil
        #endif
    }

    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    private var overviewAnimates: Bool { appearance.interfaceAnimations && !reduceMotion }

    private struct OverviewWallpaperKey: Equatable {
        let size: CGSize
        let style: HomeBackground
        let colors: HomeBackgroundColors
        let dark: Bool
        let image: ObjectIdentifier?
    }

    private var overviewWallpaperKey: OverviewWallpaperKey {
        OverviewWallpaperKey(size: overviewCanvasSize, style: homeBackground, colors: appearance.homeColors,
                             dark: (preferredScheme ?? systemScheme) == .dark, image: model.customHomeImage.map(ObjectIdentifier.init))
    }

    private var overviewArtwork: AnyView? {
        guard !model.isPrivate, homeBackground != .none else { return nil }
        if let overviewWallpaper, overviewWallpaperRenderedKey == overviewWallpaperKey {
            return AnyView(Image(nsImage: overviewWallpaper).resizable().interpolation(.medium))
        }
        // On immediate first use, prefer the current artwork without blur to
        // blocking the gesture or displaying a stale wallpaper.
        return AnyView(homeArtworkSurface(appearance.homeColors))
    }

    private func warmOverviewWallpaper() async {
        let key = overviewWallpaperKey
        guard !model.isPrivate, key != overviewWallpaperRenderedKey, key.style != .none,
              TabOverviewWallpaperRaster.targetSize(key.size) != nil else { return }
        try? await Task.sleep(for: .milliseconds(220))
        guard !Task.isCancelled, !showsTabOverview, key == overviewWallpaperKey,
              key != overviewWallpaperRenderedKey else { return }
        if let prepared = TabOverviewWallpaperRaster.make(artwork: homeArtworkSurface(key.colors), size: key.size) {
            overviewWallpaper = prepared
            overviewWallpaperRenderedKey = key
        }
    }

    private var overviewToolbarProgress: CGFloat {
        overviewAnimates && (overviewSettling || overviewReverseID != nil) ? overviewProgress : 0
    }

    private func overviewDirection(at point: CGPoint, modifiers: NSEvent.ModifierFlags,
                                   size: CGSize) -> TabOverviewPinch.Direction? {
        let scope = TabOverviewGesturePreference.scope
        let modified: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        guard scope != .disabled, modifiers.intersection(modified).isEmpty, !overviewSettling, overviewArrangement.draggingID == nil,
              CGRect(origin: .zero, size: size).contains(point) else { return nil }
        if showsTabOverview { return overviewProgress >= 0.99 ? .closing : nil }
        guard model.canOpenTabOverview, !suppressesTabHover, !showingSpaceAppearance else { return nil }
        return .opening
    }

    private func tabOverviewHover(_ id: String, _ inside: Bool) {
        guard overviewReverseID == nil, !overviewSettling else { return }
        if inside { overviewHoveredID = id }
        else if overviewHoveredID == id { overviewHoveredID = nil }
    }

    private func captureOverviewVisiblePages() {
        guard !model.isPrivate, !model.isUtilityTabSelected, !showsTabOverview else { return }
        for id in model.visiblePageIDs {
            if let view = model.tabOverviewLiveWebView(for: id) { overviewSnapshots.capture(id: id, view: view) }
        }
    }

    private func scheduleOverviewCapture() {
        overviewCaptureTask?.cancel()
        guard !model.isPrivate, !model.isUtilityTabSelected, !showsTabOverview else { return }
        let ids = model.visiblePageIDs
        overviewCaptureTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, !showsTabOverview, model.visiblePageIDs == ids else { return }
            captureOverviewVisiblePages()
        }
    }

    private func overviewItem(for page: PageRecord) -> TabOverviewItem {
        let url = URL(string: page.url)
        let name = TabOverviewLabels.title(url: url, fallback: page.title.isEmpty ? AerText.newPage : page.title)
        let id = model.tabFocusedPageID(page.id)
        if let split = model.tabOverviewSplitLayout(for: page.id) {
            let members = Dictionary(uniqueKeysWithValues: model.pages.filter { split.pageIDs.contains($0.id) }.map { ($0.id, $0) })
            let sites = split.pageIDs.map { memberID in
                let member = members[memberID]
                let url = member.flatMap { URL(string: $0.url) }
                return TabOverviewLabels.title(url: url, fallback: AerText.newPage)
            }
            let title = sites.prefix(2).joined(separator: " · ") + (sites.count > 2 ? " +\(sites.count - 2)" : "")
            let thumbnail = TabOverviewSplitPreview.make(layout: split, imageFor: { id in
                guard !model.isPrivate, let member = members[id] else { return nil }
                return overviewSnapshots.image(for: id, url: URL(string: member.url))
            }, titleFor: { id in
                guard let index = split.pageIDs.firstIndex(of: id) else { return AerText.newPage }
                return sites[index]
            }, canvas: overviewLastContentSize)
            return TabOverviewItem(id: page.id, title: title, subtitle: "", image: thumbnail, icon: nil, paneCount: split.pageIDs.count)
        }
        let snapshot = model.isPrivate ? nil : overviewSnapshots.image(for: id, url: url)
        return TabOverviewItem(id: page.id, title: name, subtitle: url?.host ?? "", image: snapshot, icon: model.tabIcon(page.id))
    }

    private func beginTabOverview() -> Bool {
        guard model.canOpenTabOverview, !showsTabOverview, tabDrag.draggingID == nil else { return false }
        let pages = model.topLevelPages
        model.dismissTabs(restoreSearch: false)
        model.dismissPageFind()
        model.passwords.dismiss()
        tabHover.cancel()
        if model.searchExpanded { dismissSearch() }
        overviewRevision += 1
        overviewFocusedID = model.activeTabID
        overviewArrangement.reduceMotion = !overviewAnimates
        overviewArrangement.sync(ids: pages.map(\.id), scope: model.previewSpaceID)
        overviewItems = pages.map { overviewItem(for: $0) }
        model.tabOverviewLiveWebView(for: model.activeID)?.window?.makeFirstResponder(nil)
        // Cached thumbnails are enough here. Do not start WebKit captures
        // on the same frames that mount and animate the overview.
        overviewCaptureTask?.cancel()
        return showsTabOverview
    }

    private func overviewTarget(at point: CGPoint, size: CGSize, contentBounds: CGRect) -> TabOverviewInput.PointerTarget? {
        guard !overviewItems.isEmpty else { return nil }
        let layout = TabOverviewLayout(size: size, contentBounds: contentBounds, count: overviewItems.count)
        let slots = overviewItems.indices.map { layout.frame(at: $0) }
        let index: Int?
        if layout.contentHeight <= size.height {
            index = overviewItems.indices.first { index in
                let slot = overviewArrangement.slot(for: overviewItems[index].id, fallback: index)
                guard slots.indices.contains(slot) else { return false }
                let frame = slots[slot]
                return CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                              height: frame.height + TabOverviewLayout.captionHeight).contains(point)
            }
        } else {
            index = overviewItems.firstIndex { $0.id == overviewHoveredID }
        }
        guard let index else { return nil }
        return .init(id: overviewItems[index].id, slots: slots)
    }

    private func updateOverviewPinch(_ direction: TabOverviewPinch.Direction, value: CGFloat, at point: CGPoint,
                                     size: CGSize, contentBounds: CGRect) {
        guard !overviewSettling else { return }
        switch direction {
        case .opening:
            if !showsTabOverview {
                guard beginTabOverview() else { return }
                // Mount at the resting size before handing control to the
                // fingers, even if the first event covers the whole distance.
                overviewPinchBeforeMount = value
                overviewOpenAfterMount = true
            } else if overviewOpenAfterMount {
                overviewPinchBeforeMount = value
            } else {
                followOverviewPinch(value)
            }
        case .closing:
            guard showsTabOverview else { return }
            if overviewReverseID == nil {
                let target = overviewTarget(at: point, size: size, contentBounds: contentBounds)?.id ?? model.activeTabID
                overviewReverseID = target
                overviewFocusedID = target
            }
            if value >= 1 {
                // Commit at the physical end instead of parking near the
                // destination until AppKit sends the eventual lift.
                finishTabOverview(choosing: overviewReverseID, fromPinch: true)
            } else {
                followOverviewPinch(1 - value)
            }
        }
    }

    private func followOverviewPinch(_ value: CGFloat) {
        guard overviewAnimates, value != overviewProgress else { return }
        let jump = abs(value - overviewProgress)
        // Coalesce rapid samples around the current presentation, but let a
        // coarse device event still traverse the entire visual distance.
        let smoothing = Animation.interactiveSpring(response: jump > 0.35 ? 0.32 : 0.15,
                                                    dampingFraction: 1, blendDuration: 0.07)
        withAnimation(smoothing) { overviewProgress = value }
    }

    private func finishOverviewPinch(_ direction: TabOverviewPinch.Direction, _ committed: Bool) {
        guard !overviewSettling else { return }
        switch (direction, committed) {
        case (.opening, true):
            if overviewOpenAfterMount { overviewPinchBeforeMount = 1 }
            else { settleTabOverviewOpen() }
        case (.opening, false): finishTabOverview(fromPinch: true)
        case (.closing, true): finishTabOverview(choosing: overviewReverseID, fromPinch: true)
        case (.closing, false): settleTabOverviewOpen(restoreFocus: true)
        }
    }

    private func startTabOverviewEntry() {
        guard !overviewSettling, beginTabOverview() else { return }
        overviewOpenAfterMount = true
    }

    private func animateTabOverviewEntry() {
        guard showsTabOverview, !overviewSettling else { return }
        if let start = overviewPinchBeforeMount {
            overviewPinchBeforeMount = nil
            if overviewAnimates { followOverviewPinch(start) }
            else if start >= 1 { overviewProgress = 1 }
            return
        }
        withAnimation(overviewAnimates ? .timingCurve(0.27, 0.63, 0.22, 1, duration: 0.49) : nil) {
            overviewProgress = 1
        }
    }

    private func settleTabOverviewOpen(restoreFocus: Bool = false) {
        guard showsTabOverview, !overviewSettling else { return }
        let revision = overviewRevision
        withAnimation(overviewAnimates ? .spring(response: 0.46, dampingFraction: 0.95) : nil,
                      completionCriteria: .logicallyComplete) {
            overviewProgress = 1
        } completion: {
            if restoreFocus && overviewRevision == revision && !overviewSettling {
                overviewReverseID = nil
                overviewFocusedID = model.activeTabID
            }
        }
    }

    private func finishTabOverview(choosing id: String? = nil, fromPinch: Bool = false) {
        guard showsTabOverview, !overviewSettling else { return }
        overviewSettling = true
        if let id, overviewItems.contains(where: { $0.id == id }), model.topLevelPages.contains(where: { $0.id == id }) {
            overviewFocusedID = id
            model.activateTab(id)
        }
        let revision = overviewRevision
        // Commit the target pane to the live surface before the hero uncovers it.
        // A UI cycle here lets WebKit mount without an old-page flash on a click.
        if overviewAnimates, id != nil {
            DispatchQueue.main.async { animateTabOverviewExit(revision: revision, fromPinch: fromPinch) }
        } else {
            animateTabOverviewExit(revision: revision, fromPinch: fromPinch)
        }
    }

    private func animateTabOverviewExit(revision: Int, fromPinch: Bool) {
        guard overviewRevision == revision && overviewSettling else { return }
        let duration = fromPinch ? 0.16 + 0.34 * Double(overviewProgress) : 0.44 + 0.13 * Double(overviewProgress)
        withAnimation(overviewAnimates ? .timingCurve(0.22, 0.66, 0.21, 1, duration: duration) : nil,
                      completionCriteria: .logicallyComplete) {
            overviewProgress = 0
        } completion: {
            guard overviewRevision == revision else { return }
            resetTabOverview()
            scheduleOverviewCapture()
            if !showsField { returnFocusToPage() }
        }
    }

    private func resetTabOverview() {
        overviewArrangement.cancelDrag()
        overviewRevision += 1
        overviewItems = []
        overviewContentBounds = .zero
        overviewProgress = 0
        overviewHoveredID = nil
        overviewReverseID = nil
        overviewSettling = false
        overviewOpenAfterMount = false
        overviewPinchBeforeMount = nil
    }
    #endif

    private func tabsTransition(origin: UnitPoint) -> AnyTransition {
        let motion = AnyTransition.scale(scale: 0.96, anchor: origin)
            .combined(with: .offset(y: -5))
            .combined(with: .opacity)
        let dismissal: Animation? = reduceMotion ? nil : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.14)
        return .asymmetric(insertion: motion, removal: motion.animation(dismissal))
    }

    private func resultsView(maxHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    resultGroup(.page, title: AerText.openPages)
                    resultGroup(.bookmark, title: AerL10n.string("Bookmarks"))
                    resultGroup(.visit, title: AerText.history)
                    if results.isEmpty {
                        Text(AerText.noResults)
                            .font(.system(size: 12))
                            .foregroundStyle(searchPalette.subtle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
                .padding(8)
            }
            .frame(height: min(maxHeight, max(62, CGFloat(results.count) * 52 + CGFloat(Set(results.map(\.kind)).count) * 31 + 16)))
            .background(searchSurface ?? searchPalette.floating, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(searchPalette.rule, lineWidth: 1))
            .shadow(color: searchPalette.shadow, radius: 22, x: 0, y: 8)
            .onChange(of: selectedResult) { _, selected in
                if let selected { proxy.scrollTo(selected, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private func resultGroup(_ kind: SearchResult.Kind, title: String) -> some View {
        let items = results.filter { $0.kind == kind }
        if !items.isEmpty {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(searchPalette.subtle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
            ForEach(items) { result in
                let space = result.kind == .page ? model.searchResultSpaceName(for: result.id) : nil
                let detail = [displayDomain(result.url), space].compactMap { $0 }.joined(separator: " · ")
                HStack(spacing: 4) {
                    Button { activate(result) } label: {
                        HStack(spacing: 12) {
                            resultIcon(result)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(displayTitle(result.title, result.url))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(searchPalette.ink)
                                    .lineLimit(1)
                                Text(detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(searchPalette.subtle)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if result.kind == .page && result.id == model.activeID {
                                Circle().fill(searchPalette.accent).frame(width: 5, height: 5)
                                    .accessibilityLabel(AerL10n.string("Active tab"))
                            }
                        }
                        .padding(.leading, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(displayTitle(result.title, result.url)), \(detail)")
                    .accessibilityValue(result.kind == .page && result.id == model.activeID ? AerL10n.string("Active tab") : "")
                    if result.kind == .page && space == nil {
                        AerIconButton(symbol: .close, label: "\(AerText.closePage): \(displayTitle(result.title, result.url))", palette: searchPalette) {
                            model.closePage(result.id)
                        }
                        .padding(.trailing, 6)
                    } else if result.kind != .page {
                        AerIcon(.externalArrow)
                            .frame(width: 12, height: 12)
                            .foregroundStyle(searchPalette.subtle)
                            .padding(.trailing, 16)
                            .accessibilityHidden(true)
                    } else {
                        Color.clear.frame(width: 12).accessibilityHidden(true)
                    }
                }
                .background((selectedResult == result.key ? searchPalette.accent.opacity(0.15) :
                             hoveredResult == result.key ? searchPalette.accent.opacity(0.06) : .clear),
                            in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selectedResult == result.key ? searchPalette.accent.opacity(0.3) : .clear, lineWidth: 1)
                    .allowsHitTesting(false))
                .onHover { inside in
                    if inside { hoveredResult = result.key }
                    else if hoveredResult == result.key { hoveredResult = nil }
                }
                .id(result.key)
            }
        }
    }

    private func resultIcon(_ result: SearchResult) -> some View {
        let pageID = result.kind == .page ? result.id : model.pages.first(where: { $0.url == result.url })?.id
        let icon = pageID.flatMap { model.tabIcon($0) }
        return ZStack {
            RoundedRectangle(cornerRadius: 8).fill(searchPalette.accent.opacity(0.08))
            if let icon {
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
                    .frame(width: 18, height: 18)
            } else {
                AerIcon(result.symbol).frame(width: 15, height: 15).foregroundStyle(searchPalette.subtle)
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var statusMessages: some View {
        VStack(spacing: 8) {
            if let error = model.pageError {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(palette.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AerText.pageFailed).font(.system(size: 12, weight: .medium))
                        Text(AerL10n.string(error)).font(.system(size: 11)).foregroundStyle(palette.subtle).lineLimit(3)
                    }
                    Spacer(minLength: 12)
                    Button(AerText.retry, action: model.reloadOrStop).buttonStyle(.borderless)
                }
                .padding(14)
                .frame(maxWidth: 640)
                .background(palette.floating, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.rule, lineWidth: 1))
            }
            if let error = model.sessionSaveError ?? model.storageError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                    Text("\(model.sessionSaveError != nil ? AerL10n.string("Couldn't save your session") : AerText.storageFailed): \(AerL10n.string(error))").lineLimit(3)
                    if model.sessionSaveError != nil {
                        Spacer(minLength: 12)
                        Button(AerText.retry, action: model.retrySessionSaving)
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("aer-session-save-retry")
                    } else if model.needsStorageRecovery {
                        Spacer(minLength: 12)
                        Button(AerText.retry) { Task { await model.restore() } }
                            .buttonStyle(.borderless)
                            .disabled(model.restoringStorage)
                            .accessibilityIdentifier("aer-storage-retry")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(palette.subtle)
                .padding(12)
                .frame(maxWidth: 640, alignment: .leading)
                .background(palette.floating, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func moveSelection(_ direction: Int) {
        if !model.searchExpanded { model.searchExpanded = true }
        let available = results
        guard !available.isEmpty else { return }
        if let selectedResult, let index = available.firstIndex(where: { $0.key == selectedResult }) {
            self.selectedResult = available[min(available.count - 1, max(0, index + direction))].key
        } else {
            selectedResult = direction > 0 ? available.first?.key : available.last?.key
        }
    }

    private func submit() {
        if let selectedResult, let result = results.first(where: { $0.key == selectedResult }) {
            activate(result)
        } else if showsToolbarAddress && !model.searchEdited {
            dismissSearch()
        } else {
            model.submitSearch()
        }
    }

    private func activate(_ result: SearchResult) {
        selectedResult = nil
        if result.kind == .page {
            model.activateSearchPage(result.id)
            if model.activeID == result.id { returnFocusToPage() }
        } else {
            openURL(result.url)
        }
        if !model.isNewPage { model.dismissSearch() }
    }

    private func openURL(_ string: String) {
        guard let url = URL(string: string) else { return }
        model.navigate(url)
    }

    private func dismissSearch() {
        selectedResult = nil
        if model.isNewPage {
            // Escape preserves both text and the centered field on a new page.
            model.searchExpanded = false
        } else {
            model.dismissSearch()
            returnFocusToPage()
        }
    }

    private func returnFocusToPage() {
        let pageID = model.activeID
        // The selected WebView must first join its hosting window. Recheck the
        // destination so a rapid tab switch or reopened search keeps its focus.
        DispatchQueue.main.async {
            guard model.activeID == pageID, !model.isUtilityTabSelected, !showsField, !showsTabOverview, model.panel == nil, !model.tabsPinned, !model.welcomePresented, !model.preparingWelcome,
                  let webView = model.webView(for: pageID), let window = webView.window else { return }
            // A native pane click has already focused its DOM input. Preserve
            // that caret, while tab/keyboard selection must focus the new pane.
            if let responder = window.firstResponder as? NSView,
               responder === webView || responder.isDescendant(of: webView) { return }
            window.makeFirstResponder(webView)
        }
    }

    private func present(_ panel: BrowserPanel) {
        guard !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy else { return }
        guard !model.isPrivate || panel != .history else { return }
        if panel == .settings { model.openSettings(); return }
        model.dismissTabs(restoreSearch: false)
        if !model.isNewPage { model.dismissSearch() }
        model.panel = panel
    }
}

/// The retiring toolbar may still be painted by the compositor, but has
/// no active hit targets, accessibility elements, or popup anchors.
@MainActor private struct ToolbarDockSlotGate<Content: View>: View {
    @ObservedObject var model: BrowserModel
    let docked: Bool
    let canAct: @MainActor () -> Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        let active = model.preferences.appearance.docksToolbarButtons == docked &&
                     model.preferences.appearance.tabLayout.hasResizableSidebar
        content()
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .transformPreference(TabsPopupAnchorKey.self) { if !active { $0 = nil } }
            .transformPreference(DownloadShelfAnchorKey.self) { if !active { $0 = nil } }
            .environment(\.toolbarDockActionGate, canAct)
    }
}

private struct ToolbarDockActionGateKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Bool)? = nil
}

private struct ToolbarDockPaintOpacityKey: EnvironmentKey {
    static let defaultValue = 1.0
}

private struct ToolbarDockOwnsMaterialKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    fileprivate var toolbarDockOwnsMaterial: Bool {
        get { self[ToolbarDockOwnsMaterialKey.self] }
        set { self[ToolbarDockOwnsMaterialKey.self] = newValue }
    }

    var toolbarDockPaintOpacity: Double {
        get { self[ToolbarDockPaintOpacityKey.self] }
        set { self[ToolbarDockPaintOpacityKey.self] = newValue }
    }

    var toolbarDockActionGate: (@MainActor () -> Bool)? {
        get { self[ToolbarDockActionGateKey.self] }
        set { self[ToolbarDockActionGateKey.self] = newValue }
    }
}

/// The controls use fixed top/bottom anchors, independent of the scroll
/// viewport. Only the space occupied by the tab rows interpolates.
private struct ToolbarSidebarReflow: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let width = bounds.width
        let top = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let bottom = subviews[2].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let available = bounds.height
        let fraction = min(1, max(0, progress))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                          proposal: ProposedViewSize(width: width, height: top))
        subviews[2].place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom,
                          proposal: ProposedViewSize(width: width, height: bottom))
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + top * fraction), anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: max(0, available - (top + bottom) * fraction)))
    }
}

private enum ToolbarDockItem: CaseIterable { case navigation, spaces, actions }

private struct ToolbarDockSlotsKey: PreferenceKey {
    static var defaultValue: [ToolbarDockItem: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [ToolbarDockItem: Anchor<CGRect>],
                       nextValue: () -> [ToolbarDockItem: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, latest in latest }
    }

    static func capsuleWidth(buttonCount: Int, controlWidth: CGFloat) -> CGFloat {
        CGFloat(buttonCount) * controlWidth + CGFloat(max(0, buttonCount - 1)) * 2 + 8
    }
}

private struct ToolbarDockSlot: ViewModifier {
    let item: ToolbarDockItem
    let mounted: Bool

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .anchorPreference(key: ToolbarDockSlotsKey.self, value: .bounds) { mounted ? [item: $0] : [:] }
    }
}

@MainActor private struct ToolbarDockActionsSlot: View {
    @ObservedObject var manager: DownloadManager
    let otherButtons: Int
    let showsDownloads: Bool
    let visibility: DownloadButtonVisibility
    let downloadsPresented: Bool
    let controlWidth: CGFloat

    var body: some View {
        let hasDownload = showsDownloads && visibility.showsButton(activeCount: manager.activeCount, presented: downloadsPresented)
        Color.clear
            .frame(width: ToolbarDockSlotsKey.capsuleWidth(buttonCount: otherButtons + (hasDownload ? 1 : 0),
                                                          controlWidth: controlWidth), height: 36)
    }
}

private struct ToolbarAddressSlotKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct SidebarCardSurface: View {
    let palette: AerPalette
    let dark: Bool
    let wallpaperGlass: Double
    let reduceTransparency: Bool
    var photoGlass = false
    var liquidPhotoGlass = false

    @ViewBuilder var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        if photoGlass && liquidPhotoGlass && !reduceTransparency {
            Group {
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: shape)
                } else {
                    shape.fill(.regularMaterial)
                        .overlay { shape.strokeBorder(palette.ink.opacity(0.11)) }
                }
            }
            .inspectTabsLayout("photo-sidebar-liquid-glass")
        } else if photoGlass && !reduceTransparency {
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.38), .clear, .black.opacity(0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
        } else {
            let tint = wallpaperGlass > 0 ? Color(hex: dark ? 0x161D23 : 0xEAF0F4) : palette.canvas
            let fillOpacity = reduceTransparency ? 1 : 0.94 - wallpaperGlass * 0.30
            shape.fill(tint.opacity(fillOpacity))
                .overlay {
                    shape.fill(LinearGradient(colors: [Color.white.opacity(reduceTransparency ? 0 : 0.13), .clear],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .overlay { shape.strokeBorder(palette.ink.opacity(0.11)) }
                .shadow(color: .black.opacity(0.13), radius: 6, y: 2)
        }
    }
}

private struct SearchResult: Identifiable {
    enum Kind: Hashable { case page, bookmark, visit }
    let key: String
    let kind: Kind
    let id: String
    let title: String
    let url: String
    var symbol: AerIcon.Symbol {
        switch kind {
        case .page: return url.isEmpty ? .page : .globe
        case .bookmark: return .page
        case .visit: return .history
        }
    }
}

struct ToolbarGlassSurface: ViewModifier {
    let enabled: Bool
    let strength: Double
    let palette: AerPalette
    var interactive = false
    @Environment(\.toolbarDockOwnsMaterial) private var ownsMaterial

    @ViewBuilder func body(content: Content) -> some View {
        if !enabled || ownsMaterial {
            content
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(palette.floating.opacity(0.82 * (1 - strength)))
                .interactive(interactive), in: Capsule())
        } else {
            content.background {
                Capsule().fill(.regularMaterial)
                    .overlay(Capsule().strokeBorder(palette.rule.opacity(0.75), lineWidth: 1))
                    .opacity(strength)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

@MainActor private struct ToolbarUpdateButton: View {
    @ObservedObject var status: BrowserRootView.UpdateControl.Status
    let palette: AerPalette
    let reduceMotion: Bool
    private let action: () -> Void
    private let cancel: () -> Void

    init(control: BrowserRootView.UpdateControl, palette: AerPalette, reduceMotion: Bool) {
        status = control.status
        self.palette = palette
        self.reduceMotion = reduceMotion
        action = control.action
        cancel = control.cancel
    }

    var body: some View {
        Group {
            if let phase = status.phase {
                Group {
                    if phase == .ready {
                        Button(action: action) {
                            Text(AerL10n.string("Update"))
                                .padding(.horizontal, 11)
                                .frame(height: 26)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 13,
                                                           pressScale: reduceMotion ? 1 : 0.96, hitCornerRadius: 13))
                        .accessibilityIdentifier("aer-toolbar-update")
                        .inspectTabsLayout("toolbar-update")
                        .transition(phaseTransition)
                    } else {
                        HStack(spacing: 5) {
                            activity(phase)
                                .id(phase.step)
                                .transition(phaseTransition)
                            if phase.isCancellable {
                                Button(action: cancel) {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .semibold))
                                        .frame(width: 20, height: 24)
                                        .contentShape(Circle())
                                }
                                .aerInteractive(hitCornerRadius: 10)
                                .accessibilityLabel(AerL10n.string("Cancel"))
                                .accessibilityIdentifier("aer-toolbar-update-cancel")
                                .inspectTabsLayout("toolbar-update-cancel")
                            }
                        }
                        .padding(.leading, 9)
                        .padding(.trailing, phase.isCancellable ? 2 : 10)
                        .frame(height: 26)
                        .transition(phaseTransition)
                    }
                }
                .background(palette.ink.opacity(0.10), in: Capsule())
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(palette.ink)
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.79), value: status.phase?.step)
    }

    private var phaseTransition: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .offset(y: 4))
    }

    private func activity(_ phase: BrowserRootView.UpdateControl.Phase) -> some View {
        HStack(spacing: 5) {
            activityIcon(phase)
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
            switch phase {
            case .downloading(let percent):
                Text(AerL10n.format("%d%%", percent))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .accessibilityLabel(AerL10n.string("Update download progress"))
                    .accessibilityValue(AerL10n.format("%d%%", percent))
            case .verifying: Text(AerL10n.string("Verifying…"))
            case .installing: Text(AerL10n.string("Installing…"))
            case .restarting: Text(AerL10n.string("Restarting…"))
            case .ready: EmptyView()
            }
        }
        .accessibilityIdentifier("aer-toolbar-update-progress")
        .inspectTabsLayout("toolbar-update-progress")
    }

    @ViewBuilder private func activityIcon(_ phase: BrowserRootView.UpdateControl.Phase) -> some View {
        if case let .downloading(percent) = phase {
            Circle()
                .strokeBorder(palette.ink.opacity(0.20), lineWidth: 1.5)
                .overlay {
                    Circle()
                        .trim(from: 0, to: CGFloat(percent) / 100)
                        .stroke(palette.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: percent)
                }
        } else if phase == .restarting {
            Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
        } else if reduceMotion {
            Circle().strokeBorder(palette.ink.opacity(0.5), lineWidth: 1.5)
        } else {
            ProgressView().controlSize(.mini).scaleEffect(0.65)
        }
    }
}

private struct AerIconButton: View {
    @Environment(\.toolbarDockActionGate) private var canAct
    @Environment(\.toolbarDockPaintOpacity) private var dockPaint
    let symbol: AerIcon.Symbol
    let label: String
    let palette: AerPalette
    var enabled = true
    var isToolbarControl = false
    var controlWidth: CGFloat = 32
    let action: () -> Void

    var body: some View {
        let button = Button {
            if canAct?() != false { action() }
        } label: {
            AerIcon(symbol)
                .frame(width: 18, height: 18)
                .foregroundStyle(palette.ink.opacity(dockPaint))
                .frame(width: controlWidth, height: 32)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        Group {
            if isToolbarControl {
                button.aerInteractive(hitCornerRadius: 8)
            } else {
                button.buttonStyle(AerControlButtonStyle(palette: palette, hitCornerRadius: 8))
            }
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
        .help(label)
    }
}

@MainActor
private struct BrowserPanelView: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(AerText.history).font(.system(size: 20, weight: .medium))
                Spacer()
                AerIconButton(symbol: .close, label: AerText.close, palette: palette) { model.panel = nil }
            }
            .padding(24)
            Rectangle().fill(palette.rule).frame(height: 1)
            Group {
                if model.isPrivate { emptyState(AerText.privateHistory, symbol: .privateWindow) }
                else { history }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(palette.ink)
        .background(palette.canvas)
        .tint(palette.controlAccent)
        .frame(width: 560, height: 480)
        .onExitCommand { model.panel = nil }
    }

    private var history: some View {
        VStack(spacing: 0) {
            if model.history.isEmpty {
                emptyState(AerText.noHistory, symbol: .history)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(model.history) { visit in
                            Button { open(visit.url) } label: {
                                panelRow(title: visit.title, url: visit.url, symbol: .history, detail: Date(timeIntervalSince1970: visit.visitedAt).formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(Locale(identifier: model.preferences.language == "ru" ? "ru_RU" : "en_US"))))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                }
                HStack {
                    Spacer()
                    Button(AerText.clearHistory, role: .destructive, action: model.clearHistory)
                        .buttonStyle(.borderless)
                }
                .padding(20)
            }
        }
    }

    private func panelRow(title: String, url: String, symbol: AerIcon.Symbol, detail: String?) -> some View {
        HStack(spacing: 12) {
            AerIcon(symbol).frame(width: 18, height: 18).foregroundStyle(palette.subtle).frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(displayTitle(title, url)).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(url).font(.system(size: 11)).foregroundStyle(palette.subtle).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let detail { Text(detail).font(.system(size: 10)).foregroundStyle(palette.subtle) }
        }
        .padding(12)
        .contentShape(Rectangle())
    }

    private func emptyState(_ title: String, symbol: AerIcon.Symbol) -> some View {
        VStack(spacing: 14) {
            AerIcon(symbol).frame(width: 32, height: 32)
            Text(title).font(.system(size: 13))
        }
        .foregroundStyle(palette.subtle)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open(_ value: String) {
        guard let url = URL(string: value) else { return }
        model.panel = nil
        model.navigate(url)
    }
}

private func displayTitle(_ title: String, _ url: String) -> String {
    url.isEmpty ? AerText.newPage : (title.isEmpty ? displayDomain(url) : title)
}

private func displayDomain(_ value: String) -> String {
    guard !value.isEmpty else { return AerText.blankPage }
    guard let host = URL(string: value)?.host else { return value }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

/// Observe page tools independently so typing a find query does not redraw the
/// browser's tab/split/search tree and cannot overlap a password offer.
@MainActor private struct PageAccessoryView: View {
    @ObservedObject var find: PageFindController
    @ObservedObject var passwords: PasswordManager
    let palette: AerPalette
    let isPrivate: Bool
    let fillStyle: PasswordPromptView.FillStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if find.presented {
                PageFindView(controller: find, palette: palette)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -4)))
            } else if !isPrivate {
                PasswordPromptView(manager: passwords, palette: palette, fillStyle: fillStyle)
            }
        }
        .animation(AerControlMotion.panel(reduceMotion: reduceMotion), value: find.presented)
    }
}

enum SpaceMarkers {
    static let colors: [Color] = [.indigo, .blue, .teal, .orange, .pink, .purple]
    static let symbols = ["square.stack.3d.up.fill", "house.fill", "briefcase.fill", "book.closed.fill", "heart.fill", "sparkles"]
}

private struct SpaceChoiceButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct SpaceNameField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let submit: () -> Void
    let cancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.delegate = context.coordinator
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeKey()
            window.makeFirstResponder(field)
        }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SpaceNameField
        init(_ parent: SpaceNameField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) { parent.submit(); return true }
            if selector == #selector(NSResponder.cancelOperation(_:)) { parent.cancel(); return true }
            return false
        }
    }
}

private func cookieRemovalMessage(for domain: String) -> String {
    AerL10n.format("Remove cookies for %@ and its subdomains? You may be signed out.", domain)
}

private extension BrowserModel.SiteDataScope.ClearTarget {
    var title: String {
        switch self {
        case .empty: return AerL10n.string("No website data stored.")
        case .record(let record): return AerL10n.format("Clear data for %@?", record.displayName)
        case .cookies(let domain): return AerL10n.format("Clear cookies for %@?", domain)
        }
    }

    var message: String? {
        switch self {
        case .empty: return nil
        case .record:
            return AerL10n.string("This clears cookies, cache and other data, including subdomains. You may be signed out.")
        case .cookies(let domain):
            return cookieRemovalMessage(for: domain)
        }
    }
}

@MainActor struct SitePermissionPicker: View {
    @ObservedObject var model: BrowserModel
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    let origin: String
    let keyPath: WritableKeyPath<SitePermissions, SitePermissionChoice>

    var body: some View {
        Picker(title, selection: Binding(get: {
            model.sitePermissions(forOrigin: origin)[keyPath: keyPath]
        }, set: { choice in
            guard isEnabled else { return }
            var permissions = model.sitePermissions(forOrigin: origin)
            permissions[keyPath: keyPath] = choice
            model.setSitePermissions(permissions, forOrigin: origin)
        })) {
            ForEach(SitePermissionChoice.allCases) { choice in
                Text(choiceTitle(choice)).tag(choice)
            }
        }
        .labelsHidden()
    }

    private func choiceTitle(_ choice: SitePermissionChoice) -> String {
        switch choice {
        case .ask: return AerL10n.string("Ask")
        case .allow: return AerL10n.string("Allow")
        case .block: return AerL10n.string("Block")
        }
    }
}

@MainActor private struct SiteInfoPopover: View {
    @ObservedObject var model: BrowserModel
    let url: URL
    let origin: String
    let palette: AerPalette
    let dismiss: () -> Void
    @State private var cookieDomain: String?
    @State private var confirmingCookieDomain: String?
    @State private var clearing = false
    @FocusState private var keyboardActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(url.host ?? origin).font(.system(size: 15, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Text(url.absoluteString)
                    .lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
                    .foregroundStyle(palette.subtle)
                Spacer(minLength: 0)
                Button { _ = model.copyCurrentPageLink() } label: {
                    Image(systemName: "document.on.document")
                }
                .help(AerL10n.string("Copy link"))
                .accessibilityLabel(AerL10n.string("Copy link"))
            }
            connectionStatus
            Divider()
            siteControls
            if let domain = confirmingCookieDomain ?? cookieDomain {
                Divider()
                cookieControls(for: domain)
            }
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(width: 322)
        .foregroundStyle(palette.ink)
        .background(palette.floating)
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardActive)
        .onAppear { keyboardActive = true }
        .onExitCommand { if confirmingCookieDomain != nil { confirmingCookieDomain = nil } else { dismiss() } }
        .task(id: origin) { await loadCookieDomain() }
    }

    private var isHTTP: Bool { url.scheme?.lowercased() == "http" }

    private var connectionStatus: some View {
        let secure = model.isCurrentSiteConnectionSecure(for: url)
        let title = isHTTP ? "Unsecured connection (HTTP)" : secure ? "HTTPS connection" : "Secure connection not confirmed"
        let icon = isHTTP ? "exclamationmark.triangle" : secure ? "lock" : "info.circle"
        return Label(AerL10n.string(title), systemImage: icon)
            .foregroundStyle(isHTTP ? Color.orange : palette.subtle)
    }

    private var siteControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(AerL10n.string("Block ads and trackers"), isOn: Binding(get: {
                model.isContentBlockingEnabled(forOrigin: origin)
            }, set: { model.setContentBlockingEnabled($0, forOrigin: origin) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!model.preferences.blockAds)
            if !model.preferences.blockAds {
                Text(AerL10n.string("Content blocking is off in Settings."))
                    .font(.system(size: 11)).foregroundStyle(palette.subtle)
            }
            permission("Camera", keyPath: \.camera)
            permission("Microphone", keyPath: \.microphone)
            if let error = model.permissionSaveError {
                Text(error).font(.system(size: 11)).foregroundStyle(palette.subtle)
            }
        }
        .disabled(!model.canManageWebsites)
    }

    private func permission(_ title: String, keyPath: WritableKeyPath<SitePermissions, SitePermissionChoice>) -> some View {
        HStack {
            Text(AerL10n.string(title))
            Spacer()
            SitePermissionPicker(model: model, title: AerL10n.string(title), origin: origin, keyPath: keyPath)
                .frame(width: 120)
        }
    }

    @ViewBuilder private func cookieControls(for domain: String) -> some View {
        if confirmingCookieDomain != nil {
            Text(cookieRemovalMessage(for: domain))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(AerL10n.string("Cancel")) { confirmingCookieDomain = nil }
                Spacer()
                Button(AerL10n.string("Clear"), role: .destructive) {
                    clearing = true
                    confirmingCookieDomain = nil
                    Task {
                        await model.clearWebsiteCookies(forDomain: domain)
                        await loadCookieDomain()
                        clearing = false
                    }
                }
                .accessibilityIdentifier("aer-site-clear-confirm")
            }
            .disabled(!model.canManageWebsites)
        } else if clearing {
            Text(AerL10n.string("Clearing website data…"))
                .foregroundStyle(palette.subtle)
        } else {
            Button(AerL10n.string("Clear cookies…")) { confirmingCookieDomain = domain }
                .disabled(!model.canManageWebsites)
                .accessibilityIdentifier("aer-site-clear-cookies")
        }
    }

    private func loadCookieDomain() async {
        let result = await model.websiteDataScope(for: url)
        if !Task.isCancelled { cookieDomain = result.cookieDomain }
    }
}
