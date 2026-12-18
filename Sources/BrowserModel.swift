import AppKit
import Combine
import Darwin
import Foundation
import WebKit

// Keep the macOS 15.4-only WebKit types out of the baseline browser model.
@MainActor protocol BrowserExtensionHost: AnyObject {
    func configure(_ configuration: WKWebViewConfiguration)
    func updateActiveWebView(_ view: WKWebView?)
    func prepareStyleNavigation(_ view: WKWebView?)
    func restore() async
    func shutdown()
}

@MainActor final class BrowserModel: ObservableObject {
    let isPrivate: Bool
    var extensionHost: (any BrowserExtensionHost)?
    @Published var hasInstalledExtensions = false
    @Published var extensionPanelOpen = false
    var extensionPage: WebPage? {
        guard !isPrivate, !isShutDown, hasRestored, !browsingBlocked, !isUtilityTabSelected,
              pageError == nil, !searchExpanded, panel == nil, let page = livePages[activeID],
              page.secureSiteOrigin != nil, !page.showsNavigationLoading else { return nil }
        return page
    }
    let passwords: PasswordManager
    let pageFind = PageFindController()
    let pagePrint = PagePrintController()
    var onNewPrivateWindow: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onSelectExtensions: (() -> Void)?
    private var isShutDown = false
    private struct SavedSplitGroup {
        var id: String
        var activeID: String
        var layout: SplitLayout
        var state: SplitGroupState { SplitGroupState(id: id, activeID: activeID, layout: layout.persistedState) }
    }
    @Published private var savedSplitGroups: [SavedSplitGroup] = [] { didSet { updateTabInactivity() } }
    var splitLayout: SplitLayout? { splitGroup(containing: activeID)?.layout }
    @Published var previewSpaces = [BrowserSpace(id: "default", name: "Личное", symbol: "house.fill", color: 0)]
    var hasCustomSpaces: Bool { previewSpaces.contains { $0.id != "default" } }
    var canManageSpaces: Bool { !isPrivate && hasRestored && !browsingBlocked }
    private var canCreateSpace: Bool { canManageSpaces && previewSpaces.count < 9 }
    var canOpenSpaceCreator: Bool { canCreateSpace && panel == nil && !setupGuidePresented }
    @Published var previewSpaceID = "default"
    @Published var previewShortcutRequest: String? = nil
    @Published private(set) var spaceLinkRules: [String: String] = [:]
    private var previewMembership: [String: String] = [:]
    private var previewLastPage: [String: String] = [:]
    private var recentlyViewedPageIDs: [String] = []
    private func previewIncludes(_ id: String) -> Bool { (previewMembership[id] ?? "default") == previewSpaceID }
    func openSpaceCreator() {
        guard canOpenSpaceCreator else { return }
        dismissTabs(restoreSearch: false)
        if !isNewPage { dismissSearch() }
        panel = .createSpace
    }

