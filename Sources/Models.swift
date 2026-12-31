import Foundation
import Darwin

enum SitePermissionChoice: String, Codable, CaseIterable, Identifiable {
    case ask, allow, block
    var id: String { rawValue }
}

struct SitePermissions: Codable, Equatable {
    var camera: SitePermissionChoice = .ask
    var microphone: SitePermissionChoice = .ask

    init(camera: SitePermissionChoice = .ask, microphone: SitePermissionChoice = .ask) {
        self.camera = camera
        self.microphone = microphone
    }

    private enum CodingKeys: String, CodingKey { case camera, microphone }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        camera = try values.decodeIfPresent(SitePermissionChoice.self, forKey: .camera) ?? .ask
        microphone = try values.decodeIfPresent(SitePermissionChoice.self, forKey: .microphone) ?? .ask
    }
}

enum SiteOrigin {
    static func key(_ url: URL?) -> String? {
        guard let url, url.user == nil, url.password == nil,
              let scheme = url.scheme, let host = url.host,
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return key(protocol: scheme, host: host, port: url.port ?? 0)
    }

    static func routingHost(_ host: String) -> String? {
        guard let host = canonicalHost(host) else { return nil }
        return host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    /// WKSecurityOrigin uses zero for an omitted/default port. An explicit
    /// URL port zero is rejected by the URL overload before reaching here.
    static func key(`protocol` scheme: String, host: String, port: Int) -> String? {
        let scheme = scheme.lowercased()
        guard ["http", "https"].contains(scheme), (0...65535).contains(port),
              let host = canonicalHost(host) else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        return "\(scheme)://\(host)" + (port == 0 || port == defaultPort ? "" : ":\(port)")
    }

    private static func canonicalHost(_ host: String) -> String? {
        guard !host.isEmpty else { return nil }
        if host.contains(":") {
            let addressText = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            var address = in6_addr()
            guard addressText.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let printed = withUnsafePointer(to: &address) { pointer in
                buffer.withUnsafeMutableBufferPointer { output in
                    inet_ntop(AF_INET6, pointer, output.baseAddress, socklen_t(INET6_ADDRSTRLEN)) != nil
                }
            }
            guard printed else { return nil }
            return "[\(String(cString: buffer))]"
        }
        guard !host.contains(where: { "/?#@\\%[]".contains($0) || $0.isWhitespace || $0.isNewline }) else { return nil }
        var asciiHost = host
        if !host.utf8.allSatisfy({ $0 < 128 }) {
            var components = URLComponents()
            components.scheme = "https"
            components.host = host
            guard let converted = components.url?.host else { return nil }
            asciiHost = converted
        }
        guard asciiHost.utf8.count <= 253, asciiHost.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let hostname = asciiHost.hasSuffix(".") ? String(asciiHost.dropLast()) : asciiHost
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
            label.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
            }
        }) else { return nil }
        // A final DNS dot remains part of the security origin.
        return asciiHost.lowercased()
    }
}

/// Native view ownership, not an estimate of a tab's process footprint.
/// WebKit may share auxiliary processes and retains caches after a view closes.
enum TabResourceState: Equatable {
    case empty, loaded, unloaded, sleeping
}

struct PageScrollPosition: Codable, Equatable {
    var x: Double
    var y: Double
    var isValid: Bool { x.isFinite && y.isFinite && (0...100_000_000).contains(x) && (0...100_000_000).contains(y) }
    var point: CGPoint { CGPoint(x: x, y: y) }

    static func permits(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil &&
        url.user == nil && url.password == nil && !url.absoluteString.contains("\\") &&
        !url.absoluteString.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true })
    }
}

struct PageRecord: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var url: String
    var pinned: Bool
    var scrollPosition: PageScrollPosition?
    private(set) var pinnedURL: String?

    init(id: String, title: String, url: String, pinned: Bool = false, scrollPosition: PageScrollPosition? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.pinned = pinned
        self.scrollPosition = scrollPosition
    }

    private enum CodingKeys: String, CodingKey { case id, title, url, pinned, scrollPosition, pinnedURL }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        url = try values.decode(String.self, forKey: .url)
        pinned = try values.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        pinnedURL = pinned ? try values.decodeIfPresent(String.self, forKey: .pinnedURL) : nil
        scrollPosition = nil
        let position = try? values.decodeIfPresent(PageScrollPosition.self, forKey: .scrollPosition)
        scrollPosition = position.flatMap { $0.isValid && URL(string: url).map(PageScrollPosition.permits) == true ? $0 : nil }
    }

    mutating func setPinned(_ value: Bool) {
        pinned = value
        if value { rememberPinnedURL() }
        else { pinnedURL = nil }
    }

    mutating func rememberPinnedURL() {
        guard pinned, pinnedURL == nil, let address = URL(string: url), PageScrollPosition.permits(address) else { return }
        pinnedURL = address.absoluteString
    }

    func boundedForStorage(urlLimit: Int, titleLimit: Int) -> PageRecord {
        var stored = self
        stored.title = String(title.unicodeScalars.prefix(titleLimit))
        if !url.isEmpty, url != "about:blank", url.utf8.count > urlLimit {
            stored.url = URL(string: url).flatMap(SiteOrigin.key) ?? ""
            stored.scrollPosition = nil
        }
        if let pinnedURL, pinnedURL.utf8.count > urlLimit {
            stored.pinnedURL = URL(string: pinnedURL).flatMap(SiteOrigin.key)
        }
        return stored
    }

    static func blank() -> PageRecord { PageRecord(id: UUID().uuidString, title: AerL10n.string("New Tab"), url: "") }
}

