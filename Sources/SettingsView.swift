import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, appearance, activity, about
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
    case island
    #endif
    case tabs, spaces, search, websites, passwords, extensions, shortcuts

    var id: String { rawValue }
    var title: String { AerL10n.string(titleKey) }

    var titleKey: String {
        switch self {
        case .general: return "General"
        case .activity: return "Activity"
        case .about: return "About aer."
        case .appearance: return "Appearance"
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        case .island: return "aer Island"
        #endif
        case .tabs: return "Tabs and toolbar"
        case .spaces: return "Spaces"
        case .search: return "New tab and search"
        case .websites: return "Websites"
        case .passwords: return "Passwords"
        case .extensions: return "Extensions"
        case .shortcuts: return "Shortcuts"
        }
    }

    static func available(isPrivate: Bool, hasExtensions: Bool = false) -> [Self] {
        isPrivate ? [.general, .search, .websites, .shortcuts, .about] : allCases.filter { $0 != .extensions || hasExtensions }
    }
}

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published var selection: SettingsSection = .general
    @Published private var previousHomeVisibility: (logo: Bool, bookmarksBar: Bool, hiddenItems: [HomeChromeItem])?

    var canUndoHomeVisibility: Bool { previousHomeVisibility != nil }

    func setHomeControlsVisible(_ visible: Bool, in model: BrowserModel) {
        var preferences = model.preferences
        let hiddenItems = visible ? [] : HomeChromeItem.allCases
        guard preferences.appearance.showHomeLogo != visible ||
                preferences.appearance.showBookmarksBar != visible ||
                preferences.appearance.hiddenHomeItems != hiddenItems else { return }
        previousHomeVisibility = (preferences.appearance.showHomeLogo, preferences.appearance.showBookmarksBar,
                                  preferences.appearance.hiddenHomeItems)
        preferences.appearance.showBookmarksBar = visible
        preferences.appearance.showHomeLogo = visible
        preferences.appearance.hiddenHomeItems = hiddenItems
        model.updatePreferences(preferences)
    }

    func setHomeItemVisible(_ visible: Bool, item: HomeChromeItem, in model: BrowserModel) {
        var preferences = model.preferences
        var hiddenItems = Set(preferences.appearance.hiddenHomeItems)
        if visible { hiddenItems.remove(item) } else { hiddenItems.insert(item) }
        preferences.appearance.hiddenHomeItems = HomeChromeItem.allCases.filter(hiddenItems.contains)
        if item == .bookmarksBar { preferences.appearance.showBookmarksBar = visible }
        guard preferences != model.preferences else { return }
        discardHomeVisibilityUndo()
        model.updatePreferences(preferences)
    }

    func undoHomeVisibility(in model: BrowserModel) {
        guard let previousHomeVisibility else { return }
        var preferences = model.preferences
        preferences.appearance.showHomeLogo = previousHomeVisibility.logo
        preferences.appearance.showBookmarksBar = previousHomeVisibility.bookmarksBar
        preferences.appearance.hiddenHomeItems = previousHomeVisibility.hiddenItems
        discardHomeVisibilityUndo()
        model.updatePreferences(preferences)
    }

    func discardHomeVisibilityUndo() {
        if previousHomeVisibility != nil { previousHomeVisibility = nil }
    }
}

@MainActor
struct SettingsRootView: View {
    private struct SearchDestination: Equatable {
        let section: SettingsSection
        let anchor: String
        let requestID = UUID()
    }

    @ObservedObject var model: BrowserModel
    @ObservedObject var navigation: SettingsNavigationState
    var embedded = false
    let showDownloads: () -> Void
    let showImport: () -> Void
    var checkForUpdates: (() -> Void)? = nil
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    @AppStorage(TabOverviewGesturePreference.scopeKey) private var overviewGestureScope = TabOverviewGesturePreference.defaultScope
    #endif
    @AppStorage(TopGlass.enabledKey) private var softensToolbarEdge = TopGlass.enabledByDefault
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
    private var island = IslandPreferences()
    #endif
    @AppStorage(AppBrand.key) private var appIconName = AppBrand().name
    @AppStorage(AppBrand.wallpaperKey) private var wallpaperSelection = ""
    @AppStorage(AppBrand.wallpaperRightKey) private var wallpaperRight: Bool?
    @State private var homeImageError: String?
    @State private var importingWallpaper = false
    @State private var glassStrengthDraft: Double?
    @State private var sleepSiteDraft = ""
    @State private var sleepSiteError = false
    @State private var hoveredSection: SettingsSection?
    @State private var searchQuery = ""
    @State private var searchDestination: SearchDestination?
    @State private var homeControlsExpanded = false
    @State private var spaceEditor: SpaceDraft?
    @State private var showsSavedLogins = false
    @State private var disableConfirmationTask: Task<Void, Never>?
    @State private var confirmationNotChanged = false
    @State private var modifiedOnly = false
    @State private var downloadsExpanded = false
    @State private var advancedTabsExpanded = false
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var preferredScheme: ColorScheme? { model.isPrivate ? .dark : ColorScheme.interfaceScheme(for: model.preferences.theme) }
    private var scheme: ColorScheme { preferredScheme ?? systemScheme }

    private var palette: AerPalette {
        model.isPrivate ? AerPalette(.dark, isPrivate: true) : AerPalette(settings: scheme)
    }

    private var sections: [SettingsSection] {
        SettingsSection.available(isPrivate: model.isPrivate, hasExtensions: model.hasInstalledExtensions)
    }

    private var selection: SettingsSection {
        sections.contains(navigation.selection) ? navigation.selection : .general
    }