    func previewCreateSpace(name: String, symbol: String, color: Int, activate: Bool = true) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canCreateSpace, !name.isEmpty, name.utf8.count <= 256, (0..<6).contains(color) else { return }
        if !hasCustomSpaces && preferences.appearance.hiddenHomeItems.contains(.spaces) {
            var updated = preferences
            updated.appearance.hiddenHomeItems.removeAll { $0 == .spaces }
            updatePreferences(updated)
        }
        let id = UUID().uuidString
        previewSpaces.append(BrowserSpace(id: id, name: name, symbol: symbol, color: color))
        if activate { previewSwitchSpace(id) } else { saveSession() }
    }
    func previewSwitchSpace(_ id: String, selecting pageID: String? = nil) {
        guard !browsingBlocked, hasRestored, previewSpaces.contains(where: { $0.id == id }), id != previewSpaceID else { return }
        previewLastPage[previewSpaceID] = activeID
        previewSpaceID = id
        let preferredPage = pageID ?? previewLastPage[id]
        if let page = preferredPage.flatMap({ candidate in pages.first { $0.id == candidate && previewIncludes($0.id) } }) ??
            pages.first(where: { previewIncludes($0.id) }) {
            activatePage(page.id)
        } else { newPage() }
    }
    func updateSpace(_ id: String, name: String, symbol: String, color: Int) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canManageSpaces, !trimmed.isEmpty, trimmed.utf8.count <= 256,
              (0..<6).contains(color), let index = previewSpaces.firstIndex(where: { $0.id == id }) else { return }
        previewSpaces[index].name = trimmed
        previewSpaces[index].symbol = symbol
        previewSpaces[index].color = color
        saveSession()
    }

    func moveSpace(_ id: String, by offset: Int) {
        guard offset == -1 || offset == 1,
              let index = previewSpaces.firstIndex(where: { $0.id == id }),
              previewSpaces.indices.contains(index + offset) else { return }
        moveSpace(id, to: previewSpaces[index + offset].id)
    }

    @discardableResult
    func moveSpace(_ id: String, to targetID: String) -> Bool {
        guard canManageSpaces, id != targetID,
              let source = previewSpaces.firstIndex(where: { $0.id == id }),
              let destination = previewSpaces.firstIndex(where: { $0.id == targetID }),
              !previewSpaces[min(source, destination)...max(source, destination)].contains(where: { $0.id == "default" })
        else { return false }
        var spaces = previewSpaces
        let space = spaces.remove(at: source)
        spaces.insert(space, at: destination)
        previewSpaces = spaces
        saveSession()
        return true
    }

    @discardableResult
    func setSpaceLinkRule(_ hostOrURL: String, spaceID: String) -> Bool {
        guard canManageWebsites, !isPrivate, previewSpaces.contains(where: { $0.id == spaceID }) else { return false }
        let input = hostOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlHost = URL(string: input).flatMap { AddressResolver().resolveExternal($0) }?.host
        guard let host = SiteOrigin.routingHost(urlHost ?? input),
              spaceLinkRules[host] != nil || spaceLinkRules.count < 256 else { return false }
        if spaceLinkRules[host] != spaceID {
            spaceLinkRules[host] = spaceID
            saveSession()
        }
        return true
    }

    func removeSpaceLinkRule(_ host: String) {
        guard canManageWebsites, !isPrivate, spaceLinkRules.removeValue(forKey: host) != nil else { return }
        saveSession()
    }

    /// Removing a space keeps its tabs and their split groups in the first space.
    func removeSpace(_ id: String) {
        guard canManageSpaces, id != "default", previewSpaces.contains(where: { $0.id == id }),
              previewSpaces.contains(where: { $0.id == "default" }) else { return }
        sessionWriteBatchDepth += 1
        defer { sessionWriteBatchDepth -= 1; saveSession() }
        for pageID in Array(previewMembership.keys) where previewMembership[pageID] == id { previewMembership[pageID] = "default" }
        previewLastPage.removeValue(forKey: id)
        spaceLinkRules = spaceLinkRules.filter { $0.value != id }
        previewSpaces.removeAll { $0.id == id }
        if previewSpaceID == id { previewSpaceID = "default" }
        previewLastPage = previewLastPage.filter { previewMembership[$0.value] == $0.key }
        refreshActiveState()
    }

    func moveTab(_ id: String, to destination: String) {
        guard !tabCommandsBlocked, destination != previewSpaceID,
              previewSpaces.contains(where: { $0.id == destination }), previewIncludes(id),
              pages.contains(where: { $0.id == id }) else { return }
        let members = splitGroup(containing: id)?.layout.pageIDs ?? [id]
        let focusedID = tabFocusedPageID(id)
        sessionWriteBatchDepth += 1
        defer { sessionWriteBatchDepth -= 1; saveSession() }
        if members.contains(activeID) {
            if let survivor = topLevelPages.first(where: { $0.id != tabID(for: id) }) {
                activateTab(survivor.id)
            } else { newPage() }
        }
        for member in members { previewMembership[member] = destination }
        recentlyViewedPageIDs.removeAll { members.contains($0) }
        previewLastPage[destination] = focusedID
        previewLastPage = previewLastPage.filter { previewMembership[$0.value] == $0.key }
        objectWillChange.send()
    }

    @Published var pages: [PageRecord] {
        didSet {
            reconcileSpaceMembership()
            if oldValue.count != pages.count, currentTabAutoCloseDelay != nil { updateTabInactivity() }
        }
    }
    private func reconcileSpaceMembership() {
        let ids = Set(pages.map(\.id))
        recentlyViewedPageIDs.removeAll { !ids.contains($0) }
        previewMembership = previewMembership.filter { ids.contains($0.key) }
        for id in ids where previewMembership[id] == nil { previewMembership[id] = previewSpaceID }
        previewLastPage = previewLastPage.filter { previewMembership[$0.value] == $0.key }
    }
    @Published var activeID: String {
        didSet {
            if !activeID.isEmpty, recentlyViewedPageIDs.last != activeID {
                recentlyViewedPageIDs.removeAll { $0 == activeID }
                recentlyViewedPageIDs.append(activeID)
            }
            if activeID != oldValue {
                livePages[oldValue]?.dismissWebsiteDialog()
                if let view = livePages[oldValue]?.webView {
                    pageFind.invalidate(view)
                    pagePrint.invalidate(view)
                }
                updateTabInactivity()
                passwords.setActivePageID(activeID)
                updateExtensionFocus()
            }
        }
    }
    @Published var history: [Visit] = []
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var bookmarksBusy = false
    @Published private(set) var homeSites: [Bookmark] = []
    @Published private var readingProgress: [String: Double] = [:]
    private var homeSitesRevision = 0
    @Published var preferences = Preferences() {
        didSet {
            applyDownloadPreferences()
            if oldValue.appearance.downloadsPresentation != preferences.appearance.downloadsPresentation,
               preferences.appearance.downloadsPresentation == .panel {
                utilityTabs.removeValue(forKey: .downloads)
            }
            if oldValue.appearance.homeWallpaperID != preferences.appearance.homeWallpaperID {
                refreshHomeWallpaper()
            }
            if oldValue.appearance.passwordOptions != preferences.appearance.passwordOptions {
                passwords.applyOptions(preferences.appearance.passwordOptions)
            }
            if oldValue.appearance.tabSleepInterval != preferences.appearance.tabSleepInterval ||
                oldValue.appearance.tabAutoCloseInterval != preferences.appearance.tabAutoCloseInterval {
                updateTabInactivity()
            }
        }
    }

    private func applyDownloadPreferences() {
        let directory = preferences.downloadDirectory
        downloads.downloadDirectory = directory.isEmpty ? nil : URL(fileURLWithPath: directory, isDirectory: true)
        downloads.askDownloadLocation = preferences.askDownloadLocation
    }
    @Published private(set) var homeWallpapers: [HomeWallpaper] = []
    var selectedHomeWallpaper: HomeWallpaper? {
        homeWallpapers.first { $0.id == preferences.appearance.homeWallpaperID } ?? homeWallpapers.first
    }
    private var loadedHomeWallpaperURL: URL?
    @Published private(set) var customHomeImage: NSImage? {
        didSet { customHomeUsesDarkControls = HomeImageContrast.usesDarkControls(customHomeImage) }
    }
    @Published private(set) var customHomeUsesDarkControls = false
    @Published private(set) var pageThemeColor: NSColor?
    @Published private(set) var pageBackgroundColor: NSColor?
    @Published var searchExpanded = false
    @Published var tabsPresented = false
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    @Published var tabOverviewRequest = 0
    var canOpenTabOverview: Bool {
        hasRestored && !tabCommandsBlocked && !isUtilityTabSelected && !setupGuidePresented && !topLevelPages.isEmpty
    }
    func toggleTabOverview() {
        guard canOpenTabOverview else { return }
        tabOverviewRequest += 1
    }
    #endif
    @Published var commandKeyDown = false
    @Published var tabsPinned = false
    enum UtilityTab: String, CaseIterable {
        case settings = "aer-settings-tab"
        case downloads = "aer-downloads-tab"
        case browserImport = "aer-import-tab"

        var title: String {
            switch self {
            case .settings: return AerText.settings
            case .downloads: return AerL10n.string("Downloads")
            case .browserImport: return AerL10n.string("Import")
            }
        }

        var symbol: String {
            switch self {
            case .settings: return "gearshape"
            case .downloads: return "arrow.down.to.line"
            case .browserImport: return "square.and.arrow.down"
            }
        }
    }
    private enum UtilityTabState { case background, selected }
    @Published private var utilityTabs: [UtilityTab: UtilityTabState] = [:]
    var openUtilityTabs: [UtilityTab] { UtilityTab.allCases.filter { utilityTabs[$0] != nil } }
    private var selectedUtilityTab: UtilityTab? { utilityTabs.first { $0.value == .selected }?.key }
    var isSettingsTabSelected: Bool { selectedUtilityTab == .settings }
    var isDownloadsTabSelected: Bool { selectedUtilityTab == .downloads }
    var isImportTabSelected: Bool { selectedUtilityTab == .browserImport }
    var hasImportTab: Bool { utilityTabs[.browserImport] != nil }
    var isImportTabApplying = false
    var isUtilityTabSelected: Bool { selectedUtilityTab != nil }
    // Window-local presentation state; never stored with the browsing session.
    @Published var pinnedTabsPreferredWidth: CGFloat?
    @Published var searchText = ""
    @Published var searchEdited = false {
        didSet {
            if searchEdited, closingPlaceholderID == activeID { closingPlaceholderID = nil }
        }
    }
    @Published var searchFocusToken = 0
    @Published var loading = false
    @Published var progress = 0.0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published private(set) var pageZoom = 1.0
    @Published var pageError: String?
    @Published private var secureSiteOrigin: String?
    @Published var addressError: String?
    @Published var storageError: String?
    @Published private(set) var contentBlockingError: String?
    private var contentBlockingFailureKey: String?
    @Published private(set) var sessionSaveError: String?
    @Published private(set) var hasUnsavedSession = false
    @Published var panel: BrowserPanel?
    @Published var pageIcons: [String: NSImage] = [:]
    @Published var welcomePresented = false
    @Published var welcomeCanDismiss = false
    @Published private(set) var setupGuidePresented = false
    @Published var setupSaving = false
    @Published var setupError: String?
    @Published var dataImportBusy = false
    @Published private(set) var preparingWelcome: Bool
    @Published private(set) var restoringStorage = false
    private let automaticallyShowWelcome: Bool
    private let store: CoreStore
    private let siteIconCache: SiteIconCache?
    private let websiteDataStore: WKWebsiteDataStore
    let contentBlocker: ContentBlocker
    let downloads: DownloadManager
    private var livePages: [String: WebPage] = [:]
    // Keep only in this session; disk and closed-tab history store the normal URL metadata.
    private var deferredBackgroundRequests: [String: URLRequest] = [:]
    private var popupOpeners: [String: String] = [:]
    private var pendingExternalURLs: [URL] = []
    struct ExternalLinkSpaceRequest: Identifiable, Equatable {
        let id = UUID()
        let urls: [URL]
        let fallbackSpaceID: String
    }
    @Published private(set) var externalLinkSpaceRequest: ExternalLinkSpaceRequest?
    private var queuedExternalLinkSpaceRequests: [ExternalLinkSpaceRequest] = []
    private struct SleepingPage {
        let url: String
        let interactionState: Any
        let scrollPosition: CGPoint
    }
    @Published private var sleepingPages: [String: SleepingPage] = [:]
    private var inactiveSince: [String: TimeInterval] = [:]
    private let tabSleepClock: () -> TimeInterval
    private var tabSleepTimer: Timer?
    private var checkingTabSleep = false
    @Published private var siteZoom: [String: Double] = [:]
    @Published private var websitePermissions: [String: SitePermissions] = [:]
    @Published private(set) var permissionSaveError: String?
    @Published private var unsavedSitePermissionOrigins = Set<String>()
    private var permissionSaveRevision = 0
    private var permissionSaveVersions: [String: Int] = [:]
    private var failedSitePermissionOrigins = Set<String>()
    private var errors: [String: String] = [:]
    private var addressFailure: AddressError?
    private var storageFailure: Error?
    private var setupFailure: Error?
    private var interactionRevision = 0
    private var preferencesRevision = 0
    private var hasRestored = false
    private var earlyPreferenceChanges = Set<String>()
    private var sessionWriteDeferred = false
    private var sessionWriteBatchDepth = 0
    private var sessionSaveRevision = 0
    private var sessionSaveFailure: Error?
    private var scrollSaveTask: Task<Void, Never>?
    private let startupPlaceholderID: String
    private var effectiveSiteDark = false
    private var tabsSearchPageID: String?
    private var tabsIconHovered = false
    private var tabsPopupHovered = false
    private var tabsHoverTask: Task<Void, Never>?
    fileprivate struct ClosedPage {
        var record: PageRecord
        let index: Int
        let groupIndex: Int
        var members: [PageRecord]? = nil
        var indices: [Int]? = nil
        var splitGroup: SplitGroupState? = nil
        var automaticSpaceID: String? = nil
    }
    @MainActor final class AutomaticTabSession {
        fileprivate var closedPages: [ClosedPage] = []
        fileprivate var inactiveSince: [String: TimeInterval] = [:]
    }
    private let automaticTabSession: AutomaticTabSession?
    @Published private var closedPages: [ClosedPage] = []
    private var closingPlaceholderID: String?
    private var closingWholeGroup = false

    var activePage: PageRecord? { pages.first { $0.id == activeID } }
    var activeReadingProgress: Double? {
        preferences.appearance.showReadingProgress ? readingProgress[activeID] : nil
    }
    var visiblePageIDs: [String] { splitLayout?.pageIDs ?? [activeID] }
    var activeTabID: String { tabID(for: activeID) }
    var selectedTabID: String { selectedUtilityTab?.rawValue ?? activeTabID }
    var topLevelPages: [PageRecord] {
        topLevelPages(in: previewSpaceID)
    }
    private func topLevelPages(in spaceID: String) -> [PageRecord] {
        pages.compactMap { page in
            guard (previewMembership[page.id] ?? "default") == spaceID else { return nil }
            guard let group = splitGroup(containing: page.id) else { return page }
            guard group.id == page.id else { return nil }
            var display = page
            let members = pages.filter { group.layout.pageIDs.contains($0.id) }
            let titles = members.prefix(2).map { $0.title.isEmpty ? $0.url.displayHost : $0.title }
            display.title = titles.joined(separator: " · ") + (members.count > 2 ? " +\(members.count - 2)" : "")
            display.url = pages.first(where: { $0.id == group.activeID })?.url ?? page.url
            return display
        }
    }
    private func splitGroup(containing id: String) -> SavedSplitGroup? {
        savedSplitGroups.first { $0.layout.pageIDs.contains(id) }
    }
    func tabID(for pageID: String) -> String { splitGroup(containing: pageID)?.id ?? pageID }
    func tabFocusedPageID(_ id: String) -> String { splitGroup(containing: id)?.activeID ?? id }
    func tabPaneCount(_ id: String) -> Int { splitGroup(containing: id)?.layout.pageIDs.count ?? 1 }
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    func tabOverviewSplitLayout(for tabID: String) -> SplitLayout? {
        splitGroup(containing: tabID)?.layout
    }
    func tabOverviewLiveWebView(for id: String) -> WKWebView? { livePages[id]?.webView }
    #endif
    func tabIcon(_ id: String) -> NSImage? { pageIcons[tabFocusedPageID(id)] }
    func tabResourceState(_ id: String) -> TabResourceState? { pageResourceState(tabFocusedPageID(id)) }
    func tabIsVisible(_ id: String) -> Bool { visiblePageIDs.contains(tabFocusedPageID(id)) }
    func tabLink(_ id: String) -> String? { pageLink(tabFocusedPageID(id)) }
    func copyTabLink(_ id: String) { _ = copyPageLink(tabFocusedPageID(id)) }
    func activateTab(_ id: String) {
        if let tab = UtilityTab(rawValue: id), utilityTabs[tab] != nil { showUtilityTab(tab) }
        else { activatePage(tabFocusedPageID(id)) }
    }
    private func rememberGroupFocus(_ id: String) {
        if let index = savedSplitGroups.firstIndex(where: { $0.layout.pageIDs.contains(id) }), savedSplitGroups[index].activeID != id {
            savedSplitGroups[index].activeID = id
        }
    }
    private func restoreGroups(_ states: [SplitGroupState], legacy: SplitLayoutState?) {
        var incoming = states
        if incoming.isEmpty, let legacy, let layout = SplitLayout(state: legacy, pages: pages, activeID: activeID),
           let anchor = pages.first(where: { layout.pageIDs.contains($0.id) }) {
            incoming = [SplitGroupState(id: anchor.id, activeID: activeID, layout: legacy)]
        }
        var used = Set<String>()
        savedSplitGroups = incoming.compactMap { state in
            guard let layout = SplitLayout(state: state.layout, pages: pages, activeID: state.activeID),
                  layout.pageIDs.contains(state.id), Set(layout.pageIDs).isDisjoint(with: used) else { return nil }
            used.formUnion(layout.pageIDs)
            return SavedSplitGroup(id: state.id, activeID: state.activeID, layout: layout)
        }
        for group in savedSplitGroups {
            let pin = pages.first(where: { $0.id == group.id })?.pinned ?? false
            for index in pages.indices where group.layout.pageIDs.contains(pages[index].id) { pages[index].setPinned(pin) }
        }
        rememberGroupFocus(activeID)
    }

    func splitGeometry(in bounds: CGRect) -> SplitGeometry {
        (splitLayout ?? SplitLayout(pageID: activeID)).geometry(in: bounds)
    }

    func canPlacePage(_ id: String, relativeTo targetID: String? = nil) -> Bool {
        let targetID = targetID ?? activeID
        guard !browsingBlocked, id != targetID, previewIncludes(id), previewIncludes(targetID), visiblePageIDs.contains(targetID),
              let source = pages.first(where: { $0.id == id }),
              let target = pages.first(where: { $0.id == targetID }) else { return false }
        return !source.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
               !target.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    func placePage(_ id: String, on side: SplitSide, fraction: Double, relativeTo targetID: String? = nil) -> Bool {
        let targetID = targetID ?? activeID
        guard fraction.isFinite, canPlacePage(id, relativeTo: targetID) else { return false }
        let width = abs(fraction - 1.0 / 3) < abs(fraction - 0.5) ? 1.0 / 3 : 0.5
        let targetGroup = splitGroup(containing: targetID)
        let sourceGroup = splitGroup(containing: id)
        var layout = targetGroup?.layout ?? SplitLayout(pageID: activeID)
        if layout.pageIDs.contains(id) {
            guard let remaining = layout.removingPage(id) else { return false }
            layout = remaining
        }
        let mergingGroup = sourceGroup.flatMap { $0.id != targetGroup?.id ? $0 : nil }
        if let mergingGroup {
            guard layout.insertLayout(mergingGroup.layout, on: side, fraction: width, relativeTo: targetID) else { return false }
        } else {
            guard layout.insertPage(id, on: side, fraction: width, relativeTo: targetID) else { return false }
        }
        searchExpanded = false
        dismissTabs(restoreSearch: false)
        interactionRevision += 1
        var groups = savedSplitGroups.filter { $0.id != targetGroup?.id && $0.id != mergingGroup?.id }
        groups.append(SavedSplitGroup(id: targetGroup?.id ?? targetID, activeID: activeID, layout: layout))
        let pin = pages.first(where: { $0.id == targetID })?.pinned ?? false
        for index in pages.indices where layout.pageIDs.contains(pages[index].id) { pages[index].setPinned(pin) }
        savedSplitGroups = groups
        // Layout changes only reveal existing pages. The model retains each
        // native view and its document, navigation history and opener state.
        for visibleID in visiblePageIDs { _ = webView(for: visibleID) }
        saveSession()
        return true
    }

    func focusSplitPage(_ id: String) {
        guard splitLayout != nil, visiblePageIDs.contains(id), id != activeID else { return }
        activatePage(id)
    }

    func resizeSplit(_ fraction: Double, dividerID: String? = nil, persist: Bool = true) {
        guard !browsingBlocked, fraction.isFinite, let index = savedSplitGroups.firstIndex(where: { $0.layout.pageIDs.contains(activeID) }) else { return }
        var layout = savedSplitGroups[index].layout
        layout.resize(fraction, dividerID: dividerID)
        if splitLayout != layout {
            savedSplitGroups[index].layout = layout
            if persist { saveSession() }
        }
    }

    func commitSplitResize() { if splitLayout != nil { saveSession() } }

    func exitSplit() {
        guard !browsingBlocked, splitLayout != nil else { return }
        savedSplitGroups.removeAll { $0.layout.pageIDs.contains(activeID) }
        saveSession()
    }

    @discardableResult
    func detachSplitPage(_ id: String, relativeTo targetID: String? = nil, after: Bool = true) -> Bool {
        guard !browsingBlocked,
              let index = savedSplitGroups.firstIndex(where: { $0.layout.pageIDs.contains(id) }),
              let remaining = savedSplitGroups[index].layout.removingPage(id) else { return false }
        if let targetID {
            guard let source = pages.first(where: { $0.id == id }),
                  let target = pages.first(where: { $0.id == targetID }),
                  source.pinned == target.pinned else { return false }
        }
        let group = savedSplitGroups[index]
        let anchor = group.id == id ? (pages.first { remaining.pageIDs.contains($0.id) }?.id ?? remaining.pageIDs[0]) : group.id
        let oldPosition = group.layout.pageIDs.firstIndex(of: id) ?? 0
        let focus = group.activeID == id ? remaining.pageIDs[min(oldPosition, remaining.pageIDs.count - 1)] : group.activeID
        sessionWriteBatchDepth += 1
        defer {
            sessionWriteBatchDepth -= 1
            saveSession()
        }
        if remaining.pageIDs.count > 1 {
            savedSplitGroups[index] = SavedSplitGroup(id: anchor, activeID: focus, layout: remaining)
        } else {
            savedSplitGroups.remove(at: index)
        }
        if group.id == id {
            // The replacement representative may have lived beyond unrelated
            // physical records. Keep the common header at its original slot
            // before applying the extracted page's requested destination.
            _ = moveTab(anchor, relativeTo: id, after: false)
        }
        // The page keeps its physical record, native view and document. Only
        // membership and its place beside the remaining common tab change.
        _ = moveTab(id, relativeTo: targetID == id ? anchor : (targetID ?? anchor), after: after)
        activatePage(id)
        return true
    }
    var isNewPage: Bool { activePage?.url.isEmpty ?? true }
    var livePageCount: Int { livePages.count }
    var canReopenClosedPage: Bool { !browsingBlocked && !closedPages.isEmpty }
    var selectableTabCount: Int { topLevelPages.count + utilityTabs.count }
    var canSwitchPages: Bool { !tabCommandsBlocked && selectableTabCount > 1 }
    var canZoomPage: Bool { canZoomPage(activeID) }
    func canZoomPage(_ id: String) -> Bool {
        hasRestored && !browsingBlocked && !isUtilityTabSelected && panel == nil && errors[id] == nil &&
        livePages[id]?.showsNavigationLoading == false && Self.zoomHost(livePages[id]?.zoomURL) != nil
    }
    var canZoomIn: Bool { canZoomPage && pageZoom < 5 - 0.0001 }
    var canZoomOut: Bool { canZoomPage && pageZoom > 0.25 + 0.0001 }
    var canUsePageTools: Bool {
        hasRestored && !browsingBlocked && !isUtilityTabSelected && panel == nil && !searchExpanded && !tabsPresented &&
        !isNewPage && !pagePrint.busy && errors[activeID] == nil &&
        livePages[activeID]?.showsNavigationLoading == false &&
        livePages[activeID]?.webView.window?.attachedSheet == nil
    }

    func findInPage() {
        guard canUsePageTools, let view = livePages[activeID]?.webView else { return }
        passwords.dismiss()
        pageFind.open(view)
    }

    func findNext(backwards: Bool = false) {
        guard canUsePageTools, pageFind.presented else { return }
        pageFind.next(backwards: backwards)
    }

    func printPage() {
        guard canUsePageTools, let view = livePages[activeID]?.webView else { return }
        pageFind.invalidate(view)
        passwords.dismiss()
        pagePrint.present(view)
    }

    func dismissPageFind() {
        if let view = livePages[activeID]?.webView { pageFind.invalidate(view) }
    }
    var needsStorageRecovery: Bool { !hasRestored }
    var pinnedPages: [PageRecord] { topLevelPages.filter(\.pinned) }
    var currentPageLink: String? { pageLink(activeID) }
    var persistentToolbarAddress: String? {
        guard preferences.appearance.alwaysShowAddressBar, !isPrivate, !isNewPage, !isUtilityTabSelected,
              let address = currentPageLink else { return nil }
        // The full address is useful; HTTP user credentials are not chrome.
        guard var parts = URLComponents(string: address), parts.user != nil || parts.password != nil else { return address }
        parts.user = nil
        parts.password = nil
        return parts.string
    }

    func isCurrentSiteConnectionSecure(for url: URL) -> Bool {
        guard !isUtilityTabSelected, pageError == nil, let secureSiteOrigin else { return false }
        return SiteOrigin.key(url) == secureSiteOrigin
    }

    func pageLink(_ id: String) -> String? {
        guard let page = pages.first(where: { $0.id == id }) else { return nil }
        // Generated documents are temporary; the previous HTTP address is not
        // a shareable link to the preview currently displayed in this view.
        if livePages[id]?.effectiveURL?.scheme?.lowercased() == "blob" { return nil }
        // An uncommitted native blank has no shareable URL yet; the tab's
        // requested address still remains available without loading it.
        for candidate in [livePages[id]?.effectiveURL, URL(string: page.url)] {
            if let url = candidate,
               ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
               let host = url.host, !host.isEmpty { return url.absoluteString }
        }
        return nil
    }
    var filteredPages: [PageRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard searchEdited, !query.isEmpty else { return pages.filter { previewIncludes($0.id) } }
        var local: [PageRecord] = []
        var otherSpaces: [PageRecord] = []
        for page in pages where page.title.localizedCaseInsensitiveContains(query) || page.url.localizedCaseInsensitiveContains(query) {
            if previewIncludes(page.id) { local.append(page) }
            else if !isPrivate { otherSpaces.append(page) }
        }
        return local + otherSpaces
    }

    func searchResultSpaceName(for id: String) -> String? {
        guard !isPrivate, !previewIncludes(id) else { return nil }
        let spaceID = previewMembership[id] ?? "default"
        return previewSpaces.first(where: { $0.id == spaceID })?.name
    }

    func activateSearchPage(_ id: String) {
        guard pages.contains(where: { $0.id == id }) else { return }
        let spaceID = previewMembership[id] ?? "default"
        if spaceID == previewSpaceID {
            activatePage(id)
        } else if !isPrivate {
            previewSwitchSpace(spaceID, selecting: id)
        }
    }

    init(store: CoreStore, websiteDataStore: WKWebsiteDataStore? = nil, automaticallyShowWelcome: Bool = false,
         downloadManager: DownloadManager? = nil,
         tabSleepClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         isPrivate: Bool = false, initialPreferences: Preferences? = nil, contentBlocker: ContentBlocker? = nil,
         passwordStore: (any PasswordStore)? = nil, automaticTabSession: AutomaticTabSession? = nil) {
        self.isPrivate = isPrivate
        self.automaticTabSession = isPrivate ? nil : automaticTabSession
        passwords = PasswordManager(store: passwordStore, isPrivate: isPrivate)
        // Explicit stores are used by isolated native fixtures. Their compiled
        // rule cache must not touch the regular app's cache either.
        self.contentBlocker = contentBlocker ?? (websiteDataStore == nil ? .shared : .temporary())
        // Keep private storage ephemeral even if a caller supplies a regular
        // profile by mistake. Its snapshot must never enter this model.
        self.store = isPrivate && !store.isInMemory ? CoreStore(inMemory: ()) : store
        self.siteIconCache = isPrivate ? nil : store.siteIconDirectory.map { SiteIconCache(directory: $0) }
        self.tabSleepClock = tabSleepClock
        self.automaticallyShowWelcome = automaticallyShowWelcome && !isPrivate
        preparingWelcome = automaticallyShowWelcome && !isPrivate
        if isPrivate {
            self.websiteDataStore = websiteDataStore.flatMap { $0.isPersistent ? nil : $0 } ?? .nonPersistent()
            self.downloads = DownloadManager(websiteDataStore: self.websiteDataStore)
            var privatePreferences = initialPreferences ?? Preferences()
            privatePreferences.theme = "dark"
            preferences = privatePreferences
        } else {
            self.websiteDataStore = websiteDataStore ?? .default()
            self.downloads = downloadManager ?? DownloadManager(websiteDataStore: self.websiteDataStore, historyStore: self.store,
                                                               recoveryDirectory: self.store.downloadRecoveryDirectory)
            AerL10n.language = "en"
        }
        let first = PageRecord.blank()
        startupPlaceholderID = first.id
        pages = [first]
        activeID = first.id
        recentlyViewedPageIDs = [first.id]
        passwords.setActivePageID(first.id)
        if !isPrivate {
            passwords.onNeverSave = { [weak self] origin in
                guard let self, self.hasRestored, !self.isShutDown else { return }
                var preferences = self.preferences
                let exceptions = preferences.appearance.passwordOptions.saveExceptions
                guard exceptions.count < 256, !exceptions.contains(origin.value) else { return }
                preferences.appearance.passwordOptions.saveExceptions = (exceptions + [origin.value]).sorted()
                self.updatePreferences(preferences)
            }
        }
        if isPrivate { applyDownloadPreferences() }
        else {
            homeWallpapers = HomeWallpaper.load(directory: store.homeWallpapersDirectory, legacy: store.homeBackgroundURL)
            refreshHomeWallpaper()
        }
    }

    func restore() async {
        guard !isShutDown, !hasRestored, !restoringStorage else { return }
        if isPrivate {
            // Private state starts in this window and never restores a durable
            // session, visits, pins, zoom settings or welcome/setup metadata.
            history = []
            hasRestored = true
            preparingWelcome = false
            storageError = nil
            storageFailure = nil
            _ = webView(for: activeID)
            searchFocusToken += 1
            drainExternalURLs()
            return
        }
        restoringStorage = true
        defer { restoringStorage = false; drainExternalURLs() }
        do {
            let snapshot = try await store.execute(["op": "snapshot"])
            guard !isShutDown else { return }
            await extensionHost?.restore()
            guard !isShutDown else { return }
            let earlyGroups = savedSplitGroups.map(\.state)
            history = snapshot.history
            bookmarks = snapshot.bookmarks
            homeSites = snapshot.homeSites
            downloads.restoreHistory(snapshot.downloads, damaged: snapshot.downloadHistoryDamaged)
            websitePermissions = snapshot.sitePermissions
            siteZoom = Dictionary(snapshot.siteZoom.compactMap { host, factor in
                Self.zoomHost(URL(string: "https://" + host)).map { ($0, factor) }
            }, uniquingKeysWith: { _, latest in latest })
            var restoredPreferences = snapshot.preferences
            if earlyPreferenceChanges.contains("theme") { restoredPreferences.theme = preferences.theme }
            if earlyPreferenceChanges.contains("searchEngine") { restoredPreferences.searchEngine = preferences.searchEngine }
            if earlyPreferenceChanges.contains("motionDuration") { restoredPreferences.motionDuration = preferences.motionDuration }
            if earlyPreferenceChanges.contains("palette") { restoredPreferences.palette = preferences.palette }
            if earlyPreferenceChanges.contains("homeBackground") { restoredPreferences.homeBackground = preferences.homeBackground }
            if earlyPreferenceChanges.contains("language") { restoredPreferences.language = preferences.language }
            if earlyPreferenceChanges.contains("blockAds") { restoredPreferences.blockAds = preferences.blockAds }
            if earlyPreferenceChanges.contains("adBlockExceptions") { restoredPreferences.adBlockExceptions = preferences.adBlockExceptions }
            if earlyPreferenceChanges.contains("downloadDirectory") { restoredPreferences.downloadDirectory = preferences.downloadDirectory }
            if earlyPreferenceChanges.contains("askDownloadLocation") { restoredPreferences.askDownloadLocation = preferences.askDownloadLocation }
            if earlyPreferenceChanges.contains("confirmBeforeQuitting") { restoredPreferences.confirmBeforeQuitting = preferences.confirmBeforeQuitting }
            if earlyPreferenceChanges.contains("appearance") {
                restoredPreferences.appearance = preferences.appearance
                // The startup placeholder has not loaded the user's security choices yet.
                restoredPreferences.appearance.passwordOptions = snapshot.preferences.appearance.passwordOptions
            }
            preferences = restoredPreferences
            earlyPreferenceChanges.removeAll()
            if interactionRevision > 0 || searchEdited {
                // Keep both the durable session and anything entered during startup.
                // Session writes wait until this merge, so a fast Cmd+T cannot erase it.
                let savedIDs = Set(snapshot.pages.map(\.id))
                let earlyPages = pages.filter {
                    !savedIDs.contains($0.id) &&
                    ($0.id != startupPlaceholderID || $0.id == activeID || !$0.url.isEmpty || $0.pinned)
                }
                pages = snapshot.pages + earlyPages
            } else if !snapshot.pages.isEmpty {
                pages = snapshot.pages
                activeID = snapshot.activeID.flatMap { id in pages.contains { $0.id == id } ? id : nil } ?? pages[0].id
                searchText = isNewPage ? "" : (activePage?.url ?? "")
                searchEdited = false
            }
            if snapshot.spaces == nil {
                previewSpaces[0].name = preferences.language == "ru" ? "Личное" : "Personal"
            }
            if let saved = snapshot.spaces {
                previewSpaces = saved.spaces
                previewSpaceID = saved.activeSpaceID
                previewMembership = saved.membership
                previewLastPage = saved.lastPage
                spaceLinkRules = saved.externalLinkRules ?? [:]
            }
            reconcileSpaceMembership()
            if let space = previewMembership[activeID], space != previewSpaceID { previewSpaceID = space }
            restoreGroups(snapshot.splitGroups + earlyGroups, legacy: snapshot.splitLayout)
            // Restore chrome from local files before creating any visible
            // native views. Hidden and pinned tabs remain metadata-only.
            for record in pages where pageIcons[record.id] == nil {
                if let url = URL(string: record.url), let image = siteIconCache?.image(for: url) {
                    pageIcons[record.id] = image
                }
            }
            synchronizeLanguage()
            if let automaticTabSession {
                closedPages.insert(contentsOf: automaticTabSession.closedPages, at: 0)
                inactiveSince.merge(automaticTabSession.inactiveSince) { _, previous in previous }
                automaticTabSession.closedPages.removeAll()
                automaticTabSession.inactiveSince.removeAll()
                updateTabInactivity()
            }
            hasRestored = true
            storageError = nil
            storageFailure = nil
            if automaticallyShowWelcome && snapshot.setupCompleted == false {
                panel = nil
                welcomeCanDismiss = false
                welcomePresented = true
            }
            preparingWelcome = false
            for id in visiblePageIDs { _ = webView(for: id) }
            searchFocusToken += 1
            saveSession()
            if preferencesRevision > 0 {
                send(["op": "preferences_save", "preferences": try jsonValue(preferences)], preferencesVersion: preferencesRevision)
            }
        } catch {
            preparingWelcome = false
            reportStorageError(error)
        }
    }

    func showWelcome() {
        guard !isPrivate, !isShutDown, !dataImportBusy, !setupSaving else { return }
        dismissTabs(restoreSearch: false)
        dismissSearch()
        panel = nil
        setupError = nil
        setupFailure = nil
        welcomeCanDismiss = true
        welcomePresented = true
    }

    func dismissWelcome() {
        guard welcomeCanDismiss, !setupSaving, !dataImportBusy else { return }
        welcomePresented = false
        searchFocusToken += 1
        drainExternalURLs()
    }

    func completeSetup() async {
        guard !isPrivate, !isShutDown, !setupSaving, !dataImportBusy else { return }
        setupSaving = true
        setupError = nil
        setupFailure = nil
        defer { setupSaving = false; drainExternalURLs() }
        do {
            let finishingWelcome = welcomePresented
            let firstRun = finishingWelcome && !welcomeCanDismiss
            let revision = preferencesRevision
            let setupPreferences = firstRun ? preferencesWithFirstRunHomeControls(preferences) : preferences
            let snapshot = try await store.execute(["op": "complete_setup", "preferences": try jsonValue(setupPreferences)])
            guard !isShutDown else { return }
            if firstRun {
                if revision == preferencesRevision {
                    preferencesRevision += 1
                    preferences = snapshot.preferences
                } else {
                    updatePreferences(preferencesWithFirstRunHomeControls(preferences))
                }
            }
            if finishingWelcome { setupGuidePresented = true }
            welcomePresented = false
            searchFocusToken += 1
        } catch { setupFailure = error; setupError = storageMessage(error) }
    }

    private func preferencesWithFirstRunHomeControls(_ preferences: Preferences) -> Preferences {
        var result = preferences
        if !result.appearance.hiddenHomeItems.contains(.bookmarks) {
            result.appearance.hiddenHomeItems.append(.bookmarks)
        }
        return result
    }

    func dismissSetupGuide() {
        guard setupGuidePresented else { return }
        setupGuidePresented = false
        searchFocusToken += 1
        drainExternalURLs()
    }

    func importBrowserData(_ payload: BrowserImportPayload, tabs: [ImportedTab] = []) async throws {
        guard !isPrivate, !isShutDown else { throw CoreStoreError(message: "Import is unavailable in a private window.") }
        guard !dataImportBusy else { throw CoreStoreError(message: "An import is already in progress.") }
        dataImportBusy = true
        defer {
            dataImportBusy = false
            if sessionWriteDeferred { sessionWriteDeferred = false; saveSession() }
            drainExternalURLs()
        }
        let snapshot = try await store.execute([
            "op": "import_browser", "history": try jsonValue(payload.history), "sites": try jsonValue(payload.sites), "tabs": try jsonValue(tabs)
        ])
        guard !isShutDown else { return }
        // Keep live records and active selection; newly imported tabs remain lazy.
        for record in snapshot.pages {
            if let index = pages.firstIndex(where: { $0.id == record.id }) {
                if record.pinned { pages[index].setPinned(true) }
            } else { pages.append(record) }
        }
        history = snapshot.history
        bookmarks = snapshot.bookmarks
        // Flush current metadata after either outcome. A rejected import must
        // also preserve any page updates that arrived during the operation.
        sessionWriteDeferred = true
    }

    func importWebsiteCookies(_ items: [HTTPCookie]) async -> MigrationApplyCount {
        guard !isPrivate, !isShutDown else { return MigrationApplyCount(skipped: items.count) }
        func identity(_ cookie: HTTPCookie) -> String {
            // A host-only and a domain cookie for the same host must not replace
            // an existing login through the public WebKit cookie identity.
            let host = cookie.domain.lowercased().drop(while: { $0 == "." })
            return String(host) + "\n" + cookie.path + "\n" + cookie.name
        }
        let cookieStore = websiteDataStore.httpCookieStore
        var known = Set(await cookieStore.allCookies().map(identity))
        var submitted: [HTTPCookie] = []
        var count = MigrationApplyCount()
        for item in items {
            guard !isShutDown else { count.skipped += 1; continue }
            guard !item.name.isEmpty, item.path.hasPrefix("/"), !item.domain.isEmpty,
                  item.expiresDate.map({ $0 > Date() }) ?? true else { count.skipped += 1; continue }
            let key = identity(item)
            if known.contains(key) { count.existing += 1; continue }
            // Recheck after each await so a newly established local session wins.
            let current = await cookieStore.allCookies()
            known.formUnion(current.map(identity))
            if known.contains(key) { count.existing += 1; continue }
            await cookieStore.setCookie(item)
            known.insert(key)
            submitted.append(item)
        }
        let stored = Dictionary(await cookieStore.allCookies().map { (identity($0), $0) }, uniquingKeysWith: { first, _ in first })
        for item in submitted {
            if let value = stored[identity(item)], value.value == item.value,
               value.isSecure == item.isSecure, value.isHTTPOnly == item.isHTTPOnly,
               value.path == item.path {
                count.imported += 1
            } else { count.failed += 1 }
        }
        return count
    }

    private var browsingBlocked: Bool { isShutDown || welcomePresented || preparingWelcome || dataImportBusy }
    private var tabCommandsBlocked: Bool { browsingBlocked || panel != nil }
    private var tabCommandPages: [PageRecord] { pinnedPages + topLevelPages.filter { !$0.pinned } }
    private var tabCommandIDs: [String] {
        tabCommandPages.map(\.id) + openUtilityTabs.map(\.rawValue)
    }

    var tabShortcutNumbers: [String: Int] {
        let ordered = tabCommandIDs
        var numbers = Dictionary(uniqueKeysWithValues: ordered.prefix(8).enumerated().map { ($0.element, $0.offset + 1) })
        if ordered.count > 8, let last = ordered.last { numbers[last] = 9 }
        return numbers
    }

    func newPrivateWindow() {
        guard !isShutDown else { return }
        onNewPrivateWindow?()
    }

    func manageExtensions() {
        guard !isPrivate, !browsingBlocked, hasInstalledExtensions else { return }
        onSelectExtensions?()
        openSettings()
    }

    func openSettings() {
        guard !browsingBlocked, let onOpenSettings else { return }
        dismissPageFind()
        dismissTabs(restoreSearch: false)
        if !isNewPage { dismissSearch() }
        panel = nil
        onOpenSettings()
    }

    func showSettingsTab() {
        showUtilityTab(.settings)
    }

    func showImport() {
        guard !isPrivate else { return }
        showUtilityTab(.browserImport)
    }

    func openDownloads() {
        guard !browsingBlocked else { return }
        if preferences.appearance.downloadsPresentation == .tab {
            showUtilityTab(.downloads)
        } else {
            if isSettingsTabSelected { closeTab(UtilityTab.settings.rawValue) }
            prepareUtilityPresentation()
            panel = .downloads
        }
    }

    private func prepareUtilityPresentation() {
        dismissPageFind()
        dismissTabs(restoreSearch: false)
        if isNewPage { searchExpanded = false }
        else { dismissSearch() }
    }

    private func showUtilityTab(_ tab: UtilityTab) {
        guard !browsingBlocked else { return }
        prepareUtilityPresentation()
        panel = nil
        guard selectedUtilityTab != tab else { return }
        livePages[activeID]?.dismissWebsiteDialog()
        var tabs = utilityTabs
        if let selectedUtilityTab { tabs[selectedUtilityTab] = .background }
        tabs[tab] = .selected
        utilityTabs = tabs
    }

    private func backgroundUtilityTab() {
        if let selectedUtilityTab { utilityTabs[selectedUtilityTab] = .background }
    }

    func openExternalURLs(_ urls: [URL]) {
        guard !isShutDown else { return }
        pendingExternalURLs.append(contentsOf: urls.compactMap { AddressResolver().resolveExternal($0) })
        drainExternalURLs()
    }

    private typealias ExternalLinkRoute = (url: URL, spaceID: String)

    private var shouldAskExternalLinkSpace: Bool {
        !isPrivate && preferences.appearance.askExternalLinkSpace && previewSpaces.count > 1
    }

    private func externalLinkRuleDestination(_ url: URL) -> String? {
        guard !isPrivate, let host = url.host.flatMap(SiteOrigin.routingHost),
              let target = spaceLinkRules[host], previewSpaces.contains(where: { $0.id == target }) else { return nil }
        return target
    }

    private func drainExternalURLs() {
        guard hasRestored, !browsingBlocked, !setupSaving else { return }
        if !pendingExternalURLs.isEmpty {
            let urls = pendingExternalURLs
            pendingExternalURLs.removeAll()
            let fallback = previewSpaceID
            if shouldAskExternalLinkSpace {
                let unmatched = openExternalRuleMatches(urls)
                if !unmatched.isEmpty {
                    queuedExternalLinkSpaceRequests.append(ExternalLinkSpaceRequest(urls: unmatched, fallbackSpaceID: fallback))
                }
            } else {
                openExternalRoutes(urls.map { ($0, externalLinkRuleDestination($0) ?? fallback) })
            }
        }

        // Only one chooser at a time. The guide keeps its existing priority.
        guard externalLinkSpaceRequest == nil, !setupGuidePresented else { return }
        while !queuedExternalLinkSpaceRequests.isEmpty {
            let request = queuedExternalLinkSpaceRequests.removeFirst()
            let fallback = previewSpaces.contains(where: { $0.id == request.fallbackSpaceID })
                ? request.fallbackSpaceID : previewSpaceID
            if !shouldAskExternalLinkSpace {
                openExternalRoutes(request.urls.map { ($0, externalLinkRuleDestination($0) ?? fallback) })
                continue
            }
            let unmatched = openExternalRuleMatches(request.urls)
            if !unmatched.isEmpty {
                externalLinkSpaceRequest = ExternalLinkSpaceRequest(urls: unmatched, fallbackSpaceID: fallback)
                return
            }
        }
    }

    private func openExternalRuleMatches(_ urls: [URL]) -> [URL] {
        var matched: [ExternalLinkRoute] = []
        var unmatched: [URL] = []
        for url in urls {
            if let target = externalLinkRuleDestination(url) { matched.append((url, target)) }
            else { unmatched.append(url) }
        }
        openExternalRoutes(matched)
        return unmatched
    }

    func resolveExternalLinkSpaceRequest(_ id: UUID, spaceID: String?) {
        guard !isShutDown, let request = externalLinkSpaceRequest, request.id == id else { return }
        externalLinkSpaceRequest = nil
        if let spaceID {
            // The Settings window can change available spaces while the chooser
            // is up. Keep the URLs pending if the selected space went away.
            if browsingBlocked || !previewSpaces.contains(where: { $0.id == spaceID }) {
                queuedExternalLinkSpaceRequests.insert(request, at: 0)
            } else {
                openExternalRoutes(request.urls.map { ($0, externalLinkRuleDestination($0) ?? spaceID) })
            }
        }
        drainExternalURLs()
    }

    private func openExternalRoutes(_ routes: [ExternalLinkRoute]) {
        guard !routes.isEmpty else { return }
        backgroundUtilityTab()
        let originalSpace = previewSpaceID
        let destinations = routes.map(\.spaceID)
        let urls = routes.map(\.url)
        // Batch metadata first: only the selected incoming page needs a WebView.
        let reuseBlank = pages.count == 1 && activePage?.url.isEmpty == true &&
            activePage?.pinned == false && !searchEdited && searchText.isEmpty && livePages.isEmpty
        var incoming = urls.map { url -> PageRecord in
            var record = PageRecord.blank()
            record.url = url.absoluteString
            record.title = url.host ?? "Page"
            return record
        }
        if reuseBlank && destinations[0] == originalSpace {
            incoming[0].id = activeID
            pages.removeAll()
            closingPlaceholderID = nil
        }
        dismissTabs(restoreSearch: false)
        interactionRevision += 1
        let batches = Dictionary(grouping: zip(destinations, incoming), by: \.0)
        for space in previewSpaces {
            guard let batch = batches[space.id] else { continue }
            let records = batch.map(\.1)
            for record in records { previewMembership[record.id] = space.id }
            pages.insert(contentsOf: records, at: newTabInsertionIndex(in: space.id))
        }
        let finalSpace = destinations[destinations.count - 1]
        if finalSpace != originalSpace {
            if previewIncludes(activeID) { previewLastPage[originalSpace] = activeID }
            previewSpaceID = finalSpace
        }
        activeID = incoming[incoming.count - 1].id
        searchExpanded = false
        searchEdited = false
        searchText = urls[urls.count - 1].absoluteString
        addressError = nil
        panel = nil
        _ = webView(for: activeID)
        refreshActiveState()
        saveSession()
    }

    var canManageSavedTabSets: Bool {
        !isPrivate && hasRestored && !restoringStorage && !browsingBlocked && !isUtilityTabSelected &&
            store.savedTabSetsURL != nil
    }

    private var currentTabSetPages: [PageRecord] {
        guard canManageSavedTabSets else { return [] }
        return pages.filter { previewIncludes($0.id) && SavedTabSet.webAddress($0.url) != nil }
    }

    var savableTabSetCount: Int { currentTabSetPages.count }

    private var tabSetStorage: SavedTabSetStore? {
        guard canManageSavedTabSets, let file = store.savedTabSetsURL else { return nil }
        return SavedTabSetStore(file: file)
    }

    func savedTabSets() throws -> [SavedTabSet] { try tabSetStorage?.load() ?? [] }

    func saveTabSet(named name: String) throws {
        guard let storage = tabSetStorage else { throw SavedTabSetError.unavailable }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80, name.utf8.count <= 1_024,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw SavedTabSetError.invalidName
        }
        let pages = currentTabSetPages
        guard !pages.isEmpty else { throw SavedTabSetError.empty }
        guard pages.count <= SavedTabSetStore.maximumTabs else { throw SavedTabSetError.limit }
        let tabs = pages.map { SavedTabSet.Tab(title: String($0.title.unicodeScalars.prefix(256)), url: $0.url) }
        let snapshot = SavedTabSet(id: UUID(), name: name, savedAt: Date(), tabs: tabs,
                                   selectedIndex: pages.firstIndex(where: { $0.id == activeID }))
        try storage.write([snapshot] + storage.load())
    }

    func restoreTabSet(_ id: UUID) throws -> Bool {
        guard let storage = tabSetStorage, let set = try storage.load().first(where: { $0.id == id }) else { return false }
        let restored = set.tabs.map { PageRecord(id: UUID().uuidString, title: $0.title, url: $0.url) }
        guard let first = restored.first else { return false }
        for page in restored { previewMembership[page.id] = previewSpaceID }
        pages.append(contentsOf: restored)
        let selected = set.selectedIndex.flatMap { restored.indices.contains($0) ? restored[$0] : nil } ?? first
        activatePage(selected.id)
        return true
    }

    func deleteTabSet(_ id: UUID) throws -> Bool {
        guard let storage = tabSetStorage else { return false }
        let sets = try storage.load()
        guard sets.contains(where: { $0.id == id }) else { return false }
        try storage.write(sets.filter { $0.id != id })
        return true
    }


    func newPage() {
        addNewPage()
    }

    private func newTabInsertionIndex(openerID: String? = nil, in spaceID: String? = nil) -> Int {
        let position = preferences.appearance.tabBehavior.newTabPosition
        guard position != .end else { return pages.endIndex }
        let destinationSpace = spaceID ?? previewSpaceID
        let ordinary = topLevelPages(in: destinationSpace).filter { !$0.pinned }
        let firstIndex = ordinary.first.flatMap { first in pages.firstIndex { $0.id == first.id } } ?? pages.endIndex
        guard position == .afterCurrent else { return firstIndex }

        let opener = openerID.flatMap { previewIncludes($0) ? tabID(for: $0) : nil }
        let selected = destinationSpace == previewSpaceID ? activeID : previewLastPage[destinationSpace]
        let anchor = opener ?? selected.map { tabID(for: $0) }
        let following: ArraySlice<PageRecord>
        var destination = firstIndex
        if let index = ordinary.firstIndex(where: { $0.id == anchor }),
           let pageIndex = pages.firstIndex(where: { $0.id == anchor }) {
            destination = pageIndex + 1
            following = ordinary.dropFirst(index + 1)
        } else {
            following = ordinary[...]
        }
        // Insert consecutive links from the same opener in click order.
        if let opener, let last = following.prefix(while: { tab in
            popupOpeners[tab.id].map { tabID(for: $0) } == opener
        }).last, let index = pages.firstIndex(where: { $0.id == last.id }) {
            destination = index + 1
        }
        return destination
    }

    private func addNewPage(openerID: String? = nil) {
        guard !browsingBlocked else { return }
        backgroundUtilityTab()
        dismissTabs(restoreSearch: false)
        interactionRevision += 1
        let page = PageRecord.blank()
        previewMembership[page.id] = previewSpaceID
        pages.insert(page, at: newTabInsertionIndex(openerID: openerID))
        activeID = page.id
        searchExpanded = false
        searchText = ""
        searchEdited = false
        addressError = nil
        panel = nil
        refreshActiveState()
        searchFocusToken += 1
        saveSession()
    }

    func selectAdjacentPage(_ offset: Int) {
        guard canSwitchPages else { return }
        let ordered = tabCommandIDs
        guard let index = ordered.firstIndex(of: selectedTabID) else { return }
        let destination = (index + offset % ordered.count + ordered.count) % ordered.count
        let id = ordered[destination]
        guard id != selectedTabID else { return }
        activateTab(id)
    }

    func selectNumberedPage(_ number: Int) {
        guard canSwitchPages, (1...9).contains(number) else { return }
        let ordered = tabCommandIDs
        let index = number == 9 ? ordered.count - 1 : number - 1
        guard ordered.indices.contains(index), ordered[index] != selectedTabID else { return }
        activateTab(ordered[index])
    }

    func canDuplicatePage(_ id: String) -> Bool {
        !tabCommandsBlocked && pages.contains(where: { $0.id == id })
    }

    func duplicatePage(_ id: String) {
        guard canDuplicatePage(id), let index = pages.firstIndex(where: { $0.id == id }) else { return }
        if let group = splitGroup(containing: id) {
            let originals = pages.filter { group.layout.pageIDs.contains($0.id) }
            let mapping = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, UUID().uuidString) })
            let copies = originals.map { original -> PageRecord in
                var copy = pageSnapshot(original)
                copy.id = mapping[original.id]!
                copy.setPinned(false)
                return copy
            }
            let anchorIndex = pages.firstIndex(where: { $0.id == group.id }) ?? index
            let destination = pages[anchorIndex].pinned ? (pages.firstIndex(where: { !$0.pinned }) ?? pages.endIndex) : anchorIndex + 1
            pages.insert(contentsOf: copies, at: destination)
            let layout = group.layout.remappingPages(mapping)
            let anchor = mapping[group.id]!
            savedSplitGroups.append(SavedSplitGroup(id: anchor, activeID: mapping[group.activeID]!, layout: layout))
            activateTab(anchor)
            return
        }
        let source = pages[index]
        var copy = pageSnapshot(source)
        copy.id = UUID().uuidString
        copy.setPinned(false)
        let destination = source.pinned ? (pages.firstIndex(where: { !$0.pinned }) ?? pages.endIndex) : index + 1
        pages.insert(copy, at: destination)
        activatePage(copy.id)
    }

    func canCloseOtherPages(_ id: String) -> Bool {
        !tabCommandsBlocked && pages.contains(where: { $0.id == id }) &&
        topLevelPages.contains(where: { !$0.pinned && $0.id != tabID(for: id) })
    }

    func closeOtherPages(_ id: String) {
        guard canCloseOtherPages(id) else { return }
        closePages(tabCommandPages.filter { !$0.pinned && $0.id != tabID(for: id) }.map(\.id), retaining: id)
    }

    func canClosePagesToRight(of id: String) -> Bool {
        !tabCommandsBlocked && !pageIDsToRight(of: id).isEmpty
    }

    func closePagesToRight(of id: String) {
        guard canClosePagesToRight(of: id) else { return }
        closePages(pageIDsToRight(of: id), retaining: id)
    }

    private func pageIDsToRight(of id: String) -> [String] {
        let ordered = tabCommandPages
        guard let index = ordered.firstIndex(where: { $0.id == tabID(for: id) }) else { return [] }
        return ordered.dropFirst(index + 1).filter { !$0.pinned }.map(\.id)
    }

    private func closePages(_ ids: [String], retaining targetID: String) {
        sessionWriteBatchDepth += 1
        defer {
            sessionWriteBatchDepth -= 1
            if sessionWriteBatchDepth == 0 { saveSession() }
        }
        // Select a survivor first so closing an active candidate never loads
        // intermediate tabs that the same command will immediately close.
        if ids.contains(activeTabID) { activateTab(targetID) }
        for id in ids.reversed() { closeTab(id) }
    }

    private func pageSnapshot(_ source: PageRecord) -> PageRecord {
        var record = source
        if let live = livePages[source.id] {
            if let url = live.effectiveURL,
               ["http", "https", "about"].contains(url.scheme?.lowercased() ?? "") {
                record.url = url.absoluteString
            }
            if let title = live.webView.title, !title.isEmpty {
                record.title = String(title.unicodeScalars.prefix(512))
            }
        }
        return record
    }

    private func pageAfterClosingTab(_ id: String, prefersNeighbor: Bool, returnsToOpener: Bool) -> String? {
        if returnsToOpener, let opener = popupOpeners[id],
           previewIncludes(opener), pages.contains(where: { $0.id == opener }) {
            return opener
        }
        let ordered = tabCommandPages
        guard let index = ordered.firstIndex(where: { $0.id == id }) else { return nil }
        let survivors = ordered.filter { $0.id != id }
        guard !survivors.isEmpty else { return nil }
        let behavior = preferences.appearance.tabBehavior
        if behavior.newTabAfterLast, !ordered[index].pinned, survivors.allSatisfy(\.pinned) { return nil }
        if behavior.closeSelection == .recent,
           let recent = recentlyViewedPageIDs.reversed().first(where: { previewIncludes($0) && tabID(for: $0) != id }) {
            return recent
        }
        if prefersNeighbor { return tabFocusedPageID(survivors[min(index, survivors.count - 1)].id) }
        return pages.first { previewIncludes($0.id) && tabID(for: $0.id) != id }?.id
    }

    func closeTab(_ id: String) {
        guard !browsingBlocked else { return }
        if let tab = UtilityTab(rawValue: id) {
            guard tab != .browserImport || !isImportTabApplying else { return }
            if utilityTabs[tab] != nil { utilityTabs.removeValue(forKey: tab) }
            return
        }
        guard let group = splitGroup(containing: id) else {
            sessionWriteBatchDepth += 1
            defer {
                sessionWriteBatchDepth -= 1
                saveSession()
            }
            if id == activeID, let destination = pageAfterClosingTab(id, prefersNeighbor: true, returnsToOpener: true) {
                activatePage(destination)
            }
            closePage(id)
            return
        }
        let members = pages.filter { group.layout.pageIDs.contains($0.id) }.map(pageSnapshot)
        guard let record = members.first(where: { $0.id == group.id }), let anchorIndex = pages.firstIndex(where: { $0.id == group.id }) else { return }
        let indices = members.compactMap { member in pages.firstIndex(where: { $0.id == member.id }) }
        let entry = ClosedPage(record: record, index: anchorIndex,
                               groupIndex: topLevelPages.filter { $0.pinned == record.pinned }.firstIndex(where: { $0.id == group.id }) ?? 0,
                               members: members, indices: indices, splitGroup: group.state)
        sessionWriteBatchDepth += 1
        let previousClosing = closingWholeGroup
        closingWholeGroup = true
        defer {
            closingWholeGroup = previousClosing
            sessionWriteBatchDepth -= 1
            rememberClosedPage(entry)
            saveSession()
        }
        if group.layout.pageIDs.contains(activeID) {
            if let destination = pageAfterClosingTab(group.id, prefersNeighbor: true, returnsToOpener: false) {
                activatePage(destination)
            } else {
                newPage()
                closingPlaceholderID = activeID
            }
        }
        for member in members { closePage(member.id) }
    }

    func closePage(_ id: String) {
        closePage(id, automatically: false)
    }

    private func rememberClosedPage(_ entry: ClosedPage) {
        closedPages.append(entry)
        // Automatic closing must leave every entry recoverable for this session.
        // Keep the existing limit for manually closed tabs and groups.
        if entry.automaticSpaceID == nil,
           closedPages.lazy.filter({ $0.automaticSpaceID == nil }).dropFirst(40).first != nil,
           let oldestManual = closedPages.firstIndex(where: { $0.automaticSpaceID == nil }) {
            closedPages.remove(at: oldestManual)
        }
    }

    private func closePage(_ id: String, automatically: Bool) {
        guard !browsingBlocked else { return }
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        // Keep only metadata. A closed page must release its WebView and the
        // document it owns, even while its URL remains available to reopen.
        if !closingWholeGroup && !isUntouchedClosingPlaceholder(id) {
            let record = pageSnapshot(pages[index])
            let groupIndex = pages[..<index].filter { $0.pinned == record.pinned }.count
            let spaceID = automatically ? (previewMembership[id] ?? "default") : nil
            rememberClosedPage(ClosedPage(record: record, index: index, groupIndex: groupIndex, automaticSpaceID: spaceID))
        }
        if closingPlaceholderID == id { closingPlaceholderID = nil }
        let closingActivePage = id == activeID
        let destination = closingActivePage && splitGroup(containing: id) == nil
            ? pageAfterClosingTab(id, prefersNeighbor: false, returnsToOpener: true) : nil
        popupOpeners.removeValue(forKey: id)
        popupOpeners = popupOpeners.filter { $0.value != id }
        var survivingSplitID: String?
        if let groupIndex = savedSplitGroups.firstIndex(where: { $0.layout.pageIDs.contains(id) }) {
            let group = savedSplitGroups[groupIndex]
            let layout = group.layout
            let visibleIndex = layout.pageIDs.firstIndex(of: id) ?? 0
            let remaining = layout.removingPage(id)
            if closingActivePage, let survivors = remaining?.pageIDs, !survivors.isEmpty {
                survivingSplitID = survivors[min(visibleIndex, survivors.count - 1)]
            }
            if let remaining, remaining.pageIDs.count > 1 {
                let anchor = group.id == id ? (pages.first { $0.id != id && remaining.pageIDs.contains($0.id) }?.id ?? remaining.pageIDs[0]) : group.id
                let focus = group.activeID == id ? remaining.pageIDs[min(visibleIndex, remaining.pageIDs.count - 1)] : group.activeID
                savedSplitGroups[groupIndex] = SavedSplitGroup(id: anchor, activeID: focus, layout: remaining)
            } else { savedSplitGroups.remove(at: groupIndex) }
        }
        interactionRevision += 1
        livePages[id]?.stop()
        livePages.removeValue(forKey: id)
        deferredBackgroundRequests.removeValue(forKey: id)
        sleepingPages.removeValue(forKey: id)
        inactiveSince.removeValue(forKey: id)
        updateTabInactivity()
        pageIcons.removeValue(forKey: id)
        readingProgress.removeValue(forKey: id)
        errors.removeValue(forKey: id)
        pages.remove(at: index)
        if let survivingSplitID {
            activeID = survivingSplitID
        } else if closingActivePage {
            if let destination {
                activeID = destination
            } else {
                let page = PageRecord.blank()
                previewMembership[page.id] = previewSpaceID
                pages.append(page)
                activeID = page.id
                closingPlaceholderID = page.id
            }
        }
        if closingActivePage {
            searchText = isNewPage ? "" : (activePage?.url ?? "")
            searchEdited = false
            addressError = nil
        }
        rememberGroupFocus(activeID)
        for visibleID in visiblePageIDs { _ = webView(for: visibleID) }
        refreshActiveState()
        if closingActivePage && isNewPage { searchFocusToken += 1 }
        saveSession()
    }

    @discardableResult
    func reopenClosedPage() -> Bool {
        guard canReopenClosedPage, var closed = closedPages.popLast() else { return false }
        if let id = closingPlaceholderID, isUntouchedClosingPlaceholder(id),
           let index = pages.firstIndex(where: { $0.id == id }) {
            pages.remove(at: index)
        }
        closingPlaceholderID = nil
        if let members = closed.members, let indices = closed.indices, let group = closed.splitGroup {
            let mapping = Dictionary(uniqueKeysWithValues: members.map { record in
                (record.id, pages.contains(where: { $0.id == record.id }) ? UUID().uuidString : record.id)
            })
            let restored = zip(members, indices).sorted(by: { $0.1 < $1.1 }).map { record, _ -> PageRecord in
                var restored = record
                restored.id = mapping[record.id]!
                return restored
            }
            // Restore one common tab at its saved position within its pin
            // group, even if other tabs changed pin state while it was closed.
            let slots = topLevelPages.filter { $0.pinned == closed.record.pinned }.compactMap { tab in
                pages.firstIndex(where: { $0.id == tab.id })
            }
            let position = min(closed.groupIndex, slots.count)
            let lower = position > 0 ? slots[position - 1] + 1 : 0
            let upper = position < slots.count ? slots[position] : pages.count
            let anchorOffset = members.firstIndex(where: { $0.id == group.id }) ?? 0
            pages.insert(contentsOf: restored, at: min(max(closed.index - anchorOffset, lower), upper))
            if var layout = SplitLayout(state: group.layout, pages: members, activeID: group.activeID) {
                if mapping.contains(where: { $0.key != $0.value }) { layout = layout.remappingPages(mapping) }
                savedSplitGroups.append(SavedSplitGroup(id: mapping[group.id]!, activeID: mapping[group.activeID]!, layout: layout))
            }
            activatePage(mapping[group.activeID]!)
            return true
        }
        if pages.contains(where: { $0.id == closed.record.id }) {
            closed.record.id = UUID().uuidString
        }
        // Preserve the original array position where possible while keeping
        // the page's position within its pin group after intervening edits.
        let groupSlots = pages.indices.filter { pages[$0].pinned == closed.record.pinned }
        let groupIndex = min(closed.groupIndex, groupSlots.count)
        let lower = groupIndex > 0 ? groupSlots[groupIndex - 1] + 1 : 0
        let upper = groupIndex < groupSlots.count ? groupSlots[groupIndex] : pages.count
        let destination = closed.automaticSpaceID.flatMap { spaceID in
            previewSpaces.contains(where: { $0.id == spaceID }) ? spaceID : nil
        }
        if let destination { previewMembership[closed.record.id] = destination }
        pages.insert(closed.record, at: min(max(closed.index, lower), upper))
        if let destination, destination != previewSpaceID {
            previewLastPage[destination] = closed.record.id
            previewSwitchSpace(destination)
            return true
        }
        // A physically closed leaf reopens as an ordinary page; other saved
        // arrangements remain intact.
        activatePage(closed.record.id)
        return true
    }

    private func isUntouchedClosingPlaceholder(_ id: String) -> Bool {
        guard closingPlaceholderID == id,
              let record = pages.first(where: { $0.id == id }), record.url.isEmpty, !record.pinned,
              ["New Tab", "Новая вкладка"].contains(record.title), livePages[id] == nil else { return false }
        return id != activeID || (!searchEdited && searchText.isEmpty)
    }

    func activatePage(_ id: String) {
        guard !browsingBlocked else { return }
        guard pages.contains(where: { $0.id == id }) else { return }
        backgroundUtilityTab()
        if id != activeID, closingPlaceholderID == id { closingPlaceholderID = nil }
        dismissTabs(restoreSearch: false)
        interactionRevision += 1
        activeID = id
        rememberGroupFocus(id)
        searchExpanded = false
        searchEdited = false
        searchText = isNewPage ? "" : (activePage?.url ?? "")
        addressError = nil
        panel = nil
        for visibleID in visiblePageIDs { _ = webView(for: visibleID) }
        refreshActiveState()
        if isNewPage { searchFocusToken += 1 }
        saveSession()
    }

    func togglePagePin(_ id: String) {
        guard !browsingBlocked else { return }
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        if closingPlaceholderID == id { closingPlaceholderID = nil }
        interactionRevision += 1
        let members = splitGroup(containing: id)?.layout.pageIDs ?? [id]
        let pinned = !pages[index].pinned
        for memberIndex in pages.indices where members.contains(pages[memberIndex].id) { pages[memberIndex].setPinned(pinned) }
        if currentTabAutoCloseDelay != nil { updateTabInactivity() }
        saveSession()
    }

    private func pinnedTabDestinations(_ id: String) -> [(index: Int, url: URL)] {
        guard !tabCommandsBlocked else { return [] }
        let members = splitGroup(containing: id)?.layout.pageIDs ?? [id]
        return pages.indices.compactMap { index in
            let page = pages[index]
            guard members.contains(page.id), page.pinned, let address = page.pinnedURL,
                  address != page.url, let url = URL(string: address), PageScrollPosition.permits(url) else { return nil }
            return (index, url)
        }
    }

    func canReturnPinnedTab(_ id: String) -> Bool { !pinnedTabDestinations(id).isEmpty }

    func returnPinnedTab(_ id: String) {
        let destinations = pinnedTabDestinations(id)
        guard !destinations.isEmpty else { return }
        interactionRevision += 1
        sessionWriteBatchDepth += 1
        defer {
            sessionWriteBatchDepth -= 1
            saveSession()
        }
        for (index, url) in destinations {
            let pageID = pages[index].id
            setPageDestination(url, at: index)
            sleepingPages.removeValue(forKey: pageID)
            readingProgress.removeValue(forKey: pageID)
            pageIcons[pageID] = siteIconCache?.image(for: url)
            if pageID == activeID {
                searchText = url.absoluteString
                searchExpanded = false
                searchEdited = false
                addressError = nil
            }
            if let page = livePages[pageID] { page.load(url) }
            else if visiblePageIDs.contains(pageID) { _ = webView(for: pageID) }
        }
        refreshActiveState()
    }

    @discardableResult
    func movePage(_ id: String, relativeTo targetID: String, after: Bool) -> Bool {
        guard !browsingBlocked, id != targetID,
              let source = pages.first(where: { $0.id == id }),
              let target = pages.first(where: { $0.id == targetID }),
              source.pinned == target.pinned else { return false }
        let slots = pages.indices.filter { pages[$0].pinned == source.pinned && previewIncludes(pages[$0].id) }
        var group = slots.map { pages[$0] }
        guard let sourceIndex = group.firstIndex(where: { $0.id == id }) else { return false }
        let moving = group.remove(at: sourceIndex)
        guard let targetIndex = group.firstIndex(where: { $0.id == targetID }) else { return false }
        let destination = targetIndex + (after ? 1 : 0)
        guard destination != sourceIndex else { return false }
        group.insert(moving, at: destination)

        // Keep the other pin group's records in their original slots so
        // unpinning continues to expose the existing session order.
        var reordered = pages
        for (slot, page) in zip(slots, group) { reordered[slot] = page }
        interactionRevision += 1
        pages = reordered
        saveSession()
        return true
    }

    @discardableResult
    func moveTab(_ id: String, relativeTo targetID: String, after: Bool) -> Bool {
        let sourceID = tabID(for: id), targetID = tabID(for: targetID)
        guard !browsingBlocked, sourceID != targetID,
              let source = topLevelPages.first(where: { $0.id == sourceID }),
              let target = topLevelPages.first(where: { $0.id == targetID }), source.pinned == target.pinned else { return false }
        var order = topLevelPages.filter { $0.pinned == source.pinned }.map(\.id)
        guard let old = order.firstIndex(of: sourceID) else { return false }
        order.remove(at: old)
        guard let targetIndex = order.firstIndex(of: targetID) else { return false }
        let destination = targetIndex + (after ? 1 : 0)
        guard old != destination else { return false }
        order.insert(sourceID, at: destination)
        let records = order.flatMap { tab -> [PageRecord] in
            let ids = splitGroup(containing: tab)?.layout.pageIDs ?? [tab]
            return pages.filter { ids.contains($0.id) }
        }
        let slots = pages.indices.filter { pages[$0].pinned == source.pinned && previewIncludes(pages[$0].id) }
        guard slots.count == records.count else { return false }
        var reordered = pages
        for (slot, page) in zip(slots, records) { reordered[slot] = page }
        pages = reordered
        interactionRevision += 1
        saveSession()
        return true
    }

    @discardableResult
    func copyCurrentPageLink(to pasteboard: NSPasteboard? = nil) -> Bool {
        copyPageLink(activeID, to: pasteboard)
    }

    @discardableResult
    func copyPageLink(_ id: String, to pasteboard: NSPasteboard? = nil) -> Bool {
        guard let link = pageLink(id) else { return false }
        let board = pasteboard ?? .general
        board.clearContents()
        board.setString(link, forType: .URL)
        return board.setString(link, forType: .string)
    }

    func openSearch() {
        guard !browsingBlocked else { return }
        backgroundUtilityTab()
        dismissPageFind()
        dismissTabs(restoreSearch: false)
        // A repeated shortcut selects the current draft rather than discarding it.
        if searchExpanded, persistentToolbarAddress != nil {
            searchFocusToken += 1
            return
        }
        if !isNewPage { searchText = persistentToolbarAddress ?? "" }
        searchEdited = false
        addressError = nil
        panel = nil
        searchExpanded = true
        searchFocusToken += 1
    }

    func toggleTabs() {
        guard !browsingBlocked else { return }
        dismissPageFind()
        if tabsPinned { dismissTabs(); return }
        cancelTabsHoverTask()
        tabsSearchPageID = searchExpanded ? activeID : nil
        panel = nil
        searchExpanded = false
        tabsPinned = true
        tabsPresented = true
    }

    func dismissTabs(restoreSearch: Bool = true) {
        // Navigation and explicit dismissal also cancel a dwell that has not
        // presented yet, so an old pointer event cannot reopen the popup.
        cancelTabsHoverTask()
        tabsIconHovered = false
        tabsPopupHovered = false
        let wasPinned = tabsPinned
        tabsPresented = false
        tabsPinned = false
        if restoreSearch, wasPinned, tabsSearchPageID == activeID { searchExpanded = true }
        tabsSearchPageID = nil
    }

    func hoverTabsIcon(_ hovering: Bool) {
        guard !browsingBlocked else { return }
        guard tabsIconHovered != hovering else { return }
        tabsIconHovered = hovering
        updateTabsHover()
    }

    func hoverTabsPopup(_ hovering: Bool) {
        guard (!hovering || tabsPresented), tabsPopupHovered != hovering else { return }
        tabsPopupHovered = hovering
        updateTabsHover()
    }

    private func updateTabsHover() {
        cancelTabsHoverTask()
        guard !tabsPinned else { return }
        if tabsIconHovered || tabsPopupHovered {
            guard !tabsPresented, tabsIconHovered, panel == nil else { return }
            tabsHoverTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(130))
                guard !Task.isCancelled, let self, self.tabsIconHovered,
                      !self.tabsPinned, self.panel == nil else { return }
                // Preview never changes search expansion, its draft or focus.
                self.tabsPresented = true
                self.tabsHoverTask = nil
            }
        } else if tabsPresented {
            tabsHoverTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self, !self.tabsIconHovered,
                      !self.tabsPopupHovered, !self.tabsPinned else { return }
                self.dismissTabs()
            }
        }
    }

    private func cancelTabsHoverTask() {
        tabsHoverTask?.cancel()
        tabsHoverTask = nil
    }

    func dismissSearch() {
        searchExpanded = false
        searchEdited = false
        addressError = nil
        if !isNewPage { searchText = persistentToolbarAddress ?? activePage?.url ?? "" }
    }

    func submitSearch() {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            addressError = nil
            return
        }
        do {
            let url = try AddressResolver().resolve(searchText, engine: preferences.searchEngine)
            navigate(url)
        } catch {
            addressFailure = error as? AddressError
            addressError = error.localizedDescription
        }
    }

    func homeSiteIcon(_ site: Bookmark) -> NSImage? {
        if let page = pages.first(where: { $0.url == site.url }), let icon = tabIcon(page.id) { return icon }
        return URL(string: site.url).flatMap { siteIconCache?.image(for: $0) }
    }

    func addBookmark(url: String, title: String) async throws {
        guard !isPrivate, !isShutDown, hasRestored, !dataImportBusy, !bookmarksBusy else {
            throw CoreStoreError(message: "Unable to access local data. Try again.")
        }
        guard let parsed = URL(string: url), let valid = AddressResolver().resolveExternal(parsed) else { throw AddressError.invalid }
        guard !bookmarks.contains(where: { $0.url == valid.absoluteString }) else { return }
        bookmarksBusy = true
        defer { bookmarksBusy = false }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = try await store.execute(["op": "bookmark_add", "url": valid.absoluteString, "title": name.isEmpty ? (valid.host ?? url) : String(name.prefix(512))])
        if !isShutDown { bookmarks = snapshot.bookmarks }
    }

    func removeBookmark(_ id: String) async throws {
        guard !isPrivate, !isShutDown, hasRestored, !dataImportBusy, !bookmarksBusy else {
            throw CoreStoreError(message: "Unable to access local data. Try again.")
        }
        bookmarksBusy = true
        defer { bookmarksBusy = false }
        let snapshot = try await store.execute(["op": "bookmark_remove", "id": id])
        if !isShutDown { bookmarks = snapshot.bookmarks }
    }

    func addHomeSite(address: String, title: String) async throws {
        guard !isPrivate, !isShutDown, hasRestored else { throw CoreStoreError(message: "Unable to access local data. Try again.") }
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = input.contains("://") ? input : "https://" + input
        guard !input.isEmpty, !input.contains(where: { $0.isWhitespace }),
              let url = URL(string: candidate), let valid = AddressResolver().resolveExternal(url) else { throw AddressError.invalid }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = name.isEmpty ? (valid.host ?? input) : name
        guard display.count <= 512 else { throw CoreStoreError(message: "Enter a valid site address and name") }
        homeSitesRevision += 1
        let revision = homeSitesRevision
        let snapshot = try await store.execute(["op": "home_site_add", "url": valid.absoluteString, "title": display])
        if !isShutDown && revision == homeSitesRevision { homeSites = snapshot.homeSites }
    }

    func removeHomeSite(_ id: String) {
        guard !isPrivate, !isShutDown, hasRestored else { return }
        homeSitesRevision += 1
        let revision = homeSitesRevision
        store.submit(["op": "home_site_remove", "id": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.isShutDown else { return }
                switch result {
                case .success(let snapshot):
                    if revision == self.homeSitesRevision { self.homeSites = snapshot.homeSites }
                case .failure(let error): self.reportStorageError(error)
                }
            }
        }
    }

    func navigate(_ url: URL) {
        guard !browsingBlocked else { return }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              let index = pages.firstIndex(where: { $0.id == activeID }) else { return }
        backgroundUtilityTab()
        dismissTabs(restoreSearch: false)
        interactionRevision += 1
        let existing = livePages[activeID]
        setPageDestination(url, at: index)
        pageError = nil
        addressError = nil
        searchText = url.absoluteString
        searchExpanded = false
        searchEdited = false
        panel = nil
        if let existing { existing.load(url) }
        else { _ = webView(for: activeID) }
        refreshActiveState()
        saveSession()
    }

    private func setPageDestination(_ url: URL, at index: Int) {
        pages[index].url = url.absoluteString
        pages[index].rememberPinnedURL()
        pages[index].scrollPosition = nil
        pages[index].title = url.host ?? "Page"
        errors.removeValue(forKey: pages[index].id)
    }

    func webView(for id: String) -> WKWebView? {
        guard !isShutDown else { return nil }
        if let page = livePages[id] { return page.webView }
        guard visiblePageIDs.contains(id), let record = pages.first(where: { $0.id == id }),
              let url = URL(string: record.url), !record.url.isEmpty else { return nil }
        let page = WebPage(id: id, model: self, websiteDataStore: websiteDataStore)
        page.applyAppearance(effectiveDark: effectiveSiteDark)
        livePages[id] = page
        if id == activeID, !isPrivate, !isUtilityTabSelected {
            extensionHost?.prepareStyleNavigation(page.webView)
        }
        let deferredRequest = deferredBackgroundRequests.removeValue(forKey: id)
        if let sleeping = sleepingPages.removeValue(forKey: id), sleeping.url == record.url {
            applySiteZoom(id, url: url)
            // Public WebKit state autoloads its current item and retains Back/Forward.
            page.webView.interactionState = sleeping.interactionState
            page.restoreScrollPosition(sleeping.scrollPosition)
        } else {
            if let deferredRequest, deferredRequest.url == url { page.load(deferredRequest) }
            else { page.load(url) }
            if let position = record.scrollPosition, position.isValid, PageScrollPosition.permits(url), !isPrivate {
                page.restoreScrollPosition(position.point, for: url)
            }
        }
        updateTabInactivity()
        return page.webView
    }

    func isPageSleeping(_ id: String) -> Bool { sleepingPages[id] != nil }

    /// Reading hover information must never instantiate or wake a WebView.
    func pageResourceState(_ id: String) -> TabResourceState? {
        guard let record = pages.first(where: { $0.id == id }) else { return nil }
        if livePages[id] != nil { return .loaded }
        if sleepingPages[id] != nil { return .sleeping }
        return record.url.isEmpty ? .empty : .unloaded
    }

    /// Observe only a retained view. A hover must never activate, instantiate,
    /// wake or persist a page just to obtain a process footprint.
    func pageMemorySample(_ id: String) -> TabMemorySample? {
        guard !isShutDown, let view = livePages[id]?.webView,
              let processID = TabMemoryReader.processIdentifier(of: view),
              let bytes = TabMemoryReader.footprint(of: processID),
              TabMemoryReader.processIdentifier(of: view) == processID else { return nil }
        let shared = livePages.contains { otherID, page in
            otherID != id && TabMemoryReader.processIdentifier(of: page.webView) == processID
        }
        return TabMemorySample(processID: processID, bytes: bytes, isShared: shared)
    }

    private func updateTabInactivity() {
        guard !isShutDown else { return }
        let now = tabSleepClock()
        guard now.isFinite else { return }
        let visible = Set(visiblePageIDs)
        let autoClose = currentTabAutoCloseDelay != nil
        var tracked = Set(livePages.keys)
        if autoClose { tracked.formUnion(pages.lazy.filter { !$0.url.isEmpty && !$0.pinned }.map(\.id)) }
        inactiveSince = inactiveSince.filter { tracked.contains($0.key) && !visible.contains($0.key) }
        for id in tracked where !visible.contains(id) && inactiveSince[id] == nil {
            inactiveSince[id] = now
        }
        if inactiveSince.isEmpty || (currentTabSleepDelay == nil && !autoClose) {
            tabSleepTimer?.invalidate()
            tabSleepTimer = nil
        } else if tabSleepTimer == nil {
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.sleepInactivePages() }
            }
            timer.tolerance = 10
            RunLoop.main.add(timer, forMode: .common)
            tabSleepTimer = timer
        }
    }

    func sleepInactivePages() async {
        guard hasRestored, !isShutDown, !browsingBlocked, !restoringStorage, !checkingTabSleep else { return }
        checkingTabSleep = true
        defer { checkingTabSleep = false; updateTabInactivity() }
        updateTabInactivity()
        if currentTabAutoCloseDelay != nil { await automaticallyCloseInactiveTabs() }
        guard !isShutDown, let delay = currentTabSleepDelay else { return }
        let now = tabSleepClock()
        let candidates = pages.map(\.id).filter { id in
            inactiveSince[id].map { now - $0 >= delay } ?? false
        }
        for id in candidates {
            guard let page = livePages[id], let since = inactiveSince[id],
                  !visiblePageIDs.contains(id),
                  !keepsTabAwake(page.effectiveURL),
                  let snapshot = await inactivePageSnapshot(page) else { continue }
            // A click, navigation, import or close may occur during the WebKit checks.
            guard !browsingBlocked, inactiveSince[id] == since,
                  let currentDelay = currentTabSleepDelay, tabSleepClock() - since >= currentDelay,
                  !visiblePageIDs.contains(id), !keepsTabAwake(snapshot.url),
                  isCurrentInactiveSnapshot(snapshot, of: page, id: id),
                  let interactionState = page.webView.interactionState else { continue }
            sleepingPages[id] = SleepingPage(url: snapshot.url.absoluteString, interactionState: interactionState,
                                             scrollPosition: snapshot.scrollPosition)
            page.stop()
            livePages.removeValue(forKey: id)
        }
    }

    private var currentTabAutoCloseDelay: TimeInterval? {
        isPrivate ? nil : preferences.appearance.tabAutoCloseInterval.seconds
    }

    private func automaticallyCloseInactiveTabs() async {
        for record in pages {
            guard let since = inactiveSince[record.id], canAutomaticallyClose(record, since: since) else { continue }
            if let page = livePages[record.id] {
                guard let snapshot = await inactivePageSnapshot(page),
                      isCurrentInactiveSnapshot(snapshot, of: page, id: record.id),
                      canAutomaticallyClose(record, since: since) else { continue }
            }
            closePage(record.id, automatically: true)
        }
    }

    private func inactivePageSnapshot(_ page: WebPage) async -> PageSleepSnapshot? {
        guard !downloads.hasActiveTransfer(from: page.webView) else { return nil }
        return await page.sleepSnapshot()
    }

    private func isCurrentInactiveSnapshot(_ snapshot: PageSleepSnapshot, of page: WebPage, id: String) -> Bool {
        livePages[id] === page && page.isCurrentSleepSnapshot(snapshot) && page.effectiveURL == snapshot.url &&
            !downloads.hasActiveTransfer(from: page.webView) &&
            pages.first(where: { $0.id == id })?.url == snapshot.url.absoluteString
    }

    private func canAutomaticallyClose(_ record: PageRecord, since: TimeInterval) -> Bool {
        guard !isShutDown, !browsingBlocked, !restoringStorage, let delay = currentTabAutoCloseDelay,
              inactiveSince[record.id] == since, tabSleepClock() - since >= delay,
              record.id != activeID, !visiblePageIDs.contains(record.id), splitGroup(containing: record.id) == nil,
              let current = pages.first(where: { $0.id == record.id }), !current.pinned, current.url == record.url,
              let url = URL(string: current.url), Self.tabSleepSite(url) != nil else { return false }
        return !keepsTabAwake(url)
    }

    private var currentTabSleepDelay: TimeInterval? {
        guard let delay = preferences.appearance.tabSleepInterval.seconds else { return nil }
        if preferences.appearance.savePower && ProcessInfo.processInfo.isLowPowerModeEnabled { return min(delay, 5 * 60) }
        return delay
    }

    /// An exception covers a host across HTTP/HTTPS and ports.
    static func tabSleepSite(_ url: URL?) -> String? {
        zoomHost(url).flatMap { SiteOrigin.key(protocol: "https", host: $0, port: 443) }
    }

    private func keepsTabAwake(_ url: URL?) -> Bool {
        guard let site = Self.tabSleepSite(url) else { return false }
        return preferences.appearance.tabSleepExceptions.contains(site)
    }

    @discardableResult
    func addTabSleepException(_ address: String) -> Bool {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let absolute = value.contains("://") ? value : "https://" + value
        guard let url = URL(string: absolute), let valid = AddressResolver().resolveExternal(url),
              let site = Self.tabSleepSite(valid) else { return false }
        return setTabSleepException(site, keepsAwake: true)
    }

    @discardableResult
    func setTabSleepException(_ site: String, keepsAwake: Bool) -> Bool {
        guard !isPrivate, canManageWebsites, Self.tabSleepSite(URL(string: site)) == site else { return false }
        var options = preferences
        var exceptions = Set(options.appearance.tabSleepExceptions)
        if keepsAwake {
            guard exceptions.insert(site).inserted else { return true }
            guard exceptions.count <= 256 else { return false }
        } else if exceptions.remove(site) == nil {
            return true
        }
        options.appearance.tabSleepExceptions = exceptions.sorted()
        updatePreferences(options)
        return true
    }

    deinit { tabSleepTimer?.invalidate() }

    func shutdown() {
        guard !isShutDown else { return }
        commitHomeColors()
        // Capture the latest divider position even if the window closes during a drag.
        saveSession()
        if hasRestored, let automaticTabSession {
            automaticTabSession.closedPages = closedPages.filter { $0.automaticSpaceID != nil }
            automaticTabSession.inactiveSince = currentTabAutoCloseDelay == nil ? [:] : inactiveSince
        }
        isShutDown = true
        scrollSaveTask?.cancel()
        scrollSaveTask = nil
        pageFind.shutdown()
        pagePrint.shutdown()
        passwords.shutdown()
        extensionHost?.shutdown()
        extensionHost = nil
        onNewPrivateWindow = nil
        onOpenSettings = nil
        onSelectExtensions = nil
        cancelTabsHoverTask()
        tabSleepTimer?.invalidate()
        tabSleepTimer = nil
        for page in livePages.values { page.stop() }
        livePages.removeAll()
        deferredBackgroundRequests.removeAll()
        popupOpeners.removeAll()
        sleepingPages.removeAll()
        websitePermissions.removeAll()
        unsavedSitePermissionOrigins.removeAll()
        permissionSaveVersions.removeAll()
        failedSitePermissionOrigins.removeAll()
        permissionSaveError = nil
        inactiveSince.removeAll()
        closedPages.removeAll()
        pendingExternalURLs.removeAll()
        queuedExternalLinkSpaceRequests.removeAll()
        externalLinkSpaceRequest = nil
        pageIcons.removeAll()
        siteZoom.removeAll()
        errors.removeAll()
        pages.removeAll()
        history.removeAll()
        activeID = ""
        savedSplitGroups.removeAll()
        searchText = ""
        searchEdited = false
        searchExpanded = false
        tabsPresented = false
        tabsPinned = false
        panel = nil
        pageError = nil
        addressError = nil
        storageError = nil
        sessionSaveError = nil
        sessionSaveFailure = nil
        hasUnsavedSession = false
        setupError = nil
        let downloads = downloads
        // The completion keeps transfers alive until cancellation has removed
        // partial files, even when closing the window releases this model.
        if isPrivate { downloads.cancelAll { downloads.clearFinished() } }
        else { downloads.pauseAll { _ = downloads } }
    }

    func goBack() { if !browsingBlocked && !isUtilityTabSelected { livePages[activeID]?.webView.goBack() } }
    func goForward() { if !browsingBlocked && !isUtilityTabSelected { livePages[activeID]?.webView.goForward() } }
    func reloadOrStop() {
        guard !browsingBlocked, !isUtilityTabSelected else { return }
        guard let page = livePages[activeID] else { return }
        let view = page.webView
        if page.showsNavigationLoading { page.stopNavigation() }
        else if errors[activeID] == nil, view.url != nil {
            // Let WebKit refresh the existing document, including its POST request.
            page.reload()
        } else if let address = activePage?.url, let url = URL(string: address) {
            errors.removeValue(forKey: activeID); pageError = nil
            page.load(url)
        }
        refreshActiveState()
    }

    // Page zoom changes WebKit's layout, not the browser's native controls.
    static let zoomSteps: [Double] = [0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5]

    private var currentZoomHost: String? { Self.zoomHost(livePages[activeID]?.zoomURL) }
    var defaultPageZoom: Double { preferences.appearance.defaultPageZoom }
    var hasPageZoomOverride: Bool { currentZoomHost.flatMap { siteZoom[$0] } != nil }
    var resetPageZoomTitle: String {
        AerL10n.format("Reset to default zoom (%d%%)", Int((defaultPageZoom * 100).rounded()))
    }

    func zoomIn() {
        guard canZoomIn, let next = Self.zoomSteps.first(where: { $0 > pageZoom + 0.0001 }) else { return }
        setPageZoom(next)
    }

    func zoomOut() {
        guard canZoomOut, let next = Self.zoomSteps.last(where: { $0 < pageZoom - 0.0001 }) else { return }
        setPageZoom(next)
    }

    func resetZoom() {
        guard canZoomPage, let host = currentZoomHost, siteZoom[host] != nil else { return }
        siteZoom.removeValue(forKey: host)
        refreshPageZoom(forHost: host)
        send(["op": "site_zoom_set", "host": host, "factor": 1.0])
    }

    private func setPageZoom(_ factor: Double) {
        guard let host = currentZoomHost, abs(factor - pageZoom) > 0.0001 else { return }
        if factor == defaultPageZoom {
            resetZoom()
            return
        }
        siteZoom[host] = factor
        refreshPageZoom(forHost: host)
        send(["op": "site_zoom_set", "host": host, "factor": factor, "keepActualSize": factor == 1])
    }

    private func refreshPageZoom(forHost host: String? = nil) {
        // Update already loaded siblings, including panes in a split, without
        // allocating dormant tabs or reloading their documents and forms.
        for (id, page) in livePages {
            let url = page.zoomURL ?? page.effectiveURL
            guard let pageHost = Self.zoomHost(url), host == nil || host == pageHost else { continue }
            applySiteZoom(id, url: url)
        }
    }

    func applySiteZoom(_ id: String, url: URL?) {
        guard let view = livePages[id]?.webView else { return }
        let factor = Self.zoomHost(url).map { siteZoom[$0] ?? defaultPageZoom } ?? 1
        if abs(view.pageZoom - factor) > 0.0001 { view.pageZoom = factor }
        if id == activeID, abs(pageZoom - factor) > 0.0001 { pageZoom = factor }
    }

    private static func zoomHost(_ url: URL?) -> String? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let raw = url.host?.lowercased(), !raw.isEmpty else { return nil }
        if raw.contains(":") {
            let literal = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            var address = in6_addr()
            guard literal.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            return "[" + String(cString: buffer) + "]"
        }
        let host = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        return host.isEmpty ? nil : host
    }

    func clearHistory() { if !isPrivate, !isShutDown, !dataImportBusy { send(["op": "history_clear"]) } }

    var canManageWebsites: Bool { hasRestored && !browsingBlocked && !restoringStorage }
    var hasUnsavedSitePermissions: Bool { !unsavedSitePermissionOrigins.isEmpty }

    var websiteOrigins: [String] {
        Set(pages.compactMap { SiteOrigin.key(URL(string: $0.url)) } + Array(websitePermissions.keys) + preferences.adBlockExceptions).sorted()
    }

    var canChangeContentBlocking: Bool { canManageWebsites }

    func isContentBlockingEnabled(forOrigin origin: String) -> Bool {
        preferences.blockAds && !preferences.adBlockExceptions.contains(origin)
    }

    func shouldBlockContent(at url: URL?) -> Bool {
        guard let origin = SiteOrigin.key(url) else { return preferences.blockAds }
        return isContentBlockingEnabled(forOrigin: origin)
    }

    func setContentBlockingEnabled(_ enabled: Bool) {
        guard canChangeContentBlocking, preferences.blockAds != enabled else { return }
        var next = preferences
        next.blockAds = enabled
        updatePreferences(next)
    }

    func setContentBlockingEnabled(_ enabled: Bool, forOrigin origin: String) {
        guard canChangeContentBlocking, SiteOrigin.key(URL(string: origin)) == origin else { return }
        var next = preferences
        var exceptions = Set(next.adBlockExceptions)
        if enabled { exceptions.remove(origin) }
        else {
            guard exceptions.contains(origin) || exceptions.count < 256 else {
                contentBlockingFailed("Too many content blocking exceptions.")
                return
            }
            exceptions.insert(origin)
        }
        next.adBlockExceptions = exceptions.sorted()
        guard next != preferences else { return }
        updatePreferences(next)
    }

    func contentBlockingFailed(_ key: String = "Couldn't load content blocking. Try again.") {
        guard !isShutDown else { return }
        contentBlockingFailureKey = key
        let message = AerL10n.string(key)
        if contentBlockingError != message { contentBlockingError = message }
    }

    func contentBlockingPrepared() {
        guard !isShutDown else { return }
        contentBlockingFailureKey = nil
        if contentBlockingError != nil { contentBlockingError = nil }
    }

    func retryContentBlocking() {
        guard canChangeContentBlocking else { return }
        let blocker = contentBlocker
        Task { @MainActor [weak self] in
            do {
                _ = try await blocker.prepare()
                guard let self, !self.isShutDown else { return }
                self.contentBlockingPrepared()
                self.livePages.values.forEach { $0.applyContentBlocking() }
            } catch { self?.contentBlockingFailed() }
        }
    }

    private func refreshContentBlocking() {
        if !preferences.blockAds { contentBlockingPrepared() }
        livePages.values.forEach { $0.applyContentBlocking() }
        if preferences.blockAds, contentBlocker.preparedList == nil, !livePages.isEmpty { retryContentBlocking() }
    }

    func sitePermissions(forOrigin origin: String) -> SitePermissions {
        guard let key = SiteOrigin.key(URL(string: origin)), key == origin else { return SitePermissions() }
        return websitePermissions[key] ?? SitePermissions()
    }

    func setSitePermissions(_ value: SitePermissions, forOrigin origin: String) {
        guard canManageWebsites, let key = SiteOrigin.key(URL(string: origin)), key == origin else { return }
        let previous = sitePermissions(forOrigin: key)
        guard previous != value else { return }
        if value == SitePermissions() { websitePermissions.removeValue(forKey: key) }
        else { websitePermissions[key] = value }
        // A requesting frame can have a different origin from its parent page.
        // Each live document tracks those origins without retaining the model.
        for page in livePages.values {
            page.revokeMediaCapture(forOrigin: key,
                                    camera: previous.camera != value.camera && value.camera != .allow,
                                    microphone: previous.microphone != value.microphone && value.microphone != .allow)
        }
        saveSitePermissions(value, forOrigin: key)
    }

    func retrySitePermissionSaving() {
        guard canManageWebsites, !isPrivate else { return }
        for origin in unsavedSitePermissionOrigins.sorted() {
            saveSitePermissions(sitePermissions(forOrigin: origin), forOrigin: origin)
        }
    }

    private func saveSitePermissions(_ value: SitePermissions, forOrigin origin: String) {
        guard !isPrivate, !isShutDown else { return }
        permissionSaveRevision += 1
        let revision = permissionSaveRevision
        permissionSaveVersions[origin] = revision
        unsavedSitePermissionOrigins.insert(origin)
        store.submit(["op": "site_permissions_set", "origin": origin,
                      "camera": value.camera.rawValue, "microphone": value.microphone.rawValue]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.isShutDown, self.permissionSaveVersions[origin] == revision else { return }
                switch result {
                case .success:
                    self.unsavedSitePermissionOrigins.remove(origin)
                    self.failedSitePermissionOrigins.remove(origin)
                    self.permissionSaveVersions.removeValue(forKey: origin)
                case .failure:
                    // Keep the immediately applied restriction. The UI must
                    // disclose that it is not durable and offer a retry.
                    self.failedSitePermissionOrigins.insert(origin)
                }
                self.refreshPermissionSaveFeedback()
            }
        }
    }

    private func refreshPermissionSaveFeedback() {
        permissionSaveError = failedSitePermissionOrigins.isEmpty ? nil : AerL10n.string("Couldn't save website permissions. Changes apply until this window closes. Try again.")
    }

    func mediaCaptureDecision(forOrigin origin: String?, type: WKMediaCaptureType) -> WKPermissionDecision {
        guard !isShutDown, hasRestored, let origin,
              let key = SiteOrigin.key(URL(string: origin)), key == origin else { return .deny }
        let choices = sitePermissions(forOrigin: key)
        let requested: [SitePermissionChoice]
        switch type {
        case .camera: requested = [choices.camera]
        case .microphone: requested = [choices.microphone]
        case .cameraAndMicrophone: requested = [choices.camera, choices.microphone]
        @unknown default: return .deny
        }
        if requested.contains(.block) { return .deny }
        return requested.allSatisfy { $0 == .allow } ? .grant : .prompt
    }

    func websiteDataRecords() async -> [WKWebsiteDataRecord] {
        guard canManageWebsites else { return [] }
        let records = await websiteDataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        guard !isShutDown else { return [] }
        return records.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// The caller confirms the domain and its subdomains before invoking this.
    /// Records come from this model's store; regular and private stores remain
    /// separate, and history/pins/files are not part of website data removal.
    func clearWebsiteData(for record: WKWebsiteDataRecord) async {
        guard canManageWebsites, let domain = Self.websiteDataDomain(record.displayName) else { return }
        let available = await websiteDataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        guard !isShutDown, let ownedRecord = available.first(where: { Self.websiteDataDomain($0.displayName) == domain }) else { return }
        let types = ownedRecord.dataTypes.intersection(WKWebsiteDataStore.allWebsiteDataTypes())
        guard !types.isEmpty else { return }
        await websiteDataStore.removeData(ofTypes: types, for: [ownedRecord])
        // WebKit's domain-record removal can leave session cookies in a
        // nonpersistent store. Finish through its public cookie API, matching
        // complete DNS labels so similarly named sibling sites stay untouched.
        if types.contains(WKWebsiteDataTypeCookies) {
            await deleteCookies(in: domain)
        }
    }

    struct SiteDataScope {
        enum ClearTarget {
            case record(WKWebsiteDataRecord)
            case cookies(String)
            case empty
        }

        let record: WKWebsiteDataRecord?
        let cookieDomain: String?

        var clearTarget: ClearTarget {
            if let record { return .record(record) }
            if let cookieDomain { return .cookies(cookieDomain) }
            return .empty
        }
    }

    func clearWebsiteData(_ target: SiteDataScope.ClearTarget) async {
        switch target {
        case .record(let record): await clearWebsiteData(for: record)
        case .cookies(let domain): await clearWebsiteCookies(forDomain: domain)
        case .empty: break
        }
    }

    func websiteDataScope(for url: URL) async -> SiteDataScope {
        guard canManageWebsites, let host = url.host.flatMap(Self.websiteDataDomain) else {
            return SiteDataScope(record: nil, cookieDomain: nil)
        }
        let record = await websiteDataRecords().filter { record in
            guard let domain = Self.websiteDataDomain(record.displayName) else { return false }
            return Self.websiteDomain(host, isWithin: domain)
        }.max { $0.displayName.count < $1.displayName.count }
        let cookies = await websiteDataStore.httpCookieStore.allCookies()
        let domains = cookies.compactMap { Self.websiteDataDomain($0.domain) }
        if let domain = record.flatMap({ Self.websiteDataDomain($0.displayName) }),
           domains.contains(where: { Self.websiteDomain($0, isWithin: domain) }) || record?.dataTypes.contains(WKWebsiteDataTypeCookies) == true {
            return SiteDataScope(record: record, cookieDomain: domain)
        }
        let domain = domains.filter { Self.websiteDomain(host, isWithin: $0) }.max { $0.count < $1.count }
        return SiteDataScope(record: record, cookieDomain: domain)
    }

    func clearWebsiteCookies(forDomain domain: String) async {
        guard canManageWebsites, Self.websiteDataDomain(domain) == domain else { return }
        let records = await websiteDataStore.dataRecords(ofTypes: [WKWebsiteDataTypeCookies])
        guard canManageWebsites, !isShutDown else { return }
        let matching = records.filter { Self.websiteDataDomain($0.displayName) == domain }
        if !matching.isEmpty {
            await websiteDataStore.removeData(ofTypes: [WKWebsiteDataTypeCookies], for: matching)
        }
        await deleteCookies(in: domain)
    }

    private func deleteCookies(in domain: String) async {
        let cookies = await websiteDataStore.httpCookieStore.allCookies()
        for cookie in cookies {
            guard let cookieDomain = Self.websiteDataDomain(cookie.domain),
                  Self.websiteDomain(cookieDomain, isWithin: domain) else { continue }
            await websiteDataStore.httpCookieStore.deleteCookie(cookie)
        }
    }

    private static func websiteDomain(_ host: String, isWithin domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }

    private static func websiteDataDomain(_ value: String) -> String? {
        let host = value.hasPrefix(".") ? String(value.dropFirst()) : value
        guard let origin = SiteOrigin.key(protocol: "https", host: host, port: 443) else { return nil }
        return String(origin.dropFirst("https://".count))
    }

    let homeColorPreview = HomeColorPreviewState()
    private var homeColorsSaveTask: Task<Void, Never>?

    var displayedHomeColors: HomeBackgroundColors {
        homeColorPreview.colors(stored: preferences.appearance.homeColors)
    }

    /// Native dragging updates the live New Tab without queueing a SQLite
    /// write at each mouse position. Keyboard changes use the same draft.
    func previewHomeColors(_ colors: HomeBackgroundColors) {
        guard !isPrivate, !isShutDown, !needsStorageRecovery,
              colors.mode == preferences.appearance.homeColors.mode,
              colors != displayedHomeColors else { return }
        homeColorPreview.update(colors)
        homeColorsSaveTask?.cancel()
        homeColorsSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            self?.commitHomeColors()
        }
    }

    func commitHomeColors() {
        homeColorsSaveTask?.cancel()
        homeColorsSaveTask = nil
        guard let colors = homeColorPreview.draft else { return }
        var next = preferences
        if !isPrivate, colors.mode == next.appearance.homeColors.mode, colors != next.appearance.homeColors {
            next.appearance.homeColors = colors
            updatePreferences(next)
        }
        homeColorPreview.update(nil)
    }

    func updatePreferences(_ value: Preferences) {
        // A stale settings snapshot must never silently remove fill protection.
        var next = value
        if preferences.appearance.passwordOptions.requireFillConfirmation {
            next.appearance.passwordOptions.requireFillConfirmation = true
        }
        savePreferences(next)
    }

    func disableFillConfirmation() async -> Bool {
        guard !isPrivate, hasRestored, !isShutDown, preferences.appearance.passwordOptions.requireFillConfirmation,
              await passwords.confirmDisablingFillProtection(), !isShutDown, !Task.isCancelled else { return false }
        var next = preferences
        next.appearance.passwordOptions.requireFillConfirmation = false
        savePreferences(next)
        return true
    }

    private func savePreferences(_ value: Preferences) {
        guard !isShutDown else { return }
        let defaultZoomChanged = value.appearance.defaultPageZoom != defaultPageZoom
        let pageDarkeningChanged = value.appearance.darkenLightPages != preferences.appearance.darkenLightPages
        if !value.appearance.showReadingProgress && !readingProgress.isEmpty { readingProgress.removeAll() }
        let blockingChanged = value.blockAds != preferences.blockAds || value.adBlockExceptions != preferences.adBlockExceptions
        if isPrivate {
            var local = value
            // Private appearance stays recognizable across regular themes.
            // Localization is shared by the app and cannot change here either.
            local.theme = "dark"
            local.palette = preferences.palette
            local.language = preferences.language
            local.appearance.shortcutOverrides = preferences.appearance.shortcutOverrides
            preferences = local
            if defaultZoomChanged { refreshPageZoom() }
            if blockingChanged { refreshContentBlocking() }
            if pageDarkeningChanged { updateWebAppearance(effectiveDark: effectiveSiteDark) }
            return
        }
        if !hasRestored {
            if value.theme != preferences.theme { earlyPreferenceChanges.insert("theme") }
            if value.searchEngine != preferences.searchEngine { earlyPreferenceChanges.insert("searchEngine") }
            if value.motionDuration != preferences.motionDuration { earlyPreferenceChanges.insert("motionDuration") }
            if value.palette != preferences.palette { earlyPreferenceChanges.insert("palette") }
            if value.homeBackground != preferences.homeBackground { earlyPreferenceChanges.insert("homeBackground") }
            if value.language != preferences.language { earlyPreferenceChanges.insert("language") }
            if value.blockAds != preferences.blockAds { earlyPreferenceChanges.insert("blockAds") }
            if value.adBlockExceptions != preferences.adBlockExceptions { earlyPreferenceChanges.insert("adBlockExceptions") }
            if value.downloadDirectory != preferences.downloadDirectory { earlyPreferenceChanges.insert("downloadDirectory") }
            if value.askDownloadLocation != preferences.askDownloadLocation { earlyPreferenceChanges.insert("askDownloadLocation") }
            if value.confirmBeforeQuitting != preferences.confirmBeforeQuitting { earlyPreferenceChanges.insert("confirmBeforeQuitting") }
            if value.appearance != preferences.appearance { earlyPreferenceChanges.insert("appearance") }
        }
        preferencesRevision += 1
        preferences = value
        if defaultZoomChanged { refreshPageZoom() }
        if blockingChanged { refreshContentBlocking() }
        synchronizeLanguage()
        if pageDarkeningChanged { updateWebAppearance(effectiveDark: effectiveSiteDark) }
        // restore() merges early edits and submits them once the durable profile is known.
        guard hasRestored else { return }
        do {
            send(["op": "preferences_save", "preferences": try jsonValue(value)], preferencesVersion: preferencesRevision)
        } catch { reportStorageError(error) }
    }

    func importHomeImage(_ url: URL) throws {
        guard !isPrivate, !isShutDown, let directory = store.homeWallpapersDirectory else {
            throw CoreStoreError(message: "Could not import this image.")
        }
        let id = UUID()
        let destination = directory.appendingPathComponent(id.uuidString).appendingPathExtension("jpg")
        let image = try HomeImageImport.save(from: url, to: destination)
        let thumbnail = HomeImageImport.thumbnail(from: destination) ?? image
        homeWallpapers.append(HomeWallpaper(id: id, url: destination, thumbnail: thumbnail))
        try selectHomeWallpaper(id)
    }

    func selectHomeWallpaper(_ id: UUID?) throws {
        guard !isPrivate, !isShutDown, homeWallpapers.contains(where: { $0.id == id }) else {
            throw CoreStoreError(message: "Could not open this wallpaper.")
        }
        commitHomeColors()
        var next = preferences
        next.homeBackground = HomeBackground.custom.rawValue
        next.appearance.homeColors.mode = .preset
        next.appearance.homeWallpaperID = id
        updatePreferences(next)
        refreshHomeWallpaper()
    }

    func removeHomeWallpaper(_ id: UUID?) throws {
        guard !isPrivate, !isShutDown, let wallpaper = homeWallpapers.first(where: { $0.id == id }) else { return }
        let wasSelected = selectedHomeWallpaper?.url == wallpaper.url
        try FileManager.default.removeItem(at: wallpaper.url)
        homeWallpapers.removeAll { $0.id == id }
        if wasSelected {
            var next = preferences
            next.appearance.homeWallpaperID = homeWallpapers.first?.id
            if homeWallpapers.isEmpty, next.homeBackground == HomeBackground.custom.rawValue {
                next.homeBackground = HomeBackground.none.rawValue
            }
            updatePreferences(next)
        }
        refreshHomeWallpaper()
    }

    private func refreshHomeWallpaper() {
        let url = selectedHomeWallpaper?.url
        guard url != loadedHomeWallpaperURL else { return }
        loadedHomeWallpaperURL = url
        customHomeImage = url.flatMap { NSImage(contentsOf: $0) }
    }

    private func synchronizeLanguage() {
        AerL10n.language = preferences.language
        refreshPermissionSaveFeedback()
        if let contentBlockingFailureKey { contentBlockingError = AerL10n.string(contentBlockingFailureKey) }
        for index in pages.indices where pages[index].url.isEmpty && ["New Tab", "Новая вкладка"].contains(pages[index].title) {
            pages[index].title = AerL10n.string("New Tab")
        }
        pageError = errors[activeID].map(AerL10n.string)
        if addressError != nil, let addressFailure { addressError = addressFailure.errorDescription }
        if storageError != nil, let storageFailure { storageError = storageMessage(storageFailure) }
        if let sessionSaveFailure { sessionSaveError = storageMessage(sessionSaveFailure) }
        if setupError != nil, let setupFailure { setupError = storageMessage(setupFailure) }
    }

    func updateWebAppearance(effectiveDark: Bool) {
        effectiveSiteDark = effectiveDark
        for page in livePages.values {
            page.applyAppearance(effectiveDark: effectiveDark)
        }
    }

    func setPageIcon(_ id: String, image: NSImage?) {
        guard !isShutDown, let record = pages.first(where: { $0.id == id }) else { return }
        let url = livePages[id]?.effectiveURL ?? URL(string: record.url)
        // Navigation clears the old document's icon. A previously fetched
        // icon for this exact address can stay visible while it refreshes.
        pageIcons[id] = image ?? url.flatMap { siteIconCache?.image(for: $0) }
        if let image, let url { siteIconCache?.store(image, for: url) }
    }

    private func updateExtensionFocus() {
        guard let extensionHost, !isPrivate, !isShutDown else { return }
        let styleCandidate = !isUtilityTabSelected && pageError == nil ? livePages[activeID]?.webView : nil
        extensionHost.prepareStyleNavigation(styleCandidate)
        guard let page = livePages[activeID], !isUtilityTabSelected, pageError == nil,
              page.secureSiteOrigin != nil, !page.showsNavigationLoading else {
            extensionHost.updateActiveWebView(nil)
            return
        }
        extensionHost.updateActiveWebView(page.webView)
    }

    func webStateChanged(_ id: String) {
        guard let page = livePages[id],
              let index = pages.firstIndex(where: { $0.id == id }) else { return }
        let view = page.webView
        var changed = false
        if let url = page.effectiveURL, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           pages[index].url != url.absoluteString {
            // History state can change a document's path/query after its icon
            // arrives. Alias only an icon fetched by this live document; a
            // cached placeholder from provisional navigation cannot qualify.
            if page.hasCurrentDocumentIcon, let image = pageIcons[id],
               let previousURL = URL(string: pages[index].url), SiteIconLoader.sameOrigin(previousURL, url) {
                siteIconCache?.store(image, for: url)
            }
            pages[index].url = url.absoluteString
            pages[index].rememberPinnedURL()
            pages[index].scrollPosition = nil
            changed = true
        }
        if let title = view.title, !title.isEmpty {
            let normalizedTitle = String(title.unicodeScalars.prefix(512))
            if normalizedTitle != pages[index].title {
                pages[index].title = normalizedTitle
                changed = true
            }
        }
        if changed { scheduleSessionSave() }
        if id == activeID { refreshActiveState(); updateExtensionFocus() }
    }

    func navigationStarted(_ id: String) {
        guard !isShutDown else { return }
        if id == activeID { extensionHost?.updateActiveWebView(nil) }
        readingProgress.removeValue(forKey: id)
        errors.removeValue(forKey: id)
        if id == activeID { pageError = nil }
        webStateChanged(id)
    }

    func navigationFinished(_ id: String) {
        guard !isShutDown, let view = livePages[id]?.webView, let url = view.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        errors.removeValue(forKey: id)
        webStateChanged(id)
        if !isPrivate, url.absoluteString.utf8.count <= 8192 {
            let title = String((view.title ?? url.host ?? "Page").unicodeScalars.prefix(512))
            send(["op": "visit", "url": url.absoluteString, "title": title])
        }
    }

    func navigationFailed(_ id: String, message: String) {
        guard !isShutDown, pages.contains(where: { $0.id == id }) else { return }
        errors[id] = message
        if id == activeID { pageError = AerL10n.string(message); loading = false; updateExtensionFocus() }
    }

    func appendDeferredBackgroundLink(_ request: URLRequest, openerID: String) -> Bool {
        guard preferences.appearance.loadBackgroundTabsOnSelection, !browsingBlocked,
              previewIncludes(openerID), visiblePageIDs.contains(openerID),
              let url = request.url, let host = url.host, !host.isEmpty,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              request.httpMethod?.uppercased() == "GET", request.httpBody == nil, request.httpBodyStream == nil else { return false }
        let record = PageRecord(id: UUID().uuidString, title: host, url: url.absoluteString)
        let destination = newTabInsertionIndex(openerID: openerID)
        previewMembership[record.id] = previewSpaceID
        popupOpeners[record.id] = openerID
        deferredBackgroundRequests[record.id] = request
        // Do not contact the destination or touch WebKit until this tab is shown.
        if let icon = siteIconCache?.image(for: url) { pageIcons[record.id] = icon }
        pages.insert(record, at: destination)
        interactionRevision += 1
        updateTabInactivity()
        saveSession()
        return true
    }

    func openFromWebsite(configuration: WKWebViewConfiguration, request: URLRequest,
                         openerID: String? = nil, sourceOrigin: WKSecurityOrigin? = nil) -> WKWebView? {
        guard !browsingBlocked, let url = request.url,
              ["http", "https", "about", "blob"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let inheritedBlockingURL: URL?
        if let sourceOrigin {
            inheritedBlockingURL = SiteOrigin.key(protocol: sourceOrigin.protocol, host: sourceOrigin.host,
                                                   port: sourceOrigin.port).flatMap(URL.init(string:))
        } else {
            inheritedBlockingURL = openerID.flatMap { livePages[$0]?.contentBlockingContextURL }
        }
        addNewPage(openerID: openerID)
        guard let index = pages.firstIndex(where: { $0.id == activeID }) else { return nil }
        if let openerID, openerID != activeID, pages.contains(where: { $0.id == openerID }) {
            popupOpeners[activeID] = openerID
        }
        // A blob belongs to the live WebKit session and cannot be restored
        // from SQLite after relaunch. Preserve the generated document only in
        // its related native view, with a harmless blank restoration address.
        pages[index].url = url.scheme?.lowercased() == "blob" ? "about:blank" : url.absoluteString
        pages[index].title = url.host ?? "Page"
        searchText = url.absoluteString
        if isPrivate { configuration.websiteDataStore = websiteDataStore }
        let page = WebPage(id: activeID, model: self, configuration: configuration,
                           inheritedContentBlockingURL: inheritedBlockingURL)
        page.applyAppearance(effectiveDark: effectiveSiteDark)
        livePages[activeID] = page
        applySiteZoom(activeID, url: url)
        refreshActiveState()
        saveSession()
        // Returning the configured view lets WebKit carry the original request,
        // including POST bodies and the opener relationship, into the new tab.
        return page.webView
    }

    private func refreshActiveState() {
        let page = livePages[activeID]
        let view = page?.webView
        let nextSecureSiteOrigin = page?.secureSiteOrigin
        if secureSiteOrigin != nextSecureSiteOrigin { secureSiteOrigin = nextSecureSiteOrigin }
        let nextColor = page?.toolbarColor
        if pageThemeColor != nextColor { pageThemeColor = nextColor }
        let nextBackground = page?.documentBackgroundColor
        if pageBackgroundColor != nextBackground { pageBackgroundColor = nextBackground }
        let nextLoading = page?.showsNavigationLoading ?? false
        let nextProgress = page?.navigationProgress ?? 0
        let nextBack = view?.canGoBack ?? false
        let nextForward = view?.canGoForward ?? false
        if loading != nextLoading { loading = nextLoading }
        if progress != nextProgress { progress = nextProgress }
        if canGoBack != nextBack { canGoBack = nextBack }
        if canGoForward != nextForward { canGoForward = nextForward }
        let zoom = view?.pageZoom ?? 1
        if abs(pageZoom - zoom) > 0.0001 { pageZoom = zoom }
        let nextError = errors[activeID].map(AerL10n.string)
        if pageError != nextError { pageError = nextError }
    }

    /// Only a validated current main-frame document may supply coordinates.
    func pageReadingPositionChanged(_ id: String, url: URL, position: Double, extent: Double) {
        guard preferences.appearance.showReadingProgress, !isShutDown, PageScrollPosition.permits(url),
              position.isFinite, extent.isFinite, pages.contains(where: { $0.id == id && $0.url == url.absoluteString }) else { return }
        let progress = extent > 1 ? max(0, min(1, position / extent)) : 0
        if readingProgress[id] != progress { readingProgress[id] = progress }
    }

    func pageScrollChanged(_ id: String, url: URL, position: PageScrollPosition) {
        guard !isPrivate, !isShutDown, position.isValid, PageScrollPosition.permits(url),
              let page = livePages[id], page.effectiveURL == url,
              let index = pages.firstIndex(where: { $0.id == id }), pages[index].url == url.absoluteString,
              pages[index].scrollPosition != position else { return }
        pages[index].scrollPosition = position
        scheduleSessionSave()
    }

    private func scheduleSessionSave() {
        guard !isPrivate, !isShutDown, hasRestored else { return }
        hasUnsavedSession = true
        guard scrollSaveTask == nil else { return }
        sessionSaveRevision += 1
        scrollSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, !self.isShutDown else { return }
            self.scrollSaveTask = nil
            self.saveSession()
        }
    }

    /// Complete a bounded final capture before native views are stopped.
    func prepareSessionForClosing() async {
        guard !isPrivate, !isShutDown else { return }
        let retained = Array(livePages.values)
        await withTaskGroup(of: Void.self) { group in
            for page in retained { group.addTask { await page.captureScrollPosition() } }
        }
        scrollSaveTask?.cancel()
        scrollSaveTask = nil
        saveSession()
    }

    private func saveSession() {
        guard !isPrivate, !isShutDown, hasRestored else { return }
        guard sessionWriteBatchDepth == 0 else { return }
        scrollSaveTask?.cancel()
        scrollSaveTask = nil
        hasUnsavedSession = true
        if dataImportBusy { sessionWriteDeferred = true; return }
        sessionSaveRevision += 1
        let revision = sessionSaveRevision
        do {
            reconcileSpaceMembership()
            previewLastPage[previewSpaceID] = activeID
            let spaceSession = BrowserSpaceSession(activeSpaceID: previewSpaceID, spaces: previewSpaces,
                                                   membership: previewMembership, lastPage: previewLastPage,
                                                   externalLinkRules: spaceLinkRules.isEmpty ? nil : spaceLinkRules)
            let layout: Any = try splitLayout.map { try jsonValue($0.persistedState) } ?? NSNull()
            var command: [String: Any] = ["op": "save_session", "activeID": activeID,
                                          "splitLayout": layout, "splitGroups": try jsonValue(savedSplitGroups.map(\.state)),
                                          "spaces": try jsonValue(spaceSession)]
            // Degrade only when the encoded payload actually exceeds the ABI limit.
            for urlLimit in [8192, 4096, 2048, 1024, 512, 0] {
                command["pages"] = try jsonValue(pages.map {
                    $0.boundedForStorage(urlLimit: urlLimit, titleLimit: urlLimit == 0 ? 64 : 512)
                })
                if try JSONSerialization.data(withJSONObject: command).count <= CoreStore.maximumCommandBytes { break }
            }
            store.submit(command) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, !self.isShutDown, revision == self.sessionSaveRevision else { return }
                    switch result {
                    case .success:
                        self.hasUnsavedSession = false
                        self.sessionSaveFailure = nil
                        self.sessionSaveError = nil
                    case .failure(let error):
                        self.sessionSaveFailure = error
                        self.sessionSaveError = self.storageMessage(error)
                    }
                }
            }
        } catch {
            sessionSaveFailure = error
            sessionSaveError = storageMessage(error)
        }
    }

    /// Retry the current session; reading an older snapshot would discard local edits.
    func retrySessionSaving() { saveSession() }

    private func send(_ command: [String: Any], preferencesVersion: Int? = nil) {
        guard !isPrivate, !isShutDown else { return }
        // Submit synchronously to the serial queue; page mutations keep their order.
        store.submit(command) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.isShutDown else { return }
                switch result {
                case .success(let snapshot):
                    self.history = snapshot.history
                    if preferencesVersion == self.preferencesRevision {
                        self.preferences = snapshot.preferences
                        self.synchronizeLanguage()
                    }
                    self.storageError = nil
                    self.storageFailure = nil
                case .failure(let error):
                    self.reportStorageError(error)
                }
            }
        }
    }

    private func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func storageMessage(_ error: Error) -> String {
        AerL10n.string((error as? CoreStoreError)?.message ?? "Unable to access local data. Try again.")
    }

    private func reportStorageError(_ error: Error) {
        guard !isShutDown else { return }
        storageFailure = error
        storageError = storageMessage(error)
    }
}