struct Bookmark: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var url: String
}

struct Visit: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var url: String
    var visitedAt: Double
}

enum SearchEngine: String, CaseIterable, Identifiable {
    case google, yandex

    var id: String { rawValue }
    var displayName: String { AerL10n.string(self == .google ? "Google" : "Yandex") }
    var domain: String { self == .google ? "google.com" : "yandex.com" }

    static func normalized(_ value: String) -> SearchEngine {
        SearchEngine(rawValue: value) ?? .google
    }
}

enum TabLayout: String, Codable, CaseIterable, Identifiable {
    case top, left, right, icons
    var id: String { rawValue }
    var isVertical: Bool { self != .top }
    var hasResizableSidebar: Bool { self == .left || self == .right }
    var sidebarWidth: CGFloat { self == .icons ? 54 : 188 }
}

enum SidebarMaterial: String, Codable, CaseIterable {
    case standard, frosted, liquid

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .frosted: return "Frosted"
        case .liquid: return "Liquid Glass"
        }
    }
}

struct SidebarStyle: Codable, Equatable {
    var material: SidebarMaterial = .standard
    var intensity = 60
    var autoHide = false
    var revealDelay = 150
    var hideDelay = 350

    var isValid: Bool {
        (0...100).contains(intensity) && (0...1000).contains(revealDelay) && (0...2000).contains(hideDelay)
    }
}

enum TabSidebarWidth {
    static let minimum = 156
    static let maximum = 320

    static func maximum(in windowWidth: CGFloat) -> CGFloat {
        min(CGFloat(maximum), max(CGFloat(minimum), floor(windowWidth - 400)))
    }
}

struct TabBehavior: Codable, Equatable {
    enum Position: String, Codable, CaseIterable {
        case end, afterCurrent, beginning
    }

    enum CloseSelection: String, Codable, CaseIterable {
        case adjacent, recent
    }

    var newTabPosition: Position = .end
    var closeSelection: CloseSelection = .adjacent
    var newTabAfterLast = false
}

enum TabSleepInterval: String, Codable, CaseIterable {
    case fiveMinutes, fifteenMinutes, thirtyMinutes, oneHour, twoHours, never

    var seconds: TimeInterval? {
        switch self {
        case .fiveMinutes: return 300
        case .fifteenMinutes: return 900
        case .thirtyMinutes: return 1800
        case .oneHour: return 3600
        case .twoHours: return 7200
        case .never: return nil
        }
    }
}

enum TabAutoCloseInterval: String, Codable, CaseIterable {
    case never, twelveHours, oneDay, oneWeek, oneMonth

    var seconds: TimeInterval? {
        switch self {
        case .never: return nil
        case .twelveHours: return 12 * 3600
        case .oneDay: return 24 * 3600
        case .oneWeek: return 7 * 24 * 3600
        case .oneMonth: return 30 * 24 * 3600
        }
    }

    var titleKey: String {
        switch self {
        case .never: return "Never"
        case .twelveHours: return "After 12 hours"
        case .oneDay: return "After 1 day"
        case .oneWeek: return "After 1 week"
        case .oneMonth: return "After 30 days"
        }
    }
}

enum TabDensity: String, Codable, CaseIterable {
    case standard, compact
    var rowHeight: CGFloat { self == .compact ? 26 : 32 }
    var stripHeight: CGFloat { rowHeight + 6 }
}

enum DownloadButtonVisibility: String, Codable, CaseIterable {
    case always, whileDownloading
}

enum DownloadsPresentation: String, Codable {
    case panel, tab
}

struct HomeBackgroundColors: Codable, Equatable {
    enum Mode: String, Codable { case preset, solid, gradient }
    enum Direction: String, Codable, CaseIterable { case diagonal, horizontal, vertical }