    private var writingImport: Bool { model.dataImportBusy }
    private var isSearching: Bool { modifiedOnly || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var glassStrength: Double { glassStrengthDraft ?? Double(model.preferences.appearance.glassStrength) }
    private var glass: AerGlass {
        AerGlass(strength: glassStrength / 100, frosted: model.preferences.appearance.frostedGlass)
    }
    private var usesSettingsGlass: Bool {
        model.preferences.appearance.settingsGlass && !reduceTransparency && glassStrength > 0
    }
    private var searchIsActive: Bool { searchFocused || isSearching }
    private var searchResults: [SettingsSearchEntry] {
        if modifiedOnly {
            return SettingsSearchIndex.modified(for: searchQuery, preferences: model.homePreferences, isPrivate: model.isPrivate,
                                                hasCustomSpaces: model.hasCustomSpaces)
        }
        return SettingsSearchIndex.results(for: searchQuery, isPrivate: model.isPrivate, hasExtensions: model.hasInstalledExtensions,
                                    hasCustomSpaces: model.hasCustomSpaces,
                                    shortcutOverrides: model.preferences.appearance.shortcutOverrides,
                                    tabLayout: model.preferences.appearance.tabLayout)
    }
    private var selectedHomeBackground: HomeBackground {
        HomeBackground.selected(in: model.homePreferences)
    }
    private var animationsEnabled: Bool {
        model.preferences.appearance.interfaceAnimations && !reduceMotion
    }

    private var sidebarHasPhoto: Bool {
        !model.isPrivate && selectedHomeBackground == .custom && model.customHomeImage != nil
    }

    private var storedHomeColors: HomeBackgroundColors { model.homePreferences.appearance.homeColors }

    private func withHomePreview<Content: View>(_ background: HomeBackground,
                                                @ViewBuilder content: @escaping (HomeBackgroundColors) -> Content) -> some View {
        Group {
            if background.colorMode != .preset {
                HomeColorPreviewLayer(preview: model.homeColorPreview, stored: storedHomeColors, content: content)
            } else {
                content(storedHomeColors)
            }
        }
    }

    private func wallpaper(_ background: HomeBackground, image: NSImage?) -> some View {
        HomeColorPreviewLayer(preview: model.homeColorPreview, stored: storedHomeColors) { colors in
            let percent = model.homeColorPreview.transparencyDraft ?? model.homePreferences.wallpaperTransparency
            wallpaperSurface(background, image: image, colors: colors,
                             transmission: reduceTransparency || model.isPrivate ? 0 : Double(percent) / 100)
                .background(LinearGradient(colors: [palette.canvas, palette.accent.opacity(0.35), palette.canvas],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    private func wallpaperSurface(_ background: HomeBackground, image: NSImage?,
                                  colors: HomeBackgroundColors, transmission: Double = 0) -> some View {
        HomeBackgroundView(background: background,
                           palette: AerPalette(scheme, neutral: true),
                           dark: scheme == .dark, customImage: image, customColors: colors, artwork: model.spaceArtwork,
                           fixedBirdOnRight: model.preferences.appearance.fixedBirdOnRight, windowTransmission: transmission,
                           zoom: model.selectedHomeWallpaper?.zoom ?? 100)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            content.id(selection).transition(.identity)
                .opacity(isSearching ? 0 : 1)
                .accessibilityHidden(isSearching)
                .allowsHitTesting(!isSearching)
                .overlay {
                    ZStack {
                        if isSearching {
                            VStack(spacing: 0) {
                                sectionHeading(AerL10n.string(modifiedOnly ? "Modified" : "Search settings"))
                                    .padding(.horizontal, embedded ? 18 : 30)
                                searchResultsPane
                            }
                            .transition(.opacity.combined(with: .offset(y: -6)))
                        }
                    }
                    .allowsHitTesting(isSearching)
                    .animation(animationsEnabled && isSearching ? .easeOut(duration: 0.17) : nil, value: isSearching)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.canvas)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding([.top, .bottom, .trailing], 8)
        }
        .background {
            settingsSurface
                .ignoresSafeArea(.container, edges: .top)
        }
        .allowsHitTesting(spaceEditor == nil)
        .accessibilityHidden(spaceEditor != nil)
        .overlay {
            if let draft = spaceEditor {
                SpaceSettingsEditor(dismiss: { spaceEditor = nil }, draft: draft, palette: palette,
                                    interfaceAnimations: animationsEnabled) { updated in
                    if let id = updated.spaceID {
                        model.updateSpace(id, name: updated.name, symbol: updated.symbol, color: updated.color)
                    } else {
                        model.previewCreateSpace(name: updated.name, symbol: updated.symbol, color: updated.color, activate: false)
                    }
                }
            }
        }
        .dismissSearchOnOutsideClick(when: searchIsActive) { _ in dismissSearch() }
        .foregroundStyle(palette.ink)
        .toggleStyle(.switch)
        .environment(\.colorScheme, scheme)
        .animation(animationsEnabled ? ColorScheme.themeTransition : nil, value: scheme)
        .preferredColorScheme(preferredScheme)
        .environment(\.locale, Locale(identifier: AerL10n.language == "ru" ? "ru_RU" : "en_US"))
        .onAppear { clampPrivateSelection() }
        .onChange(of: navigation.selection) { _, new in
            clampPrivateSelection()
            if new != .spaces { spaceEditor = nil }
            if new == .about { dismissSearch() }
            if searchDestination?.section != new { searchDestination = nil }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            withHomePreview(selectedHomeBackground) { colors in
                let colorScheme = selectedHomeBackground.colorScheme(for: colors, at: 0.25)
                Text("aer.")
                    .font(.system(size: 24, weight: .medium))
                    .tracking(-1.3)
                    .foregroundStyle(sidebarHasPhoto || (colorScheme ?? scheme) == .dark ? .white : Color(hex: 0x26282C))
                    .accessibilityHidden(true)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 46,
                           alignment: selectedHomeBackground.isBrand && !model.isPrivate ? .center : .leading)
                    .background {
                        if !model.isPrivate {
                            wallpaperSurface(selectedHomeBackground, image: model.customHomeImage, colors: colors)
                                .overlay(alignment: .leading) {
                                    if sidebarHasPhoto {
                                        LinearGradient(colors: [.black.opacity(0.42), .clear],
                                                       startPoint: .leading, endPoint: .trailing)
                                    }
                                }
                        }
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .padding(.bottom, 5)
            settingsSearchField
                .searchClickTarget()
                .inspectTabsLayout("settings-search-field")
                .padding(.bottom, 5)
            ScrollView(.vertical) {
                navigationItems.padding(.top, 6)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            if model.isPrivate {
                Label(AerText.privateMode, systemImage: "lock")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(width: embedded ? 174 : 190)
    }

    private var sidebarSecondary: Color {
        usesSettingsGlass && !embedded ? palette.ink.opacity(0.8) : palette.subtle
    }

    private var navigationItems: some View {
        let available = sections
        let appSections: [SettingsSection] = [.general, .shortcuts, .activity, .about]
        let privacySections: [SettingsSection] = [.websites, .passwords]
        let browsing = available.filter { !appSections.contains($0) && !privacySections.contains($0) }
        let ordered = appSections.filter(available.contains) + browsing + privacySections.filter(available.contains)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(ordered) { section in
                let selected = !isSearching && selection == section
                if section == .general || section == browsing.first || section == .websites {
                    let title = section == .general ? "App" : (section == .websites ? "Privacy & Security" : "Browsing")
                    Text(AerL10n.string(title))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(sidebarSecondary)
                        .padding(.horizontal, 9)
                        .padding(.top, section == .general ? 0 : 12)
                        .accessibilityAddTraits(.isHeader)
                }
                Button {
                    selectSection(section)
                } label: {
                    HStack(spacing: 10) {
                        SettingsSectionIcon(section: section)
                        Text(section.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .frame(minHeight: 38)
                    .foregroundStyle(selected ? palette.ink : sidebarSecondary)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.ink.opacity(!selected && hoveredSection == section ? 0.045 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hoveredSection = section }
                    else if hoveredSection == section { hoveredSection = nil }
                }
                .anchorPreference(key: SelectionBounds.self, value: .bounds) { selected ? $0 : nil }
                .disabled(writingImport && selection != section)
                .accessibilityIdentifier("aer-settings-section-\(section.rawValue)")
                .inspectTabsLayout("settings-nav-\(section.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .backgroundPreferenceValue(SelectionBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let row = proxy[anchor]
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.ink.opacity(scheme == .dark ? 0.14 : 0.08))
                        .frame(width: row.width, height: row.height)
                        .inspectTabsLayout("settings-selection")
                        .position(x: row.midX, y: row.midY)
                        .animation(animationsEnabled ? .timingCurve(0.2, 0, 0.18, 1, duration: 0.21) : nil,
                                   value: selection)
                }
            }
            .allowsHitTesting(false)
        }
    }

    private struct SelectionBounds: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = value ?? nextValue()
        }
    }

    private func selectSection(_ section: SettingsSection) {
        guard !writingImport, sections.contains(section) else { return }
        dismissSearch()
        searchDestination = nil
        navigation.selection = section
    }

    private func dismissSearch() {
        modifiedOnly = false
        searchQuery = ""
        searchFocused = false
    }

    private var settingsSearchField: some View {
        HStack(spacing: 9) {
            if model.isPrivate {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.subtle)
            } else {
                Button {
                    modifiedOnly.toggle()
                    searchFocused = true
                } label: {
                    Image(systemName: modifiedOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(modifiedOnly ? Color.blue : palette.subtle)
                        .frame(width: 18, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(AerL10n.string(modifiedOnly ? "Show all settings" : "Show modified settings"))
                .accessibilityLabel(AerL10n.string(modifiedOnly ? "Show all settings" : "Show modified settings"))
                .accessibilityAddTraits(modifiedOnly ? .isSelected : [])
                .accessibilityIdentifier("aer-settings-modified")
                .inspectTabsLayout("settings-modified")
            }
            TextField(AerL10n.string("Search settings"), text: $searchQuery,
                      prompt: Text(AerL10n.string(modifiedOnly ? "Modified" : "Search")).foregroundStyle(palette.subtle))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .disabled(spaceEditor != nil)
                .onSubmit {
                    if let first = searchResults.first { reveal(first) }
                }
                .onExitCommand(perform: dismissSearch)
                .accessibilityLabel(AerL10n.string("Search settings"))
                .accessibilityIdentifier("aer-settings-search-field")
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(palette.subtle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AerL10n.string("Clear settings search"))
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(palette.floating, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(searchIsActive ? Color.blue : palette.rule.opacity(0.72))
                .allowsHitTesting(false)
        }
        .contentShape(Capsule())
        .onTapGesture { searchFocused = true }
        .disabled(writingImport)
    }

    @ViewBuilder private var settingsSurface: some View {
        if usesSettingsGlass {
            ZStack {
                // A second behind-window material masks the backdrop sampled by Liquid Glass.
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: Rectangle())
                } else if !embedded {
                    SettingsBackdrop()
                } else {
                    Rectangle().fill(.regularMaterial)
                }
                palette.shade.opacity(1 - glass.transmission * (embedded ? 1 : 0.6))
                    .animation(animationsEnabled ? AerGlass.transition : nil, value: glass.frosted)
            }
        } else {
            palette.shade
        }
    }

    private var searchResultsPane: some View {
        let results = searchResults
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if results.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(AerL10n.string(modifiedOnly && searchQuery.isEmpty ? "No modified settings" : "No settings found"))
                            .font(.system(size: 13, weight: .medium))
                        if !modifiedOnly {
                            Text(AerL10n.string("Try a shorter query or a command like Close Tab."))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.subtle)
                        }
                    }
                    .padding(14)
                }
                ForEach(results) { entry in
                    if entry.id != results.first?.id { rule }
                    Button { reveal(entry) } label: {
                        HStack(spacing: 12) {
                            SettingsSectionIcon(section: entry.section)
                                .foregroundStyle(palette.subtle)
                                .frame(width: 30, height: 30)
                                .background(palette.shade, in: RoundedRectangle(cornerRadius: 7))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title).font(.system(size: 13, weight: .medium))
                                if entry.anchor != nil {
                                    Text(entry.shortcutKeys.map { "\(entry.section.title) · \($0)" } ?? entry.section.title)
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.subtle)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.subtle)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(writingImport)
                    .accessibilityIdentifier("aer-settings-result-\(entry.id)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.floating, in: RoundedRectangle(cornerRadius: 11))
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(palette.rule))
            .frame(maxWidth: 620)
            .searchClickTarget(isSearching)
            .inspectTabsLayout("settings-search-results")
            .frame(maxWidth: .infinity)
            .padding(.horizontal, embedded ? 18 : 30)
            .padding(.bottom, 32)
        }
    }

    private func reveal(_ entry: SettingsSearchEntry) {
        guard !writingImport, sections.contains(entry.section) else { return }
        selectSection(entry.section)
        if entry.section == .general, let anchor = entry.anchor,
           ["download-controls", "downloads-presentation", "download-button-visibility", "new-tab-download-button"].contains(anchor) {
            downloadsExpanded = true
        }
        if entry.advancedTabOption { advancedTabsExpanded = true }
        if entry.section == .search, let anchor = entry.anchor,
           anchor == "home-controls" || anchor == "home-logo" || anchor == "home-settings-button" ||
            anchor == "address-site-information" ||
            HomeChromeItem.allCases.contains(where: { anchor == "home-\($0.rawValue)" }) {
            homeControlsExpanded = true
        }
        searchDestination = SearchDestination(section: entry.section, anchor: entry.anchor ?? "settings-start")
    }

    @ViewBuilder private var content: some View {
        switch selection {
        case .general: contentScroll { general }
        case .activity:
            if !model.isPrivate {
                contentScroll { ActivitySettings(model: model, palette: palette) }
            }
        case .about:
            contentScroll { AboutAerSettings(palette: palette, checkForUpdates: checkForUpdates, animationsEnabled: animationsEnabled) }
        case .appearance: contentScroll { appearance }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        case .island: contentScroll { islandSettings }
        #endif
        case .tabs:
            VStack(spacing: 0) {
                withHomePreview(model.isPrivate ? .none : selectedHomeBackground) { colors in
                    SettingsTabPreview(appearance: model.preferences.appearance, palette: palette, animated: animationsEnabled,
                                       wallpaper: model.isPrivate ? .none : selectedHomeBackground, artwork: model.spaceArtwork,
                                       photo: model.isPrivate ? nil : model.customHomeImage, colors: colors,
                                       zoom: model.selectedHomeWallpaper?.zoom ?? 100)
                }
                .frame(maxWidth: 620)
                .padding(.horizontal, embedded ? 18 : 30)
                .padding(.top, 16)
                .padding(.bottom, 8)
                .inspectTabsLayout("settings-tab-preview")
                contentScroll { tabsSettings }
            }
        case .spaces: contentScroll {
            SettingsSpacesView(model: model, palette: palette,
                               showSpaceButtons: preferenceBinding(\.appearance.showSpaceButtons),
                               showInToolbar: homeItemVisibility(.spaces),
                               askExternalLinkSpace: preferenceBinding(\.appearance.askExternalLinkSpace),
                               editor: $spaceEditor, showWallpaper: { reveal(SettingsSearchIndex.spaceWallpaper) })
        }
        case .search: contentScroll { search }
        case .websites: contentScroll { SettingsWebsitesView(model: model, palette: palette) }
        case .passwords: contentScroll { passwordSettings }
        case .extensions:
            if #available(macOS 15.4, *), !model.isPrivate, let library = model.extensionHost as? ExtensionLibrary {
                contentScroll { StoreExtensionSettings(library: library, palette: palette) }
            }
        case .shortcuts: contentScroll {
            KeyboardShortcutsView(palette: palette, overrides: preferenceBinding(\.appearance.shortcutOverrides),
                                  canEdit: !model.isPrivate && !model.needsStorageRecovery)
        }
        }
    }

    private func contentScroll<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let pane = content()
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: embedded ? 18 : 26)
                        .id("settings-start")
                        .accessibilityHidden(true)
                    pane
                }
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, embedded ? 18 : 30)
                .padding(.bottom, 32)
            }
            // A legacy macOS scroller would shrink the preview when the list opens.
            .scrollIndicators(selection == .search ? .never : .automatic)
            .task(id: searchDestination) {
                guard let destination = searchDestination, destination.section == selection else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(destination.anchor, anchor: .top)
            }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 31, weight: .semibold))
            .tracking(-1)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.top, embedded ? 20 : 28)
            .padding(.bottom, 24)
    }

    @AppStorage("winterSnowEnabled") private var snowEnabled = true
    @AppStorage("winterGarlandEnabled") private var garlandEnabled = true

    private var winterCard: some View {
        VStack(spacing: 0) {
            winterToggle("Let it snow", detail: "Brush snow aside or hold to roll a ball. Flick to throw or stack three at the bottom.",
                         symbol: "snowflake", color: .cyan, anchor: "winter-snow", enabled: $snowEnabled)
            Divider().padding(.leading, 38)
            winterToggle("String lights", detail: "Sweep across the lights for a wave. Click a bulb to change colors.",
                         symbol: "lightbulb.max.fill", color: .orange, anchor: "winter-garland", enabled: $garlandEnabled)
        }
        .padding(.horizontal, 16)
        .background(LinearGradient(colors: [.cyan.opacity(0.16), .blue.opacity(0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.cyan.opacity(0.28)))
    }

    private func winterToggle(_ title: String, detail: String, symbol: String, color: Color,
                              anchor: String, enabled: Binding<Bool>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 20)).foregroundStyle(color).frame(width: 26)
            Text(AerL10n.string(title)).font(.system(size: 14, weight: .medium))
            SettingsInfoButton(detail: AerL10n.string(detail))
            Spacer(minLength: 0)
            Toggle(AerL10n.string(title), isOn: enabled)
                .labelsHidden()
        }
        .padding(.vertical, 10)
        .accessibilityHint(AerL10n.string(detail))
        .accessibilityIdentifier(anchor)
        .id(anchor)
    }

    @ViewBuilder private var general: some View {
        if model.isPrivate {
            VStack(alignment: .leading, spacing: 14) {
                Text(AerL10n.string("Private session"))
                    .font(.system(size: 13, weight: .semibold))
                Text(AerText.privateHistory)
                Text(AerL10n.string("Files you download stay on your Mac."))
                rule
                Text(AerL10n.string("Changes apply to this private window."))
                    .foregroundStyle(palette.subtle)
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 24) {
                SettingsGroup("Your browser", palette: palette) {
                    DefaultBrowserRow(palette: palette)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 14)
                        .id("default-browser")
                    rule
                    settingRow(AerL10n.string("Language"), anchor: "language") {
                        Picker(AerL10n.string("Language"), selection: preferenceBinding(\.language)) {
                            Text("English").tag("en")
                            Text("Русский").tag("ru")
                        }
                        .labelsHidden()
                        .buttonStyle(.borderless)
                        .tint(palette.ink)
                        .accessibilityIdentifier("aer-settings-language")
                    }
                    rule
                    settingRow(AerL10n.string("Confirm before quitting"), detail: AerL10n.string("Ask when you quit with ⌘Q or the menu."), anchor: "confirm-quit") {
                        Toggle(AerL10n.string("Confirm before quitting"), isOn: preferenceBinding(\.confirmBeforeQuitting))
                            .labelsHidden()
                            .accessibilityIdentifier("aer-settings-confirm-quit")
                    }
                    rule
                    Button(action: showImport) {
                        settingRow(AerL10n.string("Import from another browser…"),
                                   anchor: "import") {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.accent)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AerL10n.string("Import from another browser…"))
                    .accessibilityHint(AerL10n.string("Bring bookmarks, history and passwords from another browser."))
                    .accessibilityIdentifier("aer-settings-import")
                }
                SettingsGroup("Downloads", palette: palette) {
                    settingRow(AerL10n.string("Save downloads to"), status: downloadDirectoryLabel, anchor: "download-directory") {
                        VStack(alignment: .trailing, spacing: 6) {
                            Button(AerL10n.string("Change…"), action: chooseDownloadDirectory)
                                .accessibilityIdentifier("aer-settings-download-directory")
                            if !model.preferences.downloadDirectory.isEmpty {
                                Button(AerL10n.string("Use Downloads folder")) {
                                    preferenceBinding(\.downloadDirectory).wrappedValue = ""
                                }
                                .controlSize(.small)
                                .accessibilityIdentifier("aer-settings-reset-download-directory")
                            }
                        }
                    }
                    rule
                    settingRow(AerL10n.string("Ask where to save each file"), anchor: "ask-download-location") {
                        Toggle(AerL10n.string("Ask where to save each file"), isOn: preferenceBinding(\.askDownloadLocation))
                            .labelsHidden()
                            .accessibilityIdentifier("aer-settings-ask-download-location")
                    }
                    rule
                    Button {
                        withAnimation(animationsEnabled ? .smooth(duration: 0.22) : nil) {
                            downloadsExpanded.toggle()
                        }
                    } label: {
                        settingRow(AerL10n.string("Download controls"), anchor: "download-controls") {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.subtle)
                                .rotationEffect(.degrees(downloadsExpanded ? 90 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(AerL10n.string(downloadsExpanded ? "Expanded" : "Collapsed"))
                    .accessibilityIdentifier("aer-settings-download-controls")
                    .inspectTabsLayout("settings-download-controls")
                    if downloadsExpanded {
                        rule
                        downloadControls
                    }
                    rule
                    Button(action: showDownloads) {
                        settingRow(AerL10n.string("Downloads"),
                                   anchor: "downloads") {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.accent)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AerL10n.string("Open Downloads"))
                    .accessibilityHint(AerL10n.string("See recent downloads and show files in Finder."))
                    .accessibilityIdentifier("aer-settings-downloads")
                }
                winterCard
            }
        }
    }

    @ViewBuilder private var downloadControls: some View {
        settingRow(AerL10n.string("Open downloads in"),
                   detail: AerL10n.string("Applies to the toolbar button, menu, and keyboard shortcut."),
                   anchor: "downloads-presentation") {
            Picker(AerL10n.string("Open downloads in"), selection: preferenceBinding(\.appearance.downloadsPresentation)) {
                Text(AerL10n.string("Compact panel")).tag(DownloadsPresentation.panel)
                Text(AerL10n.string("Separate tab")).tag(DownloadsPresentation.tab)
            }
            .labelsHidden()
            .buttonStyle(.borderless)
            .tint(palette.ink)
            .accessibilityIdentifier("aer-settings-downloads-presentation")
            .inspectTabsLayout("settings-downloads-presentation")
        }
        rule
        settingRow(AerL10n.string("Show the downloads button"),
                   anchor: "download-button-visibility") {
            Picker(AerL10n.string("Show the downloads button"), selection: preferenceBinding(\.appearance.downloadButtonVisibility)) {
                Text(AerL10n.string("Always")).tag(DownloadButtonVisibility.always)
                Text(AerL10n.string("During downloads")).tag(DownloadButtonVisibility.whileDownloading)
            }
            .labelsHidden()
            .buttonStyle(.borderless)
            .tint(palette.ink)
            .accessibilityIdentifier("aer-settings-download-button-visibility")
        }
        rule
        settingRow(AerL10n.string("Enable the downloads button"),
                   detail: AerL10n.string("Follows the button visibility setting above."),
                   anchor: "new-tab-download-button") {
            Toggle(AerL10n.string("Enable the downloads button"), isOn: homeItemVisibility(.downloads))
                .labelsHidden()
                .disabled(model.needsStorageRecovery)
                .accessibilityIdentifier("aer-settings-new-tab-download-button")
        }
    }

    private var downloadDirectoryLabel: String {
        let path = model.preferences.downloadDirectory
        guard !path.isEmpty else { return AerL10n.string("Downloads folder") }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private func chooseDownloadDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.preferences.downloadDirectory.isEmpty ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first : URL(fileURLWithPath: model.preferences.downloadDirectory, isDirectory: true)
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            let path = url.standardizedFileURL.path
            let defaultPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.standardizedFileURL.path
            preferenceBinding(\.downloadDirectory).wrappedValue = path == defaultPath ? "" : path
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
    private var islandSettings: some View {
        let motion = model.preferences.appearance.interfaceAnimations && !reduceMotion
        return VStack(alignment: .leading, spacing: 20) {
            IslandPreview(palette: palette, animated: motion)
            SettingsGroup("aer Island", palette: palette) {
                islandToggle("Enable aer Island", "capsule", "island-enabled", island.$enabled)
                rule
                Group {
                    islandToggle("Open on hover", "cursorarrow", "island-hover", island.$hover)
                    rule
                    settingRow(AerL10n.string("Hover delay"), symbol: "timer", anchor: "island-delay") {
                        Picker(AerL10n.string("Hover delay"), selection: island.$delay) {
                            Text(AerL10n.string("Short delay")).tag(IslandHoverTiming.short)
                            Text(AerL10n.string("Standard delay")).tag(IslandHoverTiming.standard)
                            Text(AerL10n.string("Long delay")).tag(IslandHoverTiming.long)
                        }
                        .labelsHidden().frame(width: 145)
                    }
                    .disabled(!island.hover)
                    rule
                    islandToggle("Island animations", "waveform.path", "island-motion", island.$motion)
                        .disabled(!motion)
                }
                .disabled(!island.enabled)
            }
            SettingsGroup("Activities", palette: palette) {
                islandToggle("Temporary pocket", "square.stack", "island-pocket", island.$pocket)
                rule
                islandToggle("Music and media", "music.note", "island-music", island.$music)
                rule
                islandToggle("Show on the aer home page", "house", "island-show-on-home", island.$showOnHome)
                    .disabled(!island.music)
                rule
                islandToggle("Tint player with artwork", "paintpalette", "island-tint", island.$tint)
                    .disabled(!island.music)
            }
            .disabled(!island.enabled)
        }
    }

    private func islandToggle(_ key: String, _ symbol: String, _ anchor: String, _ binding: Binding<Bool>) -> some View {
        settingRow(AerL10n.string(key), symbol: symbol, anchor: anchor) {
            Toggle(AerL10n.string(key), isOn: binding)
                .labelsHidden().accessibilityIdentifier("aer-settings-" + anchor)
        }
    }
    #endif

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 24) {
            if !model.isPrivate {
                SettingsGroup("Theme", palette: palette) {
                    settingRow(AerL10n.string("Theme"), symbol: "circle.lefthalf.filled", anchor: "theme") {
                        ThemeSelector(selection: preferenceBinding(\.theme), palette: palette, animated: animationsEnabled)
                            .disabled(model.needsStorageRecovery)
                            .inspectTabsLayout("settings-theme")
                    }
                    rule
                    settingRow(AerL10n.string("App icon"), symbol: "app", anchor: "app-icon") {
                        AppIconPicker()
                    }
                }
            }
            homeWallpaperSettings
            glassSettings.id("glass-surfaces")
            SettingsGroup("Pages", palette: palette) {
                appearanceToggle("Darken light pages", symbol: "moon",
                                 detail: "Darken light pages when the browser uses a dark theme.",
                                 key: \.darkenLightPages, id: "darken-light-pages")
                rule
                settingRow(AerL10n.string("Default page zoom"), symbol: "plus.magnifyingglass",
                           detail: AerL10n.string("Applies to sites without a saved zoom level."), anchor: "default-page-zoom") {
                    let current = model.defaultPageZoom
                    let steps = BrowserModel.zoomSteps
                    Picker(AerL10n.string("Default page zoom"), selection: preferenceBinding(\.appearance.defaultPageZoom)) {
                        ForEach(steps.contains(current) ? steps : (steps + [current]).sorted(), id: \.self) { factor in
                            Text("\(Int((factor * 100).rounded()))%").tag(factor)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 100)
                    .disabled(model.needsStorageRecovery)
                    .accessibilityIdentifier("aer-settings-default-page-zoom")
                }
            }
            SettingsGroup("Motion and power", palette: palette) {
                appearanceToggle("Interface animations", symbol: "cursorarrow.motionlines",
                                 detail: "Animate toolbar buttons, the search field, and new tabs.",
                                 key: \.interfaceAnimations, id: "interface-animations")
                rule
                appearanceToggle("Save power in Low Power Mode", symbol: "leaf",
                                 detail: "Simplify motion in Low Power Mode or when the Mac runs hot. Idle tabs sleep sooner in Low Power Mode.",
                                 key: \.savePower, id: "save-power")
            }
            if reduceMotion {
                Text(AerText.reducedMotion)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
            }
        }
    }

    private var fillConfirmationBinding: Binding<Bool> {
        Binding(get: { model.preferences.appearance.passwordOptions.requireFillConfirmation }, set: { required in
            guard disableConfirmationTask == nil, !model.needsStorageRecovery,
                  required != model.preferences.appearance.passwordOptions.requireFillConfirmation else { return }
            confirmationNotChanged = false
            if required {
                preferenceBinding(\.appearance.passwordOptions.requireFillConfirmation).wrappedValue = true
            } else {
                disableConfirmationTask = Task { @MainActor in
                    let changed = await model.disableFillConfirmation()
                    guard !Task.isCancelled else { return }
                    confirmationNotChanged = !changed
                    disableConfirmationTask = nil
                }
            }
        })
    }

    private var passwordSettings: some View {
        let exceptions = preferenceBinding(\.appearance.passwordOptions.saveExceptions)
        return VStack(alignment: .leading, spacing: 24) {
            SettingsGroup("Password manager", palette: palette) {
                settingRow(AerL10n.string("Saved logins"),
                           symbol: "key", detail: AerL10n.string("Find accounts and view passwords with Touch ID or your Mac password."),
                           anchor: "saved-logins") {
                    Button(AerL10n.string("Open…")) { showsSavedLogins = true }
                        .controlSize(.small)
                        .accessibilityLabel(AerL10n.string("Open saved logins"))
                        .accessibilityIdentifier("aer-settings-open-saved-logins")
                }
                rule
                appearanceToggle("Offer to save passwords", symbol: "square.and.arrow.down",
                                 detail: "Ask after you submit a supported login form.",
                                 key: \.passwordOptions.offerSaving, id: "password-saving", disabled: model.needsStorageRecovery)
                rule
                appearanceToggle("Offer password autofill", symbol: "text.cursor",
                                 detail: "Suggest saved logins when you select a login field.",
                                 key: \.passwordOptions.offerFilling, id: "password-filling", disabled: model.needsStorageRecovery)
                rule
                settingRow(AerL10n.string("Confirm password autofill"), symbol: "touchid",
                           detail: AerL10n.string("Use Touch ID or your Mac password each time you fill a saved login."),
                           status: confirmationNotChanged ? AerL10n.string("Confirmation is still on. Verify your identity to turn it off.") : nil,
                           anchor: "password-confirmation") {
                    Toggle(AerL10n.string("Confirm password autofill"), isOn: fillConfirmationBinding)
                        .labelsHidden()
                        .disabled(model.needsStorageRecovery || !model.passwords.enabled || disableConfirmationTask != nil)
                        .accessibilityIdentifier("aer-settings-password-confirmation")
                        .inspectTabsLayout("settings-password-confirmation")
                        .onDisappear {
                            disableConfirmationTask?.cancel()
                            disableConfirmationTask = nil
                            confirmationNotChanged = false
                        }
                }
            }
            SettingsGroup("Password save exceptions", palette: palette) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(AerL10n.string("aer skips save prompts on these sites."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.subtle)
                    if exceptions.wrappedValue.isEmpty {
                        Text(AerL10n.string("No sites excluded")).font(.system(size: 12))
                            .foregroundStyle(palette.subtle)
                    } else {
                        ForEach(exceptions.wrappedValue, id: \.self) { origin in
                            HStack {
                                Text(origin).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button {
                                    exceptions.wrappedValue.removeAll { $0 == origin }
                                } label: {
                                    Image(systemName: "minus.circle").frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .help(AerL10n.format("Allow password save prompts for %@", origin))
                                .accessibilityLabel(AerL10n.format("Allow password save prompts for %@", origin))
                                .accessibilityIdentifier("aer-password-allow-saving")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .disabled(model.needsStorageRecovery)
            }
            .id("password-save-exceptions")
        }
        .sheet(isPresented: $showsSavedLogins) {
            SettingsPasswordsView(manager: model.passwords, palette: palette)
        }
    }

    private var tabsSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Window layout", palette: palette) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        settingIcon("rectangle.split.3x1")
                        Text(AerL10n.language == "ru" ? AerL10n.string("Tab position (short)") : AerL10n.string("Tab position"))
                            .font(.system(size: 14)).fixedSize()
                        Spacer(minLength: 4)
                        tabPositionPicker.fixedSize()
                    }
                    tabPositionPicker
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .inspectTabsLayout("settings-tab-position-row")
                .id("tab-layout")
                if showsOption("icon-side", when: model.preferences.appearance.tabLayout == .icons) {
                    rule
                    settingRow(AerL10n.string("Icon sidebar position"), symbol: "sidebar.left",
                               anchor: "icon-side") {
                        Picker(AerL10n.string("Icon sidebar position"), selection: preferenceBinding(\.appearance.iconsOnRight)) {
                            Text(AerL10n.string("Left")).tag(false)
                            Text(AerL10n.string("Right")).tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("aer-settings-icon-side")
                        .inspectTabsLayout("settings-icon-side")
                    }
                }
                rule
                settingRow(AerL10n.string("Tab density"), symbol: "rectangle.compress.vertical",
                           detail: AerL10n.string("Choose the height of tabs in the top bar and sidebar."), anchor: "tab-density") {
                    Picker(AerL10n.string("Tab density"), selection: preferenceBinding(\.appearance.tabDensity)) {
                        Text(AerL10n.string("Standard density")).tag(TabDensity.standard)
                        Text(AerL10n.string("Compact density")).tag(TabDensity.compact)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("aer-settings-tab-density")
                }
                rule
                settingRow(AerL10n.string("Tab icons"), symbol: "globe", detail: AerL10n.string("Choose what appears on open and pinned tabs."), anchor: "tab-icons") {
                    Picker(AerL10n.string("Tab icons"), selection: preferenceBinding(\.appearance.showSiteIcons)) {
                        Text(AerL10n.string("Site icons")).tag(true)
                        Text(AerL10n.string("Letters")).tag(false)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("aer-settings-tab-icons")
                }
            }
            if showsSidebarSettings {
                sidebarSettings.transition(.opacity.combined(with: .offset(y: -6)))
            }
            tabBehaviorSettings
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
            trackpadGesturesSettings
            #endif
            advancedTabDisclosure
            if advancedTabsExpanded {
                advancedTabSettings
                    .transition(.opacity.combined(with: .offset(y: -8)))
            }
        }
        .animation(animationsEnabled ? .smooth(duration: 0.24) : nil, value: model.preferences.appearance.tabLayout)
        .animation(animationsEnabled ? .smooth(duration: 0.22) : nil, value: model.preferences.appearance.sidebar.autoHide)
        .animation(animationsEnabled ? .smooth(duration: 0.22) : nil, value: model.preferences.appearance.sidebar.material)
    }

    private var showsSidebarSettings: Bool {
        if model.preferences.appearance.tabLayout.hasResizableSidebar { return true }
        guard let anchor = searchDestination?.anchor else { return false }
        return anchor.hasPrefix("sidebar-")
    }

    private var sidebarSettings: some View {
        let style = model.preferences.appearance.sidebar
        let enabled = model.preferences.appearance.tabLayout.hasResizableSidebar
        let status = !enabled ? "Choose Left or Right to use sidebar settings." :
            (reduceTransparency ? "Reduce Transparency is enabled in macOS." : nil)
        return SettingsGroup("Sidebar", palette: palette) {
            settingRow(AerL10n.string("Window material"), symbol: "square.stack.3d.up",
                       status: status.map { AerL10n.string($0) }, anchor: "sidebar-material") {
                Picker(AerL10n.string("Window material"), selection: preferenceBinding(\.appearance.sidebar.material)) {
                    ForEach(SidebarMaterial.allCases, id: \.self) { Text(AerL10n.string($0.title)).tag($0) }
                }
                .labelsHidden()
                .accessibilityIdentifier("aer-settings-sidebar-material")
                .inspectTabsLayout("settings-sidebar-material")
            }
            if showsOption("sidebar-transparency", when: style.material != .standard) {
                rule
                settingRow(AerL10n.string("Sidebar transparency"), symbol: "circle.lefthalf.filled", anchor: "sidebar-transparency") {
                    SettingsValueSlider(value: preferenceBinding(\.appearance.sidebar.intensity), maximum: 100, step: 5,
                                  title: "Sidebar transparency", id: "sidebar-transparency")
                        .disabled(reduceTransparency || style.material == .standard)
                }
            }
            rule
            appearanceToggle("Auto-hide sidebar", symbol: "sidebar.left",
                             detail: "Move the pointer near the window edge or press ⌥⌘S to show tabs over the page.",
                             key: \.sidebar.autoHide, id: "sidebar-auto-hide")
            if showsOption("sidebar-reveal", when: style.autoHide) {
                rule
                settingRow(AerL10n.string("Reveal delay"), symbol: "timer", anchor: "sidebar-reveal") {
                    SettingsValueSlider(value: preferenceBinding(\.appearance.sidebar.revealDelay), maximum: 1000,
                                  step: 50, title: "Reveal delay", id: "sidebar-reveal")
                }
            }
            if showsOption("sidebar-hide", when: style.autoHide) {
                rule
                settingRow(AerL10n.string("Hide delay"), symbol: "timer", anchor: "sidebar-hide") {
                    SettingsValueSlider(value: preferenceBinding(\.appearance.sidebar.hideDelay), maximum: 2000,
                                  step: 50, title: "Hide delay", id: "sidebar-hide")
                }
            }
        }
        .disabled(!enabled)
    }

    private var advancedTabDisclosure: some View {
        let interval = model.preferences.appearance.tabAutoCloseInterval
        return Button {
            withAnimation(animationsEnabled ? .smooth(duration: 0.24) : nil) {
                advancedTabsExpanded.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                settingIcon("slider.horizontal.3")
                VStack(alignment: .leading, spacing: 3) {
                    Text(AerL10n.string("Advanced")).font(.system(size: 14, weight: .medium))
                    Text(interval == .never ? AerL10n.string(model.preferences.appearance.tabLayout.hasResizableSidebar
                         ? "Indicators, sleep and automatic closing" : "Toolbar, indicators, sleep and automatic closing")
                         : AerL10n.format("Close unused tabs · %@", AerL10n.string(interval.titleKey)))
                        .font(.system(size: 12)).foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.subtle)
                    .rotationEffect(.degrees(advancedTabsExpanded ? 90 : 0))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(palette.shade, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(AerL10n.string(advancedTabsExpanded ? "Expanded" : "Collapsed"))
        .accessibilityIdentifier("aer-settings-tabs-advanced")
        .inspectTabsLayout("settings-tabs-advanced")
        .id("tabs-advanced")
    }

    private func showsOption(_ anchor: String, when applicable: Bool) -> Bool {
        applicable || searchDestination?.anchor == anchor
    }

    private var advancedTabSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !model.preferences.appearance.tabLayout.hasResizableSidebar || searchDestination?.anchor == "always-show-tabs" {
                toolbarSettings
            }
            SettingsGroup("Tab indicators", palette: palette) {
                appearanceToggle("Show reading progress", symbol: "text.alignleft",
                                 detail: "Fill the active tab as you scroll down the page.",
                                 key: \.showReadingProgress, id: "reading-progress")
                rule
                appearanceToggle("Show tab numbers while holding ⌘", symbol: "number",
                                 detail: "Hold ⌘ to see shortcuts such as ⌘2 for the second tab.",
                                 key: \.showTabNumbers, id: "show-tab-numbers")
                if showsOption("active-tab-domain", when: model.preferences.appearance.tabLayout != .icons) {
                    rule
                    appearanceToggle("Show domain on active tab", symbol: "globe",
                                     detail: "Shows the site domain. Hover over the tab to see the page title.",
                                     key: \.showActiveTabDomain, id: "active-tab-domain")
                }
                rule
                appearanceToggle("Show unread count on pinned tabs", symbol: "number",
                                 detail: "Show a badge when the page title starts with a count such as (3).",
                                 key: \.showPinnedUnreadCount, id: "pinned-unread-count")
            }
            SettingsGroup("Tab behavior", palette: palette) {
                appearanceToggle("Load background tabs on selection", symbol: "hourglass",
                                 detail: "⌘-click opens a tab immediately. The page loads when you select it.",
                                 key: \.loadBackgroundTabsOnSelection, id: "load-background-tabs-on-selection")
                rule
                settingRow(AerL10n.string("Open a new tab when closing the last regular tab"), symbol: "rectangle.on.rectangle",
                           detail: AerL10n.string(model.preferences.appearance.tabBehavior.newTabAfterLast
                               ? "If only pinned tabs remain, open a new tab."
                               : "If only pinned tabs remain, switch to a pinned tab."), anchor: "new-tab-after-last") {
                    Toggle(AerL10n.string("Open a new tab when closing the last regular tab"),
                           isOn: preferenceBinding(\.appearance.tabBehavior.newTabAfterLast))
                        .labelsHidden()
                        .accessibilityIdentifier("aer-settings-new-tab-after-last")
                }
            }
            tabSleepSettings
        }
    }

    private var toolbarSettings: some View {
        SettingsGroup("Toolbar", palette: palette) {
            if !model.preferences.appearance.tabLayout.hasResizableSidebar {
                appearanceToggle("Navigation buttons on the left", symbol: "arrow.left.arrow.right",
                                 detail: "Place Back, Forward and Reload next to the window buttons.",
                                 key: \.navigationOnLeft, id: "navigation-left")
            }
            let usesTopLayout = model.preferences.appearance.tabLayout == .top
            if showsOption("always-show-tabs", when: usesTopLayout) {
                if !model.preferences.appearance.tabLayout.hasResizableSidebar { rule }
                appearanceToggle("Always show the top tab bar", symbol: "rectangle.on.rectangle",
                                 detail: usesTopLayout ? "Keep the top tab strip visible with a single tab."
                                                       : "Applies when tabs are at the top.",
                                 key: \.alwaysShowTabs, id: "always-show-tabs")
            }
            if !model.preferences.appearance.tabLayout.hasResizableSidebar {
                rule
                settingRow(AerL10n.string("Soften the toolbar edge"), symbol: "rectangle.bottomthird.inset.filled",
                           detail: AerL10n.string("Blend the page into the lower edge of the toolbar. Adaptive Liquid Glass extends this effect across the entire toolbar."),
                           anchor: "soften-toolbar-edge") {
                    Toggle(AerL10n.string("Soften the toolbar edge"), isOn: $softensToolbarEdge)
                        .labelsHidden()
                        .accessibilityIdentifier("aer-settings-soften-toolbar-edge")
                }
            }
        }
    }

    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    private var trackpadGesturesSettings: some View {
        SettingsGroup("Tab Overview", palette: palette) {
            settingRow(AerL10n.string("Trackpad gestures"), symbol: "hand.point.up.left",
                       detail: AerL10n.string("Pinch to open Tab Overview. Spread two fingers to return."),
                       anchor: "trackpad-gestures") {
                Toggle(AerL10n.string("Trackpad gestures"), isOn: Binding(
                    get: { overviewGestureScope != .disabled },
                    set: { overviewGestureScope = $0 ? .window : .disabled }
                ))
                .labelsHidden()
                .accessibilityIdentifier("aer-settings-overview-gestures")
            }
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
            rule
            settingRow(AerL10n.string("Tab strip settings"), symbol: "rectangle.split.3x1",
                       detail: AerL10n.string("Hide the strip and keep switching tabs in Tab Overview."),
                       anchor: "overview-tab-strip-settings") {
                Button(AerL10n.string("Open setting")) {
                    reveal(SettingsSearchIndex.tabStripVisibility)
                }
                .controlSize(.small)
                .disabled(writingImport)
                .accessibilityIdentifier("aer-settings-overview-tab-strip-link")
                .inspectTabsLayout("settings-overview-tab-strip-link")
            }
            #endif
            if overviewGestureScope != .disabled {
                rule
                settingRow(AerL10n.string("Overview shortcut"), symbol: "keyboard",
                           detail: AerL10n.string("Opens Tab Overview even when trackpad gestures are off."),
                           anchor: "tab-overview-shortcut") {
                    KeyboardShortcutsView(palette: palette, overrides: preferenceBinding(\.appearance.shortcutOverrides),
                                          canEdit: !model.isPrivate && !model.needsStorageRecovery,
                                          onlyShortcutID: AerKeyboardShortcuts.tabOverviewID)
                }
            }
        }
    }
    #endif

    private var tabSleepSettings: some View {
        SettingsGroup("Sleep and automatic closing", palette: palette) {
            settingRow(AerL10n.string("Put inactive tabs to sleep"), symbol: "moon.zzz",
                       detail: AerL10n.string("Sleeping tabs free memory and wake when you select them."), anchor: "tab-sleep-interval") {
                Picker(AerL10n.string("Put inactive tabs to sleep"), selection: preferenceBinding(\.appearance.tabSleepInterval)) {
                    Text(AerL10n.format("%d minutes", 5)).tag(TabSleepInterval.fiveMinutes)
                    Text(AerL10n.format("%d minutes", 15)).tag(TabSleepInterval.fifteenMinutes)
                    Text(AerL10n.format("%d minutes", 30)).tag(TabSleepInterval.thirtyMinutes)
                    Text(AerL10n.string("1 hour")).tag(TabSleepInterval.oneHour)
                    Text(AerL10n.string("2 hours")).tag(TabSleepInterval.twoHours)
                    Text(AerL10n.string("Never")).tag(TabSleepInterval.never)
                }
                .labelsHidden()
                .accessibilityIdentifier("aer-settings-tab-sleep-interval")
            }
            if showsOption("dim-sleeping-tabs", when: model.preferences.appearance.tabSleepInterval != .never) {
                rule
                appearanceToggle("Dim sleeping tabs", symbol: "moon",
                                 detail: "Dim the icon and title until the tab wakes.",
                                 key: \.dimSleepingTabs, id: "dim-sleeping-tabs")
            }
            if !model.isPrivate {
                rule
                settingRow(AerL10n.string("Close unused tabs"), symbol: "timer",
                           detail: AerL10n.string("Counts from the current launch. Reopen closed tabs from the File menu."),
                           anchor: "tab-auto-close-interval") {
                    Picker(AerL10n.string("Close unused tabs"), selection: preferenceBinding(\.appearance.tabAutoCloseInterval)) {
                        ForEach(TabAutoCloseInterval.allCases, id: \.self) { interval in
                            Text(AerL10n.string(interval.titleKey)).tag(interval)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("aer-settings-tab-auto-close-interval")
                }
            }
            rule
            VStack(alignment: .leading, spacing: 9) {
                Text(AerL10n.string("Sites that stay awake")).font(.system(size: 13, weight: .medium))
                Text(AerL10n.string("These exceptions apply only to automatic sleep and closing."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                HStack {
                    TextField(AerL10n.string("Website address"), text: $sleepSiteDraft, prompt: Text("example.com"))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addSleepSite)
                        .onChange(of: sleepSiteDraft) { _, _ in sleepSiteError = false }
                        .accessibilityIdentifier("aer-settings-tab-sleep-site")
                    Button(AerL10n.string("Add website"), action: addSleepSite)
                        .disabled(sleepSiteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if sleepSiteError {
                    Text(AerL10n.string("Could not add this website. Check the address and try again."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.subtle)
                }
                ForEach(model.preferences.appearance.tabSleepExceptions, id: \.self) { site in
                    let host = String(site.dropFirst("https://".count))
                    HStack {
                        Text(host).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button {
                            model.setTabSleepException(site, keepsAwake: false)
                        } label: {
                            Image(systemName: "xmark.circle").foregroundStyle(palette.subtle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AerL10n.format("Remove %@ from sleep exceptions", host))
                    }
                    .font(.system(size: 12))
                }
            }
            .disabled(!model.canManageWebsites)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .id("tab-sleep-exceptions")
        }
    }

    private func addSleepSite() {
        guard !sleepSiteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if model.addTabSleepException(sleepSiteDraft) {
            sleepSiteDraft = ""
            sleepSiteError = false
        } else {
            sleepSiteError = true
        }
    }

    private var tabBehaviorSettings: some View {
        SettingsGroup("Tab behavior", palette: palette) {
            settingRow(AerL10n.string("New tab position"), symbol: "plus.square",
                       detail: AerL10n.format("Applies to %@ and links opened in new tabs. Pinned tabs stay first.", shortcutKeys("new-page")), anchor: "new-tab-position") {
                Picker(AerL10n.string("New tab position"), selection: preferenceBinding(\.appearance.tabBehavior.newTabPosition)) {
                    Text(AerL10n.string("At the end")).tag(TabBehavior.Position.end)
                    Text(AerL10n.string("After the current tab")).tag(TabBehavior.Position.afterCurrent)
                    Text(AerL10n.string("At the beginning")).tag(TabBehavior.Position.beginning)
                }
                .labelsHidden()
                .accessibilityIdentifier("aer-settings-new-tab-position")
            }
            rule
            settingRow(AerL10n.string("After closing the active tab"), symbol: "arrow.uturn.backward",
                       detail: AerL10n.string("Choose which tab to show in the current space."), anchor: "close-tab-selection") {
                Picker(AerL10n.string("After closing the active tab"), selection: preferenceBinding(\.appearance.tabBehavior.closeSelection)) {
                    Text(AerL10n.string("Adjacent tab")).tag(TabBehavior.CloseSelection.adjacent)
                    Text(AerL10n.string("Last viewed tab")).tag(TabBehavior.CloseSelection.recent)
                }
                .labelsHidden()
                .accessibilityIdentifier("aer-settings-close-tab-selection")
            }
        }
    }

    private func appearanceToggle(_ title: String, symbol: String, detail: String,
                                  key: WritableKeyPath<BrowserAppearance, Bool>, id: String, disabled: Bool = false) -> some View {
        settingRow(AerL10n.string(title), symbol: symbol, detail: AerL10n.string(detail), anchor: id) {
            Toggle(AerL10n.string(title), isOn: preferenceBinding((\Preferences.appearance).appending(path: key)))
                .labelsHidden()
                .disabled(disabled)
                .accessibilityIdentifier("aer-settings-\(id)")
                .inspectTabsLayout("settings-\(id)")
        }
    }

    private var tabPositionPicker: some View {
        let selection = Binding(get: { model.preferences.appearance.tabLayout }, set: { layout in
            var preferences = model.preferences
            preferences.appearance.selectTabLayout(layout)
            model.updatePreferences(preferences)
        })
        return Picker(AerL10n.string("Tab position"), selection: selection) {
            ForEach(TabLayout.allCases) { layout in
                Text(tabLayoutTitle(layout)).tag(layout)
                    .accessibilityIdentifier("aer-settings-tab-layout-\(layout.rawValue)")
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .accessibilityIdentifier("aer-settings-tab-layout")
        .inspectTabsLayout("settings-tab-layout")
    }

    private func tabLayoutTitle(_ layout: TabLayout) -> String {
        switch layout {
        case .top: return AerL10n.string("Top")
        case .left: return AerL10n.string("Left")
        case .right: return AerL10n.string("Right")
        case .icons: return AerL10n.language == "ru" ? AerL10n.string("Tab icons (short)") : AerL10n.string("Icons only")
        }
    }

    private var glassStrengthDetail: String {
        if reduceTransparency { return "Reduce Transparency in macOS turns off glass." }
        return "Adjust glass on the toolbar, top tab row, and search field. At 0%, glass is off."
    }

    private var glassSettings: some View {
        SettingsGroup("Liquid Glass", palette: palette) {
            settingRow(AerL10n.string("Glass style"), symbol: "square.on.square", anchor: "glass-style") {
                GlassStylePicker(frosted: preferenceBinding(\.appearance.frostedGlass),
                                 palette: palette, animated: animationsEnabled)
                    .disabled(reduceTransparency || glassStrength == 0)
                    .accessibilityIdentifier("aer-settings-glass-style")
                    .inspectTabsLayout("settings-glass-style")
            }
            rule
            settingRow(AerL10n.string("Glass intensity"), symbol: "slider.horizontal.3",
                       detail: reduceTransparency ? nil : AerL10n.string(glassStrengthDetail),
                       status: reduceTransparency ? AerL10n.string(glassStrengthDetail) : nil, anchor: "glass-strength") {
                HStack(spacing: 10) {
                    SettingsSliderTrack(value: Binding(get: { glassStrength }, set: { value in
                        if glassStrengthDraft != nil {
                            glassStrengthDraft = value
                        } else {
                            preferenceBinding(\.appearance.glassStrength).wrappedValue = Int(value)
                        }
                    }), maximum: 100, step: 5) { editing in
                        if editing {
                            glassStrengthDraft = glassStrength
                        } else if let draft = glassStrengthDraft {
                            preferenceBinding(\.appearance.glassStrength).wrappedValue = Int(draft)
                            glassStrengthDraft = nil
                        }
                    }
                    .frame(width: 138)
                    .disabled(reduceTransparency)
                    .accessibilityLabel(AerL10n.string("Glass intensity"))
                    .accessibilityIdentifier("aer-settings-glass-strength")
                    .inspectTabsLayout("settings-glass-strength")
                    Text("\(Int(glassStrength))%")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(palette.subtle)
                        .frame(width: 36, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            rule
            if !model.isPrivate {
                appearanceToggle("Adaptive Liquid Glass", symbol: "paintpalette",
                                 detail: "Blend site colors with the background behind the window.",
                                 key: \.adaptiveGlass, id: "adaptive-glass",
                                 disabled: reduceTransparency || glassStrength == 0)
                rule
                settingRow(AerL10n.string("Wallpaper transparency"), symbol: "photo", anchor: "wallpaper-transparency") {
                    let transparency = Binding(get: { model.homePreferences.wallpaperTransparency },
                                               set: { preferenceBinding(\.wallpaperTransparency).wrappedValue = $0 })
                    SettingsValueSlider(value: transparency, maximum: 100, step: 5,
                                        title: "Wallpaper transparency", id: "wallpaper-transparency", compactValue: true,
                                        preview: { model.homeColorPreview.transparencyDraft = $0 })
                        .disabled(reduceTransparency)
                }
                rule
            }
            appearanceToggle("Glass in Settings", symbol: "gearshape",
                             detail: "Apply glass to the settings sidebar and search.",
                             key: \.settingsGlass, id: "settings-glass")
            rule
            glassPreview
                .animation(animationsEnabled ? AerGlass.transition : nil, value: glass.frosted)
        }
        .disabled(model.needsStorageRecovery)
    }

    private var glassPreview: some View {
        let image = model.customHomeImage
        let background = selectedHomeBackground == .none || (selectedHomeBackground == .custom && image == nil) ? .coast : selectedHomeBackground
        return VStack(spacing: 10) {
            HStack(spacing: 16) {
                glassPreviewSurface("Toolbar", symbol: "arrow.left")
                glassPreviewSurface("Search field", symbol: "magnifyingglass")
            }
            TabRowPreview(palette: palette, glass: glass)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 124)
        .padding(.horizontal, 12)
        .background {
            wallpaper(background, image: image)
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16,
                                                  style: .continuous))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func glassPreviewSurface(_ title: String, symbol: String) -> some View {
        let showsGlass = !reduceTransparency && glassStrength > 0
        return Label(AerL10n.string(title), systemImage: symbol)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background {
                if !showsGlass { Capsule().fill(palette.floating) }
            }
            .modifier(ToolbarGlassSurface(enabled: showsGlass, glass: glass, palette: palette))
    }

    private var homeWallpaperSettings: some View {
        let shared = WallpaperArtwork(selection: wallpaperSelection, onRight: wallpaperRight)
        let individual = model.usesSpaceWallpaper
            ? Binding(get: { model.spaceArtwork ?? shared }, set: { model.setSpaceArtwork($0) }) : nil
        let colors = AppBrand.wallpaper(model.spaceArtwork?.selection ?? shared.selection, icon: appIconName).palette
        let presets = HomeBackground.presets(for: colors)
        let active = selectedHomeBackground.displayed(for: colors)
        return VStack(spacing: 24) {
            SettingsGroup("Start page background", palette: palette) {
                if !model.isPrivate, model.hasCustomSpaces || model.usesSpaceWallpaper,
                   let space = model.previewSpaces.first(where: { $0.id == model.previewSpaceID }) {
                    WallpaperScopePicker(space: space, individual: model.usesSpaceWallpaper,
                                         palette: palette, animated: animationsEnabled,
                                         select: { model.setUsesSpaceWallpaper($0, sharedArtwork: shared) })
                        .padding(14)
                        .disabled(!model.canManageSpaces)
                        .id("space-wallpaper")
                    rule
                }
                HStack(spacing: 12) {
                    ForEach(presets) { background in
                        let title = colors == .silver && background == .opal ? AerL10n.string(colors.title) : background.title
                        backgroundTile(background, title: title, selected: active == background,
                                       previewHeight: presets.count == 1 ? 100 : 70) {
                            if active != background { model.selectHomeBackground(background) }
                        }
                    }
                }
                .padding(14)
                rule
                WallpaperBirdPicker(animated: animationsEnabled, individual: individual,
                                    fixedBirdOnRight: model.preferences.appearance.fixedBirdOnRight)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
            }
            .id("home-background")

            SettingsGroup("Color and gradient", palette: palette) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach([HomeBackground.solid, .gradient]) { background in
                            backgroundTile(background, title: background.title, selected: selectedHomeBackground == background) {
                                model.selectHomeBackground(background)
                            }
                            .inspectTabsLayout("home-color-mode-\(background.rawValue)")
                        }
                    }
                    homeColorControls
                }
                .padding(14)
            }
            .id("home-colors")

            SettingsGroup("My wallpapers", palette: palette) {
                VStack(alignment: .leading, spacing: 14) {
                    LazyVGrid(columns: wallpaperColumns, alignment: .leading, spacing: 14) {
                        Button(action: chooseHomeWallpaper) {
                            VStack(alignment: .leading, spacing: 7) {
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(palette.ink.opacity(0.035))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 9)
                                            .strokeBorder(palette.rule, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                        Image(systemName: "plus").font(.system(size: 18, weight: .medium))
                                            .foregroundStyle(palette.subtle)
                                    }
                                    .frame(height: 70)
                                Text(AerL10n.string("Add wallpaper…")).font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AerL10n.string("Add wallpaper…"))
                        .accessibilityIdentifier("aer-home-background-import")
                        .disabled(importingWallpaper)

                        ForEach(Array(model.homeWallpapers.enumerated()), id: \.element.id) { index, image in
                            let title = AerL10n.format(image.videoURL == nil ? "Wallpaper %d" : "Video %d", index + 1)
                            let selected = selectedHomeBackground == .custom && model.selectedHomeWallpaper?.url == image.url
                            backgroundTile(.custom, title: title, image: image.thumbnail, selected: selected,
                                           identifier: "aer-home-wallpaper-\(index)") {
                                updateHomeWallpaper { try model.selectHomeWallpaper(image.id) }
                            }
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    updateHomeWallpaper { try model.removeHomeWallpaper(image.id) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11, weight: .medium))
                                        .frame(width: 24, height: 24)
                                        .foregroundStyle(palette.ink)
                                        .background(palette.floating, in: Circle())
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .padding(6)
                                .help(AerL10n.string("Remove wallpaper"))
                                .accessibilityLabel(AerL10n.format("Remove %@", title))
                                .accessibilityIdentifier("aer-home-wallpaper-remove-\(index)")
                            }
                        }
                    }
                    if importingWallpaper {
                        ProgressView(AerL10n.string("Importing video…")).controlSize(.small)
                    }
                    Text(AerL10n.string("Images and GIFs up to 50 MB · MP4 and MOV up to 500 MB"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                    if selectedHomeBackground == .custom, let wallpaper = model.selectedHomeWallpaper {
                        HStack {
                            Text(AerL10n.string("Wallpaper zoom"))
                            Spacer(minLength: 8)
                            SettingsSliderTrack(value: Binding(get: { Double(wallpaper.zoom) }, set: { value in
                                updateHomeWallpaper { try model.setHomeWallpaperZoom(Int(value), for: wallpaper.url) }
                            }), minimum: 100, maximum: 200, step: 5) { _ in }
                            .frame(width: 138)
                            .accessibilityLabel(AerL10n.string("Wallpaper zoom"))
                            .accessibilityValue("\(wallpaper.zoom)%")
                            .accessibilityIdentifier("aer-settings-wallpaper-zoom")
                            .inspectTabsLayout("settings-wallpaper-zoom")
                            Text("\(wallpaper.zoom)%").font(.system(size: 12).monospacedDigit())
                                .frame(width: 36, alignment: .trailing).accessibilityHidden(true)
                        }
                        .id(wallpaper.url)
                    }
                    if let homeImageError {
                        Text(AerL10n.string(homeImageError))
                            .foregroundStyle(.red).font(.system(size: 12))
                    }
                }
                .padding(14)
                if showsOption("home-photo-sidebar-style", when: sidebarHasPhoto && model.preferences.appearance.tabLayout.isVertical && !reduceTransparency) {
                    rule
                    settingRow(AerL10n.string("Sidebar on custom wallpapers"), symbol: "sidebar.left",
                               detail: AerL10n.string("Applies to the left, right, and icons-only layouts."),
                               anchor: "home-photo-sidebar-style") {
                        Picker(AerL10n.string("Sidebar on custom wallpapers"),
                               selection: preferenceBinding(\.appearance.homePhotoSidebarLiquidGlass)) {
                            Text(AerL10n.string("Transparent")).tag(false)
                            Text("Liquid Glass").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("aer-settings-home-photo-sidebar-style")
                        .inspectTabsLayout("settings-home-photo-sidebar-style")
                    }
                }
            }
            .id("home-wallpapers")
        }
        .disabled(model.needsStorageRecovery)
    }

    private var wallpaperColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 115, maximum: 145), spacing: 12)]
    }

    private func backgroundTile(_ background: HomeBackground, title: String, image: NSImage? = nil,
                                selected: Bool, identifier: String? = nil, previewHeight: CGFloat = 70,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                withHomePreview(background) { colors in
                    wallpaperSurface(background, image: image, colors: colors)
                        .frame(height: previewHeight)
                        .overlay {
                            VStack(spacing: 5) {
                                Text(verbatim: "aer.").font(.system(size: 16, weight: .semibold)).tracking(-0.7)
                                    .opacity(model.preferences.appearance.showHomeLogo ? 1 : 0)
                                    .accessibilityHidden(!model.preferences.appearance.showHomeLogo)
                                Capsule().fill(.foreground.opacity(0.14))
                                    .overlay(Capsule().strokeBorder(.foreground.opacity(0.38), lineWidth: 0.7))
                                    .frame(width: 54, height: 8)
                            }
                            .foregroundStyle(homeBackgroundPreviewInk(background, colors: colors))
                            .shadow(color: background == .custom ? Color.black.opacity(0.55) : .clear, radius: 3)
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(palette.rule)
                    if selected {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.accent, lineWidth: 1.5).padding(-3)
                    }
                }
                HStack(spacing: 5) {
                    Text(title).lineLimit(1)
                    if selected { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(palette.accent) }
                }
                .font(.system(size: 12, weight: selected ? .medium : .regular))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(AerL10n.string(selected ? "Selected" : "Not selected"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier ?? "aer-home-background-\(background.rawValue)")
    }

    private func updateHomeWallpaper(_ action: () throws -> Void) {
        do { try action(); homeImageError = nil }
        catch { homeImageError = (error as? CoreStoreError)?.message ?? "Could not remove this wallpaper." }
    }

    private func homeBackgroundPreviewInk(_ background: HomeBackground, colors: HomeBackgroundColors) -> Color {
        if background == .custom { return .white }
        guard let scheme = background.colorScheme(for: colors, at: 0.5) else { return palette.ink }
        return AerPalette(scheme, neutral: true).ink
    }

    @ViewBuilder private var homeColorControls: some View {
        if selectedHomeBackground.colorMode != .preset {
            withHomePreview(selectedHomeBackground) { _ in
                HomeBackgroundColorEditor(colors: Binding(get: { model.displayedHomeColors }, set: { model.previewHomeColors($0) }),
                                          palette: palette,
                                          animates: model.preferences.appearance.interfaceAnimations && !reduceMotion,
                                          commit: model.commitHomeColors)
            }
            .id(selectedHomeBackground)
        }
    }

    private func chooseHomeWallpaper() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            if ["mp4", "mov", "gif"].contains(url.pathExtension.lowercased()) {
                importingWallpaper = true
                homeImageError = nil
                Task { @MainActor in
                    defer { importingWallpaper = false }
                    do { try await model.importHomeVideo(url) }
                    catch { homeImageError = "Could not import this video." }
                }
                return
            }
            do { try model.importHomeImage(url); homeImageError = nil }
            catch { homeImageError = "Could not import this image." }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !model.isPrivate {
                withHomePreview(selectedHomeBackground) { colors in
                    SettingsHomePreview(model: model, navigation: navigation, colors: colors, palette: palette,
                                        animated: animationsEnabled, logo: preferenceBinding(\.appearance.showHomeLogo),
                                        settingsButton: preferenceBinding(\.appearance.showHomeSettingsButton), showGear: homeGearAvailable,
                                        visibility: homeItemVisibility)
                }
                .disabled(model.needsStorageRecovery)
            }
            SettingsGroup("Web search", palette: palette) {
                settingRow(AerText.searchEngine, symbol: "magnifyingglass", detail: AerL10n.string("Choose where searches are sent."), anchor: "search-engine") {
                    Picker(AerText.searchEngine, selection: preferenceBinding(\.searchEngine)) {
                        ForEach(SearchEngine.allCases) { engine in
                            Text(engine.displayName).tag(engine.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 132)
                    .accessibilityIdentifier("aer-settings-search-engine")
                }
            }
            if model.isPrivate {
                rule
                Text(AerL10n.string("Changes apply to this private window."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
            } else {
                homeControls
                SettingsGroup("Search field", palette: palette) {
                    appearanceToggle("Always show the address bar", symbol: "text.cursor",
                                     detail: "Keep the full address visible and editable on websites.",
                                     key: \.alwaysShowAddressBar, id: "always-show-address-bar")
                    rule
                    appearanceToggle("Animate search field movement", symbol: "arrow.up.and.down",
                                     detail: "Move the field smoothly between the page and the toolbar.",
                                     key: \.animateSearchField, id: "search-field-motion")
                }
            }
        }
    }

    private var homeGearAvailable: Bool {
        !model.preferences.appearance.showHomeLogo && !model.hasInstalledExtensions &&
            !HomeChromeItem.available(hasCustomSpaces: model.hasCustomSpaces).contains { homeItemVisibility($0).wrappedValue }
    }

    private var homeControls: some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        return VStack(alignment: .leading, spacing: 0) {
            homeControlsHeader
            rule
            HStack(spacing: 10) {
                Text(AerL10n.string("Open Settings when the browser menu is hidden"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                Text(shortcutKeys("settings"))
                    .font(.system(size: 12, weight: .medium).monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(palette.shade, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(palette.rule))
                    .fixedSize()
                Spacer(minLength: 0)
                if navigation.canUndoHomeVisibility {
                    Button(AerL10n.string("Undo visibility change")) {
                        navigation.undoHomeVisibility(in: model)
                    }
                    .controlSize(.small)
                    .disabled(model.needsStorageRecovery)
                    .accessibilityIdentifier("aer-settings-home-visibility-undo")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            if homeControlsExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    rule
                    homeControlToggle("Show the aer. logo", isOn: preferenceBinding(\.appearance.showHomeLogo), anchor: "home-logo")
                    ForEach(HomeChromeItem.available(hasCustomSpaces: model.hasCustomSpaces)) { item in
                        rule
                        homeControlToggle(item.titleKey, isOn: homeItemVisibility(item), anchor: "home-\(item.rawValue)",
                                          invalidatesUndo: false)
                    }
                    if showsOption("home-settings-button", when: homeGearAvailable) {
                        rule
                        homeControlToggle("Settings button when new tab controls are hidden",
                                          isOn: preferenceBinding(\.appearance.showHomeSettingsButton),
                                          anchor: "home-settings-button", invalidatesUndo: false)
                    }
                    rule
                    homeControlToggle("Site information button in the address bar",
                                      isOn: preferenceBinding(\.appearance.showSiteInformationInAddress),
                                      anchor: "address-site-information", invalidatesUndo: false)
                }
                .disabled(model.needsStorageRecovery)
            }
        }
        .background(palette.floating, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(palette.rule).allowsHitTesting(false))
        .id("home-controls")
    }

    private var homeControlsHeader: some View {
        HStack(spacing: 8) {
            Button {
                homeControlsExpanded.toggle()
            } label: {
                HStack(spacing: 10) {
                    settingIcon("slider.horizontal.3")
                    Text(AerL10n.string("Browser controls"))
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    HStack(spacing: 7) {
                        Text(AerL10n.string(homeControlsExpanded ? "Hide options" : "Show options"))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(homeControlsExpanded ? 180 : 0))
                            .animation(animationsEnabled ? .easeOut(duration: 0.15) : nil, value: homeControlsExpanded)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background(palette.floating, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.rule))
                    .accessibilityHidden(true)
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .frame(minHeight: 48)
            }
            .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 10, pressScale: 1))
            .inspectTabsLayout("settings-home-controls-header")
            .accessibilityValue(AerL10n.string(homeControlsExpanded ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier("aer-settings-home-controls")

            Menu(AerL10n.string("Show or hide all")) {
                Button(AerL10n.string("Show all controls")) { navigation.setHomeControlsVisible(true, in: model) }
                Button(AerL10n.string("Hide all controls")) { navigation.setHomeControlsVisible(false, in: model) }
            }
            .fixedSize()
            .padding(.trailing, 14)
            .disabled(model.needsStorageRecovery)
            .accessibilityIdentifier("aer-settings-home-bulk")
        }
        .background(palette.shade.opacity(0.56))
    }

    private func homeControlToggle(_ titleKey: String, isOn: Binding<Bool>, anchor: String,
                                   detail: String? = nil,
                                   invalidatesUndo: Bool = true) -> some View {
        Toggle(isOn: Binding(get: { isOn.wrappedValue }, set: { visible in
            if invalidatesUndo { navigation.discardHomeVisibilityUndo() }
            isOn.wrappedValue = visible
        })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(AerL10n.string(titleKey))
                if let detail {
                    Text(AerL10n.string(detail))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .font(.system(size: 13))
        .inspectTabsLayout("settings-\(anchor)-switch")
        .padding(.horizontal, 14)
        .padding(.vertical, detail == nil ? 0 : 7)
        .frame(minHeight: 34)
        .accessibilityLabel(AerL10n.string(titleKey))
        .accessibilityHint(detail.map { AerL10n.string($0) } ?? "")
        .accessibilityIdentifier("aer-settings-\(anchor)")
        .id(anchor)
    }

    private func homeItemVisibility(_ item: HomeChromeItem) -> Binding<Bool> {
        Binding(get: {
            model.preferences.appearance.isControlVisible(item)
        }, set: { visible in
            navigation.setHomeItemVisible(visible, item: item, in: model)
        })
    }

    private func settingIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14))
            .foregroundStyle(palette.subtle)
            .frame(width: 30, height: 30)
            .background(palette.shade, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    private func settingRow<Control: View>(_ title: String, symbol: String? = nil, detail: String? = nil, status: String? = nil, anchor: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            if let symbol { settingIcon(symbol) }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(title).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                    if let detail { SettingsInfoButton(detail: detail) }
                }
                if let status {
                    Text(status).font(.system(size: 12)).foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(minHeight: 44)
        .id(anchor)
    }

    private var rule: some View {
        Rectangle().fill(palette.rule.opacity(0.72)).frame(height: 0.5).padding(.horizontal, 14).accessibilityHidden(true)
    }

    private func shortcutKeys(_ id: String) -> String {
        AerKeyboardShortcuts.displayKeys(for: id, overrides: model.preferences.appearance.shortcutOverrides)
    }

    private func preferenceBinding<T>(_ keyPath: WritableKeyPath<Preferences, T>) -> Binding<T> {
        Binding(get: { model.preferences[keyPath: keyPath] }, set: { value in
            var preferences = model.preferences
            preferences[keyPath: keyPath] = value
            model.updatePreferences(preferences)
        })
    }

    private func clampPrivateSelection() {
        if model.isPrivate && !sections.contains(navigation.selection) { navigation.selection = .general }
    }
}

/// A stepped SwiftUI Slider draws tick marks on macOS. Snap the value
/// instead, keeping keyboard and accessibility increments in the same units.
private struct SettingsSliderTrack: View {
    @Binding var value: Double
    var minimum: Double = 0
    let maximum, step: Double
    let editingChanged: (Bool) -> Void

    private func set(_ proposed: Double) {
        let snapped = min(maximum, max(minimum, (proposed / step).rounded() * step))
        if value != snapped { value = snapped }
    }

    var body: some View {
        Slider(value: Binding(get: { value }, set: set), in: minimum...maximum, onEditingChanged: editingChanged)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) { press in
                switch press.key {
                case .leftArrow, .downArrow: set(value - step)
                case .rightArrow, .upArrow: set(value + step)
                case .home: set(minimum)
                case .end: set(maximum)
                default: return .ignored
                }
                return .handled
            }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: set(value + step)
                case .decrement: set(value - step)
                @unknown default: break
                }
            }
    }
}

private struct SettingsValueSlider: View {
    @Binding var value: Int
    let maximum, step: Int
    let title, id: String
    var compactValue = false
    var preview: ((Int?) -> Void)? = nil
    @State private var draft: Int?

    var body: some View {
        let number = draft ?? value
        let suffix = maximum == 100 ? "%" : (AerL10n.language == "ru" ? " мс" : " ms")
        HStack(spacing: compactValue ? 10 : 8) {
            SettingsSliderTrack(value: Binding(get: { Double(number) }, set: { newValue in
                if draft != nil {
                    draft = Int(newValue)
                    preview?(draft)
                } else { value = Int(newValue) }
            }), maximum: Double(maximum), step: Double(step)) { editing in
                if editing { draft = value }
                else if let final = draft { value = final; draft = nil; preview?(nil) }
            }
            .frame(width: compactValue ? 138 : 130)
            .inspectTabsLayout("settings-" + id)
            .onDisappear { if draft != nil { draft = nil; preview?(nil) } }
            .accessibilityLabel(AerL10n.string(title))
            .accessibilityValue(String(number) + suffix)
            .accessibilityIdentifier("aer-settings-" + id)
            Text(String(number) + suffix).font(.system(size: 12).monospacedDigit())
                .frame(width: compactValue ? 36 : 60, alignment: .trailing).accessibilityHidden(true)
        }
    }
}

private struct SettingsBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct SettingsInfoButton: View {
    let detail: String
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(detail)
        .accessibilityLabel(detail)
        .popover(isPresented: $presented) {
            Text(detail)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 240, alignment: .leading)
                .padding(14)
        }
    }
}

private struct GlassStylePicker: View {
    @Binding var frosted: Bool
    let palette: AerPalette
    let animated: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 0) {
            option(false, title: "Liquid", symbol: "drop")
            option(true, title: "Frosted", symbol: "snowflake")
        }
        .background {
            GeometryReader { geometry in
                Capsule()
                    .fill(palette.floating)
                    .overlay {
                        Capsule().strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.65), palette.rule.opacity(0.4)],
                                           startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
                    }
                    .shadow(color: palette.shadow, radius: 2, y: 1)
                    .frame(width: geometry.size.width / 2)
                    .offset(x: frosted ? geometry.size.width / 2 : 0)
            }
            .allowsHitTesting(false)
        }
        .padding(3)
        .frame(width: 196)
        .background(palette.ink.opacity(0.065), in: Capsule())
        .overlay(Capsule().strokeBorder(palette.rule.opacity(0.6), lineWidth: 0.5).allowsHitTesting(false))
        .animation(animated ? .spring(duration: 0.35, bounce: 0.16) : nil, value: frosted)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("Glass style"))
    }

    private func option(_ value: Bool, title: String, symbol: String) -> some View {
        let selected = frosted == value
        return Button { if !selected { frosted = value } } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .symbolVariant(selected && !value ? .fill : .none)
                    .rotationEffect(.degrees(value && !selected ? -90 : 0))
                    .scaleEffect(selected ? 1 : 0.88)
                    .keyframeAnimator(initialValue: CGFloat.zero, trigger: selected) { icon, phase in
                        let amount = animated && selected ? phase : 0
                        if value {
                            icon.scaleEffect(1 + 0.24 * amount)
                        } else {
                            // The drop stretches as it falls, then flattens on impact.
                            icon.scaleEffect(x: 1 - 0.19 * amount, y: 1 + 0.25 * amount)
                                .offset(y: -2.8 * amount)
                        }
                    } keyframes: { _ in
                        CubicKeyframe(1, duration: 0.16)
                        CubicKeyframe(value ? -0.28 : -0.78, duration: 0.13)
                        CubicKeyframe(0.22, duration: 0.12)
                        CubicKeyframe(0, duration: 0.13)
                    }
                    .frame(width: 15)
                Text(title)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selected ? palette.ink : palette.subtle)
            .frame(maxWidth: .infinity, minHeight: 26)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(value ? "aer-glass-frosted" : "aer-glass-liquid")
    }
}

private struct WallpaperScopePicker: View {
    let space: BrowserSpace
    let individual: Bool
    let palette: AerPalette
    let animated: Bool
    let select: (Bool) -> Void
    @Namespace private var selection

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                option(false, title: AerL10n.string("Shared wallpaper"))
                option(true, title: AerL10n.format("Only for %@", space.name))
            }
            .padding(3)
            .background(palette.shade, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.rule.opacity(0.7)).allowsHitTesting(false))
            .animation(animated ? .smooth(duration: 0.23) : nil, value: individual)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("Space wallpaper"))

            Text(AerL10n.string(individual
                ? "Switching back to shared resets this space’s wallpaper."
                : "Spaces without their own wallpaper share this background."))
                .font(.system(size: 12))
                .foregroundStyle(palette.subtle)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func option(_ own: Bool, title: String) -> some View {
        let selected = individual == own
        let id = own ? "space-wallpaper-individual" : "space-wallpaper-shared"
        return Button { if !selected { select(own) } } label: {
            HStack(spacing: 7) {
                if own {
                    SpaceMark(symbol: space.symbol, color: space.color, size: 14)
                } else {
                    Image(systemName: "square.stack")
                }
                Text(title).lineLimit(1)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(selected ? palette.ink : palette.subtle)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background {
                if selected {
                    Capsule().fill(palette.floating)
                        .shadow(color: palette.shadow, radius: 3, y: 1)
                        .matchedGeometryEffect(id: "scope", in: selection)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("aer-settings-" + id)
        .inspectTabsLayout("settings-" + id)
    }
}

private struct ThemeSelector: View {
    @Binding var selection: String
    let palette: AerPalette
    let animated: Bool
    private let modes = ["dark", "light", "system"]
    private var width: CGFloat { AerL10n.language == "ru" ? 91 : 72 }

    private var indicator: some View {
        let index = modes.firstIndex(of: selection) ?? 2
        return Capsule()
            .fill(Color(hex: 0x1673DE))
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
            .frame(width: width, height: 30)
            .keyframeAnimator(initialValue: CGFloat(1), trigger: index) { view, stretch in
                view.scaleEffect(x: animated ? stretch : 1, y: animated ? 1 / sqrt(stretch) : 1)
            } keyframes: { _ in
                CubicKeyframe(1.27, duration: 0.20)
                CubicKeyframe(0.95, duration: 0.23)
                CubicKeyframe(1, duration: 0.16)
            }
            .offset(x: CGFloat(index) * width)
            .animation(animated ? .smooth(duration: 0.55, extraBounce: 0.08) : nil, value: index)
            .allowsHitTesting(false)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(modes, id: \.self) { value in
                let selected = selection == value
                Button { selection = value } label: {
                    Text(AerL10n.string(value.capitalized))
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.white : palette.subtle)
                        .animation(animated ? .easeInOut(duration: 0.28) : nil, value: selected)
                        .frame(width: width, height: 30)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("aer-settings-theme-" + value)
            }
        }
        .background(alignment: .leading) { indicator }
        .padding(3)
        .clipShape(Capsule())
        .background(palette.ink.opacity(0.045), in: Capsule())
        .overlay(Capsule().strokeBorder(palette.rule.opacity(0.7)).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("Theme"))
    }
}

struct SettingsGroup<Content: View>: View {
    let title: String
    let palette: AerPalette
    let content: Content

    init(_ title: String, palette: AerPalette, @ViewBuilder content: () -> Content) {
        self.title = title
        self.palette = palette
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(AerL10n.string(title))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.subtle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 6)
                .padding(.bottom, 7)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.floating, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.rule.opacity(0.82))
                        .allowsHitTesting(false)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension AerPalette {
    init(settings scheme: ColorScheme) {
        let browser = AerPalette(scheme, neutral: true)
        let dark = scheme == .dark
        canvas = browser.canvas
        ink = Color(hex: dark ? 0xF2F2F4 : 0x26282C)
        subtle = Color(hex: dark ? 0xB3B5BD : 0x696B70)
        rule = Color(hex: dark ? 0x3A3D43 : 0xDFE1E5)
        accent = ink
        controlAccent = browser.controlAccent
        success = browser.success
        floating = browser.floating
        shade = Color(hex: dark ? 0x222428 : 0xF3F4F6)
        shadow = .black.opacity(scheme == .dark ? 0.18 : 0.08)
    }
}
