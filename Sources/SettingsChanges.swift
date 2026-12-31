import Foundation

extension SettingsSearchIndex {
    static func modified(for query: String, preferences: Preferences, isPrivate: Bool,
                         hasCustomSpaces: Bool = false, defaults: UserDefaults? = .standard) -> [SettingsSearchEntry] {
        guard !isPrivate else { return [] }
        let terms = words(query)
        guard !terms.isEmpty || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        let overrides = preferences.appearance.shortcutOverrides
        let ids = changedSettingIDs(preferences, defaults: defaults)
        let entries = settingEntries(hasCustomSpaces: hasCustomSpaces, shortcutOverrides: overrides, tabLayout: preferences.appearance.tabLayout)
        let changes = entries.filter { entry in
            if let keys = entry.shortcutKeys, let action = entry.anchor {
                return keys != AerKeyboardShortcuts.displayKeys(for: action, overrides: nil)
            }
            return ids.contains(entry.id)
        }

        // Two controls also appear in their own sections. Keep the most relevant
        // destination for a query and the new-tab control in the unfiltered list.
        let aliases = ["new-tab-download-button": "home-downloads", "spaces-on-new-tabs": "home-spaces"]
        if terms.isEmpty { return changes.filter { aliases[$0.id] == nil } }
        var seen = Set<String>()
        return ranked(changes, for: terms).filter { seen.insert(aliases[$0.id] ?? $0.id).inserted }
    }

    private static func changedSettingIDs(_ preferences: Preferences, defaults: UserDefaults?) -> Set<String> {
        let baseline = BrowserModel.preferencesWithFirstRunHomeControls(Preferences())
        var ids = Set<String>()
        func compare<T: Equatable>(_ id: String, _ key: KeyPath<Preferences, T>) {
            if preferences[keyPath: key] != baseline[keyPath: key] { ids.insert(id) }
        }

        compare("language", \.language)
        compare("confirm-quit", \.confirmBeforeQuitting)
        compare("download-directory", \.downloadDirectory)
        compare("ask-download-location", \.askDownloadLocation)
        compare("downloads-presentation", \.appearance.downloadsPresentation)
        compare("download-button-visibility", \.appearance.downloadButtonVisibility)
        compare("password-saving", \.appearance.passwordOptions.offerSaving)
        compare("password-filling", \.appearance.passwordOptions.offerFilling)
        compare("password-confirmation", \.appearance.passwordOptions.requireFillConfirmation)
        compare("content-blocking", \.blockAds)

        if AppBrand.resolve(defaults?.string(forKey: AppBrand.key)) != AppBrand() { ids.insert("app-icon") }
        compare("theme", \.theme)
        compare("glass-style", \.appearance.frostedGlass)
        compare("adaptive-glass", \.appearance.adaptiveGlass)
        compare("glass-strength", \.appearance.glassStrength)
        compare("wallpaper-transparency", \.appearance.wallpaperTransparency)
        compare("settings-glass", \.appearance.settingsGlass)
        compare("home-photo-sidebar-style", \.appearance.homePhotoSidebarLiquidGlass)
        compare("darken-light-pages", \.appearance.darkenLightPages)
        compare("default-page-zoom", \.appearance.defaultPageZoom)
        compare("interface-animations", \.appearance.interfaceAnimations)
        compare("save-power", \.appearance.savePower)

        // Count the active background once, ignoring stored images and inactive color drafts.
        let background = HomeBackground.selected(in: preferences)
        let customBird = !(defaults?.string(forKey: AppBrand.wallpaperKey) ?? "").isEmpty
        let customSide = defaults?.object(forKey: AppBrand.wallpaperRightKey) != nil
        if background != HomeBackground.selected(in: baseline) || (background.isBrand && (customBird || customSide)) {
            switch background {
            case .solid, .gradient: ids.insert("home-colors")
            case .custom: ids.insert("home-wallpapers")
            default: ids.insert("home-background")
            }
        }

        compare("new-tab-position", \.appearance.tabBehavior.newTabPosition)
        compare("load-background-tabs-on-selection", \.appearance.loadBackgroundTabsOnSelection)
        compare("close-tab-selection", \.appearance.tabBehavior.closeSelection)
        compare("new-tab-after-last", \.appearance.tabBehavior.newTabAfterLast)
        compare("tab-layout", \.appearance.tabLayout)
        compare("icon-side", \.appearance.iconsOnRight)
        compare("tab-density", \.appearance.tabDensity)
        compare("tab-sleep-interval", \.appearance.tabSleepInterval)
        compare("dim-sleeping-tabs", \.appearance.dimSleepingTabs)
        compare("tab-auto-close-interval", \.appearance.tabAutoCloseInterval)
        compare("show-tab-numbers", \.appearance.showTabNumbers)
        compare("active-tab-domain", \.appearance.showActiveTabDomain)
        compare("pinned-unread-count", \.appearance.showPinnedUnreadCount)
        compare("sidebar-material", \.appearance.sidebar.material)
        compare("sidebar-transparency", \.appearance.sidebar.intensity)
        compare("sidebar-auto-hide", \.appearance.sidebar.autoHide)
        compare("sidebar-reveal", \.appearance.sidebar.revealDelay)
        compare("sidebar-hide", \.appearance.sidebar.hideDelay)
        compare("navigation-left", \.appearance.navigationOnLeft)
        compare("always-show-tabs", \.appearance.alwaysShowTabs)
        compare("tab-icons", \.appearance.showSiteIcons)
        compare("reading-progress", \.appearance.showReadingProgress)

        compare("ask-external-link-space", \.appearance.askExternalLinkSpace)
        compare("space-buttons", \.appearance.showSpaceButtons)
        compare("search-engine", \.searchEngine)
        compare("home-logo", \.appearance.showHomeLogo)
        compare("home-settings-button", \.appearance.showHomeSettingsButton)
        compare("address-site-information", \.appearance.showSiteInformationInAddress)
        compare("always-show-address-bar", \.appearance.alwaysShowAddressBar)
        compare("search-field-motion", \.appearance.animateSearchField)
        for item in HomeChromeItem.allCases where preferences.appearance.isControlVisible(item) != baseline.appearance.isControlVisible(item) {
            ids.insert("home-\(item.rawValue)")
            if item == .downloads { ids.insert("new-tab-download-button") }
            if item == .spaces { ids.insert("spaces-on-new-tabs") }
        }

        guard let defaults else { return ids }
        func compareStored<T: Equatable>(_ id: String, _ key: String, _ initial: T) {
            if let value = defaults.object(forKey: key) as? T, value != initial { ids.insert(id) }
        }
        compareStored("winter-snow", "winterSnowEnabled", true)
        compareStored("winter-garland", "winterGarlandEnabled", true)
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        compareStored("island-enabled", "island.enabled", true)
        compareStored("island-hover", "island.hover", true)
        compareStored("island-delay", "island.delay", 190)
        compareStored("island-motion", "island.motion", true)
        compareStored("island-pocket", "island.pocket", true)
        compareStored("island-music", "island.music", true)
        compareStored("island-show-on-home", "island.showOnHome", true)
        compareStored("island-tint", "island.tint", true)
        #endif
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        if TabOverviewGesturePreference.scope(in: defaults) == .disabled { ids.insert("trackpad-gestures") }
        #endif
        compareStored("soften-toolbar-edge", TopGlass.enabledKey, TopGlass.enabledByDefault)
        return ids
    }
}