    var mode: Mode = .preset
    var solid: UInt32 = 0xDCE6EF
    var start: UInt32 = 0xDCE6EF
    var end: UInt32 = 0xC8DCCE
    var direction: Direction = .diagonal
    var brightness = 0
    var saturation = 0
    var contrast = 0

    static let adjustmentRange = -100...100
    var hasValidColors: Bool { [solid, start, end].allSatisfy { $0 <= 0xFFFFFF } }
    var hasAdjustments: Bool { brightness != 0 || saturation != 0 || contrast != 0 }

    private enum CodingKeys: String, CodingKey { case mode, solid, start, end, direction, brightness, saturation, contrast }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decode(Mode.self, forKey: .mode)
        solid = try values.decode(UInt32.self, forKey: .solid)
        start = try values.decode(UInt32.self, forKey: .start)
        end = try values.decode(UInt32.self, forKey: .end)
        direction = try values.decode(Direction.self, forKey: .direction)
        func offset(_ key: CodingKeys) throws -> Int {
            let value = try values.decodeIfPresent(Int.self, forKey: key) ?? 0
            guard Self.adjustmentRange.contains(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Color adjustment must be between -100 and 100.")
            }
            return value
        }
        brightness = try offset(.brightness)
        saturation = try offset(.saturation)
        contrast = try offset(.contrast)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(mode, forKey: .mode)
        try values.encode(solid, forKey: .solid)
        try values.encode(start, forKey: .start)
        try values.encode(end, forKey: .end)
        try values.encode(direction, forKey: .direction)
        if brightness != 0 { try values.encode(brightness, forKey: .brightness) }
        if saturation != 0 { try values.encode(saturation, forKey: .saturation) }
        if contrast != 0 { try values.encode(contrast, forKey: .contrast) }
    }

    mutating func resetAdjustments() {
        brightness = 0
        saturation = 0
        contrast = 0
    }
}

struct PasswordOptions: Codable, Equatable {
    var offerSaving = true
    var offerFilling = true
    var saveExceptions: [String] = []
    var requireFillConfirmation = false
}

extension PasswordOptions {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        offerSaving = try values.decode(Bool.self, forKey: .offerSaving)
        offerFilling = try values.decode(Bool.self, forKey: .offerFilling)
        saveExceptions = try values.decode([String].self, forKey: .saveExceptions)
        requireFillConfirmation = try values.decodeIfPresent(Bool.self, forKey: .requireFillConfirmation) ?? false
    }
}

enum HomeChromeItem: String, Codable, CaseIterable, Identifiable {
    case tabs, back, forward, reload, spaces, bookmarks, downloads, newTab, menu, bookmarksBar

    var id: String { rawValue }

    static func available(hasCustomSpaces: Bool) -> [Self] {
        allCases.filter { $0 != .spaces || hasCustomSpaces }
    }

    var titleKey: String {
        switch self {
        case .tabs: return "Show the tab strip"
        case .back: return "Back"
        case .forward: return "Forward"
        case .reload: return "Reload"
        case .spaces: return "Spaces"
        case .bookmarks: return "Bookmarks button"
        case .downloads: return "Downloads button"
        case .newTab: return "New tab button"
        case .menu: return "Browser menu"
        case .bookmarksBar: return "Bookmarks bar"
        }
    }
}

struct AppBrand: Equatable {
    enum Bird: String, CaseIterable {
        case bird, swallow, dive
        var title: String {
            switch self {
            case .bird: return "Bird"
            case .swallow: return "Swallow"
            case .dive: return "Dive"
            }
        }
    }

    enum Palette: String, CaseIterable {
        case pearl, polar, sunset, silver
        var title: String {
            switch self {
            case .pearl: return "Pearl"
            case .polar: return "Polar night"
            case .sunset: return "Sunset"
            case .silver: return "Silver"
            }
        }
    }

    static let key = "appearance.appIcon"
    static let wallpaperKey = "appearance.wallpaperBird"
    static let wallpaperRightKey = "appearance.wallpaperBirdOnRight"

    func isOnRight(_ preference: Bool?) -> Bool {
        preference ?? (bird != .bird)
    }

    // An empty selection keeps following the app icon until a wallpaper is customized.
    static func wallpaper(_ selection: String, icon: String) -> Self {
        resolve(selection.isEmpty ? icon : selection)
    }

    var bird: Bird = .bird
    var palette: Palette = .pearl
    var name: String { "\(bird.rawValue)-\(palette.rawValue)" }

    static func resolve(_ name: String?) -> Self {
        guard let parts = name?.split(separator: "-", omittingEmptySubsequences: false),
              parts.count == 2, let bird = Bird(rawValue: String(parts[0])),
              let palette = Palette(rawValue: String(parts[1])) else { return Self() }
        return Self(bird: bird, palette: palette)
    }
}

struct WallpaperArtwork: Codable, Equatable {
    // Empty follows the app icon. A nil side follows the silhouette.
    var selection: String
    var onRight: Bool?

    static var shared: Self {
        let defaults = UserDefaults.standard
        let name = defaults.string(forKey: AppBrand.wallpaperKey) ?? ""
        return Self(selection: name.isEmpty ? "" : AppBrand.resolve(name).name,
                    onRight: defaults.object(forKey: AppBrand.wallpaperRightKey) as? Bool)
    }
}

struct SpaceWallpaper: Codable, Equatable {
    var artwork: WallpaperArtwork? = nil
    var background: String
    var colors: HomeBackgroundColors
    var wallpaperID: UUID?
}

struct BrowserAppearance: Codable, Equatable {
    var tabLayout: TabLayout = .top
    var iconsOnRight = false
    var tabsOnRight: Bool { tabLayout == .right || (tabLayout == .icons && iconsOnRight) }
    // Keep the saved top-tab preference while a sidebar occupies one corner.
    var fixedBirdOnRight: Bool? {
        tabLayout.isVertical && isControlVisible(.tabs) ? !tabsOnRight : nil
    }
    var tabSidebarWidth: Int?
    // Retain the legacy placement flags for round trips with older profiles.
    var moveToolbarButtonsWithTabs = false
    var docksToolbarButtons: Bool { tabLayout.hasResizableSidebar }
    var moveAddressBarWithTabs = false
    var docksAddressBar: Bool { tabLayout.hasResizableSidebar }
    var moveMusicIslandWithTabs = false
    var docksMusicIsland: Bool { tabLayout.hasResizableSidebar }
    var fullHeightPage = true
    var usesFullHeightPage: Bool { docksToolbarButtons && docksAddressBar }
    var fillWindow = false
    // Keep decoding the old margin preference for profiles shared with older builds.
    var fillsWindow: Bool { tabLayout.hasResizableSidebar }

    private var sidebarStyle: SidebarStyle?
    var sidebar: SidebarStyle {
        get { sidebarStyle ?? SidebarStyle() }
        set { sidebarStyle = newValue == SidebarStyle() ? nil : newValue }
    }
    var floatsSidebar: Bool { tabLayout.hasResizableSidebar && sidebar.autoHide }

    private struct SidebarPreset: Codable, Equatable {
        var tabSidebarWidth: Int? = 240
        var moveToolbarButtonsWithTabs = true
        var moveAddressBarWithTabs = true
        var moveMusicIslandWithTabs = true
        var fullHeightPage = true
        var fillWindow = false
        var sidebarStyle: SidebarStyle?
    }

    private var leftSidebar: SidebarPreset?
    private var rightSidebar: SidebarPreset?

    // The active sidebar lives in the original fields, including profiles saved before presets.
    mutating func selectTabLayout(_ layout: TabLayout) {
        // Choosing a position explicitly restores the strip hidden in Browser controls.
        hiddenHomeItems.removeAll { $0 == .tabs }
        guard layout != tabLayout else { return }
        if tabLayout.hasResizableSidebar {
            let current = SidebarPreset(tabSidebarWidth: tabSidebarWidth,
                                        moveToolbarButtonsWithTabs: moveToolbarButtonsWithTabs,
                                        moveAddressBarWithTabs: moveAddressBarWithTabs,
                                        moveMusicIslandWithTabs: moveMusicIslandWithTabs,
                                        fullHeightPage: fullHeightPage, fillWindow: fillWindow,
                                        sidebarStyle: sidebarStyle)
            if tabLayout == .left { leftSidebar = current } else { rightSidebar = current }
        }
        tabLayout = layout
        guard layout.hasResizableSidebar else { return }
        let preset = (layout == .left ? leftSidebar : rightSidebar) ?? SidebarPreset()
        if layout == .left { leftSidebar = nil } else { rightSidebar = nil }
        tabSidebarWidth = preset.tabSidebarWidth
        moveToolbarButtonsWithTabs = preset.moveToolbarButtonsWithTabs
        moveAddressBarWithTabs = preset.moveAddressBarWithTabs
        moveMusicIslandWithTabs = preset.moveMusicIslandWithTabs
        fullHeightPage = preset.fullHeightPage
        fillWindow = preset.fillWindow
        sidebarStyle = preset.sidebarStyle
    }

    var navigationOnLeft = true
    var showSiteIcons = true
    var showReadingProgress = false
    var tabPressEffect = false
    var interfaceAnimations = true
    var showBookmarksBar = false
    var savePower = false
    var alwaysShowTabs = false
    var darkenLightPages = false
    var showHomeLogo = true
    var showHomeSettingsButton = true
    var settingsGlass = true
    var frostedGlass = false
    var adaptiveGlass = false
    var glassStrength = 100
    var wallpaperTransparency: Int?
    var settingsBackground: UInt32? = nil
    var animateSearchField = true
    var showSiteInformationInAddress = false
    var alwaysShowAddressBar = false
    var loadBackgroundTabsOnSelection = false
    var askExternalLinkSpace = false
    var tabBehavior = TabBehavior()
    var defaultPageZoom = 1.0
    var tabSleepInterval: TabSleepInterval = .fifteenMinutes
    var dimSleepingTabs = false
    var tabAutoCloseInterval: TabAutoCloseInterval = .never
    var tabSleepExceptions: [String] = []
    var downloadButtonVisibility: DownloadButtonVisibility = .always
    var downloadsPresentation: DownloadsPresentation = .panel
    var homeColors = HomeBackgroundColors()
    var winterWallpaper: String?
    var brandWallpaper: String?
    var homeWallpaperID: UUID?
    var spaceWallpapers: [String: SpaceWallpaper] = [:]
    var homePhotoSidebarLiquidGlass = false
    var passwordOptions = PasswordOptions()
    var tabDensity: TabDensity = .standard
    var showTabNumbers = false
    var showActiveTabDomain = false
    var showPinnedUnreadCount = false
    var showSpaceButtons = false
    var hiddenHomeItems: [HomeChromeItem] = []

    func isControlVisible(_ item: HomeChromeItem) -> Bool {
        !hiddenHomeItems.contains(item) && (item != .bookmarksBar || showBookmarksBar)
    }

    var shortcutOverrides: [String: String]?

    enum CodingKeys: String, CodingKey {
        case tabLayout, iconsOnRight, tabSidebarWidth, moveToolbarButtonsWithTabs, moveAddressBarWithTabs
        case moveMusicIslandWithTabs, fullHeightPage, fillWindow, leftSidebar, rightSidebar, sidebarStyle
        case navigationOnLeft, showSiteIcons, showReadingProgress, tabPressEffect, showBookmarksBar
        case interfaceAnimations, savePower, alwaysShowTabs, darkenLightPages
        case showHomeLogo, showHomeSettingsButton, settingsGlass, animateSearchField, tabBehavior
        case showSiteInformationInAddress, alwaysShowAddressBar, loadBackgroundTabsOnSelection, askExternalLinkSpace
        case frostedGlass, adaptiveGlass, glassStrength, wallpaperTransparency, settingsBackground
        case defaultPageZoom
        case tabSleepInterval, tabSleepExceptions, dimSleepingTabs, tabAutoCloseInterval
        case downloadButtonVisibility, tabDensity, showTabNumbers, hiddenHomeItems, shortcutOverrides
        case showActiveTabDomain, showPinnedUnreadCount, showSpaceButtons, downloadsPresentation, homeColors, winterWallpaper, brandWallpaper, homeWallpaperID, homePhotoSidebarLiquidGlass, spaceWallpapers
        case passwordOptions
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tabLayout = try values.decode(TabLayout.self, forKey: .tabLayout)
        iconsOnRight = try values.decodeIfPresent(Bool.self, forKey: .iconsOnRight) ?? false
        tabSidebarWidth = try values.decodeIfPresent(Int.self, forKey: .tabSidebarWidth)
        leftSidebar = try values.decodeIfPresent(SidebarPreset.self, forKey: .leftSidebar)
        rightSidebar = try values.decodeIfPresent(SidebarPreset.self, forKey: .rightSidebar)
        sidebarStyle = try values.decodeIfPresent(SidebarStyle.self, forKey: .sidebarStyle)
        for style in [sidebarStyle, leftSidebar?.sidebarStyle, rightSidebar?.sidebarStyle].compactMap({ $0 }) {
            guard style.isValid else {
                throw DecodingError.dataCorruptedError(forKey: .sidebarStyle, in: values, debugDescription: "Invalid sidebar intensity or delay.")
            }
        }
        let widths: [(CodingKeys, Int?)] = [(.tabSidebarWidth, tabSidebarWidth),
                                            (.leftSidebar, leftSidebar?.tabSidebarWidth),
                                            (.rightSidebar, rightSidebar?.tabSidebarWidth)]
        for (key, width) in widths {
            if let width, !(TabSidebarWidth.minimum...TabSidebarWidth.maximum).contains(width) {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Invalid sidebar width.")
            }
        }
        moveToolbarButtonsWithTabs = try values.decodeIfPresent(Bool.self, forKey: .moveToolbarButtonsWithTabs) ?? false
        moveAddressBarWithTabs = try values.decodeIfPresent(Bool.self, forKey: .moveAddressBarWithTabs) ?? false
        moveMusicIslandWithTabs = try values.decodeIfPresent(Bool.self, forKey: .moveMusicIslandWithTabs) ?? false
        fullHeightPage = try values.decodeIfPresent(Bool.self, forKey: .fullHeightPage) ?? true
        fillWindow = try values.decodeIfPresent(Bool.self, forKey: .fillWindow) ?? false
        navigationOnLeft = try values.decode(Bool.self, forKey: .navigationOnLeft)
        showSiteIcons = try values.decode(Bool.self, forKey: .showSiteIcons)
        showReadingProgress = try values.decode(Bool.self, forKey: .showReadingProgress)
        tabPressEffect = try values.decode(Bool.self, forKey: .tabPressEffect)
        interfaceAnimations = try values.decodeIfPresent(Bool.self, forKey: .interfaceAnimations) ?? true
        showBookmarksBar = try values.decodeIfPresent(Bool.self, forKey: .showBookmarksBar) ?? false
        savePower = try values.decode(Bool.self, forKey: .savePower)
        alwaysShowTabs = try values.decode(Bool.self, forKey: .alwaysShowTabs)
        darkenLightPages = try values.decodeIfPresent(Bool.self, forKey: .darkenLightPages) ?? false
        showHomeLogo = try values.decodeIfPresent(Bool.self, forKey: .showHomeLogo) ?? true
        showHomeSettingsButton = try values.decodeIfPresent(Bool.self, forKey: .showHomeSettingsButton) ?? true
        settingsGlass = try values.decodeIfPresent(Bool.self, forKey: .settingsGlass) ?? true
        frostedGlass = try values.decodeIfPresent(Bool.self, forKey: .frostedGlass) ?? false
        adaptiveGlass = try values.decodeIfPresent(Bool.self, forKey: .adaptiveGlass) ?? false
        glassStrength = try values.decodeIfPresent(Int.self, forKey: .glassStrength) ?? 100
        guard (0...100).contains(glassStrength) else {
            throw DecodingError.dataCorruptedError(forKey: .glassStrength, in: values, debugDescription: "Glass strength must be between 0 and 100.")
        }
        wallpaperTransparency = try values.decodeIfPresent(Int.self, forKey: .wallpaperTransparency)
        if let wallpaperTransparency, !(0...100).contains(wallpaperTransparency) {
            throw DecodingError.dataCorruptedError(forKey: .wallpaperTransparency, in: values, debugDescription: "Wallpaper transparency must be between 0 and 100.")
        }
        settingsBackground = try values.decodeIfPresent(UInt32.self, forKey: .settingsBackground)
        if let settingsBackground, settingsBackground > 0xFFFFFF {
            throw DecodingError.dataCorruptedError(forKey: .settingsBackground, in: values, debugDescription: "Expected a 24-bit RGB color.")
        }
        animateSearchField = try values.decodeIfPresent(Bool.self, forKey: .animateSearchField) ?? true
        showSiteInformationInAddress = try values.decodeIfPresent(Bool.self, forKey: .showSiteInformationInAddress) ?? false
        alwaysShowAddressBar = try values.decodeIfPresent(Bool.self, forKey: .alwaysShowAddressBar) ?? false
        loadBackgroundTabsOnSelection = try values.decodeIfPresent(Bool.self, forKey: .loadBackgroundTabsOnSelection) ?? false
        askExternalLinkSpace = try values.decodeIfPresent(Bool.self, forKey: .askExternalLinkSpace) ?? false
        tabBehavior = try values.decodeIfPresent(TabBehavior.self, forKey: .tabBehavior) ?? TabBehavior()
        defaultPageZoom = try values.decodeIfPresent(Double.self, forKey: .defaultPageZoom) ?? 1
        tabSleepInterval = try values.decodeIfPresent(TabSleepInterval.self, forKey: .tabSleepInterval) ?? .fifteenMinutes
        dimSleepingTabs = try values.decodeIfPresent(Bool.self, forKey: .dimSleepingTabs) ?? false
        tabAutoCloseInterval = try values.decodeIfPresent(TabAutoCloseInterval.self, forKey: .tabAutoCloseInterval) ?? .never
        tabSleepExceptions = try values.decodeIfPresent([String].self, forKey: .tabSleepExceptions) ?? []
        downloadButtonVisibility = try values.decodeIfPresent(DownloadButtonVisibility.self, forKey: .downloadButtonVisibility) ?? .always
        downloadsPresentation = try values.decodeIfPresent(DownloadsPresentation.self, forKey: .downloadsPresentation) ?? .panel
        homeColors = try values.decodeIfPresent(HomeBackgroundColors.self, forKey: .homeColors) ?? HomeBackgroundColors()
        guard homeColors.hasValidColors else {
            throw DecodingError.dataCorruptedError(forKey: .homeColors, in: values, debugDescription: "Expected 24-bit RGB colors.")
        }
        brandWallpaper = try values.decodeIfPresent(String.self, forKey: .brandWallpaper)
        winterWallpaper = try values.decodeIfPresent(String.self, forKey: .winterWallpaper)
        homeWallpaperID = try values.decodeIfPresent(UUID.self, forKey: .homeWallpaperID)
        spaceWallpapers = try values.decodeIfPresent([String: SpaceWallpaper].self, forKey: .spaceWallpapers) ?? [:]
        guard spaceWallpapers.values.allSatisfy({ $0.colors.hasValidColors }) else {
            throw DecodingError.dataCorruptedError(forKey: .spaceWallpapers, in: values, debugDescription: "Expected 24-bit RGB colors.")
        }
        homePhotoSidebarLiquidGlass = try values.decodeIfPresent(Bool.self, forKey: .homePhotoSidebarLiquidGlass) ?? false
        passwordOptions = try values.decodeIfPresent(PasswordOptions.self, forKey: .passwordOptions) ?? PasswordOptions()
        tabDensity = try values.decodeIfPresent(TabDensity.self, forKey: .tabDensity) ?? .standard
        showTabNumbers = try values.decodeIfPresent(Bool.self, forKey: .showTabNumbers) ?? false
        showActiveTabDomain = try values.decodeIfPresent(Bool.self, forKey: .showActiveTabDomain) ?? false
        showPinnedUnreadCount = try values.decodeIfPresent(Bool.self, forKey: .showPinnedUnreadCount) ?? false
        showSpaceButtons = try values.decodeIfPresent(Bool.self, forKey: .showSpaceButtons) ?? false
        hiddenHomeItems = try values.decodeIfPresent([HomeChromeItem].self, forKey: .hiddenHomeItems) ?? []
        shortcutOverrides = try values.decodeIfPresent([String: String].self, forKey: .shortcutOverrides)
        guard (0.25...5).contains(defaultPageZoom) else {
            throw DecodingError.dataCorruptedError(forKey: .defaultPageZoom, in: values, debugDescription: "Zoom must be between 25% and 500%.")
        }
    }
}

struct Preferences: Codable, Equatable {
    var theme: String = "system"
    var searchEngine: String = "google"
    var motionDuration: Double = 0.24
    var palette: String = "sage"
    var homeBackground: String = "none"
    var language: String = "en"
    var blockAds: Bool = true
    var adBlockExceptions: [String] = []
    var downloadDirectory: String = ""
    var askDownloadLocation: Bool = true
    var confirmBeforeQuitting: Bool = false
    var appearance = BrowserAppearance()

    // Keep existing photos and custom colors opaque until the first explicit adjustment.
    var wallpaperTransparency: Int {
        get {
            if let value = appearance.wallpaperTransparency { return value }
            return homeBackground == "custom" || appearance.homeColors.mode != .preset ? 0 : 100
        }
        set { appearance.wallpaperTransparency = newValue }
    }

    init(theme: String = "system", searchEngine: String = "google", motionDuration: Double = 0.24, palette: String = "sage", language: String = "en", blockAds: Bool = true, adBlockExceptions: [String] = []) {
        self.theme = theme
        self.searchEngine = SearchEngine.normalized(searchEngine).rawValue
        self.motionDuration = motionDuration
        self.palette = palette
        self.language = language == "ru" ? "ru" : "en"
        self.blockAds = blockAds
        self.adBlockExceptions = adBlockExceptions
    }

    private enum CodingKeys: String, CodingKey { case theme, searchEngine, motionDuration, palette, homeBackground, language, blockAds, adBlockExceptions, downloadDirectory, askDownloadLocation, confirmBeforeQuitting, appearance }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        theme = try values.decode(String.self, forKey: .theme)
        searchEngine = SearchEngine.normalized(try values.decode(String.self, forKey: .searchEngine)).rawValue
        motionDuration = try values.decode(Double.self, forKey: .motionDuration)
        palette = try values.decodeIfPresent(String.self, forKey: .palette) ?? "sage"
        homeBackground = try values.decodeIfPresent(String.self, forKey: .homeBackground) ?? "none"
        language = try values.decodeIfPresent(String.self, forKey: .language) ?? "en"
        blockAds = values.contains(.blockAds) ? try values.decode(Bool.self, forKey: .blockAds) : true
        adBlockExceptions = values.contains(.adBlockExceptions) ? try values.decode([String].self, forKey: .adBlockExceptions) : []
        downloadDirectory = try values.decodeIfPresent(String.self, forKey: .downloadDirectory) ?? ""
        askDownloadLocation = try values.decodeIfPresent(Bool.self, forKey: .askDownloadLocation) ?? true
        confirmBeforeQuitting = try values.decodeIfPresent(Bool.self, forKey: .confirmBeforeQuitting) ?? false
        appearance = try values.decodeIfPresent(BrowserAppearance.self, forKey: .appearance) ?? BrowserAppearance()
        guard ["en", "ru"].contains(language) else {
            throw DecodingError.dataCorruptedError(forKey: .language, in: values, debugDescription: "Language must be en or ru")
        }
        guard adBlockExceptions.count <= 256,
              adBlockExceptions == Array(Set(adBlockExceptions)).sorted(),
              adBlockExceptions.allSatisfy({ origin in
                  guard origin.utf8.count <= 512, origin.utf8.allSatisfy({ $0 < 128 }),
                        let components = URLComponents(string: origin),
                        components.path.isEmpty, components.query == nil, components.fragment == nil,
                        let url = components.url else { return false }
                  return SiteOrigin.key(url) == origin
              }) else {
            throw DecodingError.dataCorruptedError(forKey: .adBlockExceptions, in: values, debugDescription: "Ad blocker exceptions must contain up to 256 canonical, sorted, unique HTTP or HTTPS origins")
        }
    }
}

/// Flat postorder encoding avoids recursively decoding an untrusted tree.
struct SplitLayoutState: Codable, Equatable {
    var nodes: [SplitLayoutNodeState]
}

struct SplitGroupState: Codable, Equatable {
    var id: String
    var activeID: String
    var layout: SplitLayoutState
}

struct SplitLayoutNodeState: Codable, Equatable {
    var kind: String
    var pageID: String? = nil
    var id: String? = nil
    var axis: String? = nil
    var fraction: Double? = nil
    var first: Int? = nil
    var second: Int? = nil
}

struct BrowserSpace: Codable, Identifiable, Equatable {
    static let monochrome = 6
    static let black = 7
    static let colorRange = 0...black

    let id: String
    var name: String
    var symbol: String
    var color: Int
}

struct BrowserSpaceSession: Codable, Equatable {
    var activeSpaceID: String
    var spaces: [BrowserSpace]
    var membership: [String: String]
    var lastPage: [String: String]
    var externalLinkRules: [String: String]? = nil
}

struct Snapshot: Codable {
    var pages: [PageRecord]
    var activeID: String?
    var bookmarks: [Bookmark]
    var homeSites: [Bookmark] = []
    var history: [Visit]
    var preferences: Preferences
    var setupCompleted: Bool?
    var siteZoom: [String: Double] = [:]
    var sitePermissions: [String: SitePermissions] = [:]
    var splitLayout: SplitLayoutState? = nil
    var splitGroups: [SplitGroupState] = []
    var spaces: BrowserSpaceSession? = nil
    var downloads: [DownloadHistoryRecord] = []
    var downloadHistoryDamaged: Bool = false

    private enum CodingKeys: String, CodingKey {
        case pages, activeID, bookmarks, homeSites, history, preferences, setupCompleted, siteZoom, sitePermissions, splitLayout, splitGroups, spaces, downloads, downloadHistoryDamaged
    }
}

extension Snapshot {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pages = try values.decode([PageRecord].self, forKey: .pages)
        activeID = try values.decodeIfPresent(String.self, forKey: .activeID)
        bookmarks = try values.decode([Bookmark].self, forKey: .bookmarks)
        homeSites = try values.decodeIfPresent([Bookmark].self, forKey: .homeSites) ?? []
        history = try values.decode([Visit].self, forKey: .history)
        preferences = try values.decode(Preferences.self, forKey: .preferences)
        setupCompleted = try values.decodeIfPresent(Bool.self, forKey: .setupCompleted)
        siteZoom = try values.decodeIfPresent([String: Double].self, forKey: .siteZoom) ?? [:]
        sitePermissions = try values.decodeIfPresent([String: SitePermissions].self, forKey: .sitePermissions) ?? [:]
        splitLayout = try values.decodeIfPresent(SplitLayoutState.self, forKey: .splitLayout)
        splitGroups = try values.decodeIfPresent([SplitGroupState].self, forKey: .splitGroups) ?? []
        spaces = try values.decodeIfPresent(BrowserSpaceSession.self, forKey: .spaces)
        downloads = try values.decodeIfPresent([DownloadHistoryRecord].self, forKey: .downloads) ?? []
        downloadHistoryDamaged = try values.decodeIfPresent(Bool.self, forKey: .downloadHistoryDamaged) ?? false
    }
}

enum BrowserPanel: String, Identifiable {
    case history, settings, downloads, createSpace
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
    case savedTabSets
    #endif
    var id: String { rawValue }
}

extension String {
    var displayHost: String { URL(string: self)?.host ?? self }
}
