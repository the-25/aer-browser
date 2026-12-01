import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, appearance, glass, tabs, search, websites, passwords, shortcuts

    var id: String { rawValue }
    var title: String { AerL10n.string(titleKey) }

    var titleKey: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .glass: return "Liquid Glass"
        case .tabs: return "Tabs and toolbar"
        case .search: return "New tab and search"
        case .websites: return "Websites"
        case .passwords: return "Passwords"
        case .shortcuts: return "Shortcuts"
        }
    }

    static func available(isPrivate: Bool) -> [Self] {
        isPrivate ? [.general, .search, .websites, .shortcuts] : allCases
    }

    fileprivate var heading: String {
        switch self {
        case .shortcuts: return AerText.keyboardShortcuts
        default: return title
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintbrush"
        case .glass: return "drop"
        case .tabs: return "rectangle.on.rectangle"
        case .search: return "magnifyingglass"
        case .websites: return "globe"
        case .passwords: return "key"
        case .shortcuts: return "keyboard"
        }
    }
}

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published var selection: SettingsSection = .general
    @Published private var previousHomeVisibility: (logo: Bool, hiddenItems: [HomeChromeItem])?

    var canUndoHomeVisibility: Bool { previousHomeVisibility != nil }

    func setHomeControlsVisible(_ visible: Bool, in model: BrowserModel) {
        var preferences = model.preferences
        let hiddenItems = visible ? [] : HomeChromeItem.allCases
        guard preferences.appearance.showHomeLogo != visible ||
                preferences.appearance.hiddenHomeItems != hiddenItems else { return }
        previousHomeVisibility = (preferences.appearance.showHomeLogo, preferences.appearance.hiddenHomeItems)
        preferences.appearance.showHomeLogo = visible
        preferences.appearance.hiddenHomeItems = hiddenItems
        model.updatePreferences(preferences)
    }

    func setHomeItemVisible(_ visible: Bool, item: HomeChromeItem, in model: BrowserModel) {
        var preferences = model.preferences
        var hiddenItems = Set(preferences.appearance.hiddenHomeItems)
        if visible { hiddenItems.remove(item) } else { hiddenItems.insert(item) }
        preferences.appearance.hiddenHomeItems = HomeChromeItem.allCases.filter(hiddenItems.contains)
        if item == .bookmarksBar && visible { preferences.appearance.showBookmarksBar = true }
        guard preferences != model.preferences else { return }
        discardHomeVisibilityUndo()
        model.updatePreferences(preferences)
    }

    func undoHomeVisibility(in model: BrowserModel) {
        guard let previousHomeVisibility else { return }
        var preferences = model.preferences
        preferences.appearance.showHomeLogo = previousHomeVisibility.logo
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
    let createSpace: () -> Void
    @State private var homeImageError: String?
    @State private var glassStrengthDraft: Double?
    @State private var sleepSiteDraft = ""
    @State private var sleepSiteError = false
    @State private var searchQuery = ""
    @State private var searchDestination: SearchDestination?
    @State private var homeControlsExpanded = false
    @State private var spaceLinkRulesExpanded = false
    @State private var showsSavedLogins = false
    @Namespace private var sidebarSelection
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var scheme: ColorScheme { model.isPrivate ? .dark : systemScheme }

    private var palette: AerPalette {
        model.isPrivate ? AerPalette(.dark, isPrivate: true) : AerPalette(settings: scheme)
    }

    private var sections: [SettingsSection] {
        SettingsSection.available(isPrivate: model.isPrivate)
    }

    private var selection: SettingsSection {
        sections.contains(navigation.selection) ? navigation.selection : .general
    }

    private var writingImport: Bool { model.dataImportBusy }
    private var isSearching: Bool { !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var glassStrength: Double { glassStrengthDraft ?? Double(model.preferences.appearance.glassStrength) }
    private var usesSettingsGlass: Bool {
        model.preferences.appearance.settingsGlass && !reduceTransparency && glassStrength > 0
    }
    private var searchIsActive: Bool { searchFocused || isSearching }
    private var searchResults: [SettingsSearchEntry] {
        SettingsSearchIndex.results(for: searchQuery, isPrivate: model.isPrivate,
                                    hasCustomSpaces: model.hasCustomSpaces,
                                    shortcutOverrides: model.preferences.appearance.shortcutOverrides)
    }
    private var selectedHomeBackground: HomeBackground {
        HomeBackground.selected(in: model.preferences)
    }
    private var sidebarHasPhoto: Bool {
        !model.isPrivate && selectedHomeBackground == .custom && model.customHomeImage != nil
    }

    private var badgeInk: Color {
        let backgroundScheme = selectedHomeBackground.colorScheme(for: model.preferences.appearance.homeColors, at: 0.25)
        return sidebarHasPhoto || (backgroundScheme ?? scheme) == .dark ? .white : Color(hex: 0x26282C)
    }

    private func wallpaper(_ background: HomeBackground, image: NSImage?) -> some View {
        HomeBackgroundView(background: background,
                           palette: AerPalette(scheme, neutral: true),
                           dark: scheme == .dark, customImage: image,
                           customColors: model.preferences.appearance.homeColors)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(palette.rule)
                .frame(width: 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                settingsSearchField
                    .frame(maxWidth: searchIsActive && !reduceMotion ? 460 : 370)
                    .searchClickTarget()
                    .inspectTabsLayout("settings-search-field")
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, embedded ? 18 : 30)
                    .padding(.top, embedded ? 16 : 20)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: searchIsActive)
                content
                    .opacity(isSearching ? 0 : 1)
                    .accessibilityHidden(isSearching)
                    .allowsHitTesting(!isSearching)
                    .overlay {
                        ZStack {
                            if isSearching {
                                VStack(spacing: 0) {
                                    sectionHeading(AerL10n.string("Search settings"), symbol: "magnifyingglass")
                                        .padding(.horizontal, embedded ? 18 : 30)
                                    searchResultsPane
                                }
                                .transition(.opacity.combined(with: .offset(y: -6)))
                            }
                        }
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.17), value: isSearching)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                            Color.black
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .dismissSearchOnOutsideClick(when: searchIsActive) { _ in dismissSearch() }
        .background(palette.canvas)
        .foregroundStyle(palette.ink)
        .tint(scheme == .dark ? palette.accent : palette.controlAccent)
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(model.isPrivate ? .dark : nil)
        .environment(\.locale, Locale(identifier: AerL10n.language == "ru" ? "ru_RU" : "en_US"))
        .onAppear { clampPrivateSelection() }
        .onChange(of: navigation.selection) { _, new in
            clampPrivateSelection()
            if searchDestination?.section != new { searchDestination = nil }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            VStack(alignment: .leading, spacing: 3) {
                Text("aer.")
                    .font(.system(size: 29, weight: .medium))
                    .tracking(-1.8)
                Text(AerText.settings)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(badgeInk.opacity(0.82))
                    .accessibilityAddTraits(.isHeader)
            }
            .foregroundStyle(badgeInk)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
            .padding(.horizontal, 14)
            .background {
                if !model.isPrivate {
                    wallpaper(selectedHomeBackground, image: model.customHomeImage)
                    .overlay(alignment: .leading) {
                        if sidebarHasPhoto {
                            LinearGradient(colors: [.black.opacity(0.42), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .padding(.bottom, 8)
            ForEach(sections) { section in
                let selected = !isSearching && selection == section
                if section == .websites || section == .shortcuts {
                    rule.padding(.horizontal, 9).padding(.vertical, 6)
                }
                Button {
                    selectSection(section)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: section.symbol)
                            .font(.system(size: 14))
                            .foregroundStyle(selected ? palette.accent : palette.subtle)
                            .frame(width: 18)
                        Text(section.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .frame(minHeight: 34)
                    .background {
                        if selected {
                            settingsSurface(RoundedRectangle(cornerRadius: 9),
                                            fill: palette.accent.opacity(0.12), tint: palette.accent.opacity(0.16))
                                .matchedGeometryEffect(id: "selection", in: sidebarSelection)
                                .transition(.identity)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(writingImport && selection != section)
                .accessibilityIdentifier("aer-settings-section-\(section.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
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
        .background {
            settingsSurface(Rectangle(), fill: model.isPrivate ? palette.floating : palette.shade,
                            tint: palette.shade.opacity(0.24))
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: selection)
    }

    private func selectSection(_ section: SettingsSection) {
        guard !writingImport, sections.contains(section) else { return }
        dismissSearch()
        searchDestination = nil
        navigation.selection = section
    }

    private func dismissSearch() {
        searchQuery = ""
        searchFocused = false
    }

    private var settingsSearchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(searchIsActive ? palette.accent : palette.subtle)
                .accessibilityHidden(true)
            TextField(AerL10n.string("Search settings"), text: $searchQuery, prompt: Text(""))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .overlay(alignment: searchIsActive ? .leading : .center) {
                    if searchQuery.isEmpty {
                        Text(AerL10n.string("Search settings"))
                            .foregroundStyle(palette.subtle)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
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
            } else {
                Color.clear.frame(width: 13, height: 1)
                    .accessibilityHidden(true)
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 15)
        .frame(height: 40)
        .background {
            settingsSurface(Capsule(), fill: palette.floating,
                            tint: palette.floating.opacity(searchIsActive ? 0.36 : 0.20))
            .shadow(color: .black.opacity(searchIsActive ? 0.10 : 0.05), radius: 6, y: 2)
        }
        .overlay {
            Capsule().strokeBorder(palette.accent.opacity(searchIsActive ? 0.62 : 0.20),
                                   lineWidth: searchIsActive ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contentShape(Capsule())
        .onTapGesture { searchFocused = true }
        .disabled(writingImport)
    }

    @ViewBuilder private func settingsSurface<S: Shape>(_ shape: S, fill: Color, tint: Color) -> some View {
        if usesSettingsGlass, #available(macOS 26.0, *) {
            shape.fill(fill).opacity(1 - glassStrength / 100)
                .overlay {
                    Color.clear.glassEffect(.regular.tint(tint), in: shape)
                        .opacity(glassStrength / 100)
                }
        } else if usesSettingsGlass {
            shape.fill(fill).overlay {
                shape.fill(.regularMaterial).overlay(shape.fill(tint)).opacity(glassStrength / 100)
            }
        } else {
            shape.fill(fill)
        }
    }

    private var searchResultsPane: some View {
        let results = searchResults
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if results.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(AerL10n.string("No settings found"))
                            .font(.system(size: 13, weight: .medium))
                        Text(AerL10n.string("Try a shorter query or a command like Close Tab."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.subtle)
                    }
                    .padding(14)
                }
                ForEach(results) { entry in
                    if entry.id != results.first?.id { rule }
                    Button { reveal(entry) } label: {
                        HStack(spacing: 12) {
                            settingIcon(entry.section.symbol)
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
        if entry.anchor == "space-link-rules" { spaceLinkRulesExpanded = true }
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
        case .appearance: contentScroll { appearance }
        case .glass: contentScroll { glassSettings }
        case .tabs: contentScroll { tabsSettings }
        case .search: contentScroll { search }
        case .websites: contentScroll { SettingsWebsitesView(model: model, palette: palette) }
        case .passwords: contentScroll { passwordSettings }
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
                    sectionHeading(selection.heading, symbol: selection.symbol)
                        .id("settings-start")
                    pane
                }
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, embedded ? 18 : 30)
                .padding(.bottom, 32)
            }
            .task(id: searchDestination) {
                guard let destination = searchDestination, destination.section == selection else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(destination.anchor, anchor: .top)
            }
        }
    }

    private func sectionHeading(_ title: String, symbol: String) -> some View {
        HStack(spacing: 13) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(width: 38, height: 38)
                .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 30, weight: .semibold))
                .tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: 620, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.top, embedded ? 16 : 20)
        .padding(.bottom, embedded ? 16 : 22)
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
                    HStack(spacing: 12) {
                        settingIcon("link.badge.plus")
                        DefaultBrowserRow(palette: palette)
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 14)
                    .id("default-browser")
                    rule
                    settingRow(AerL10n.string("Language"), symbol: "character.bubble", detail: AerL10n.string("Choose the language of the interface."), anchor: "language") {
                        Picker(AerL10n.string("Language"), selection: preferenceBinding(\.language)) {
                            Text("English").tag("en")
                            Text("Русский").tag("ru")
                        }
                        .labelsHidden()
                        .frame(width: 132)
                        .accessibilityIdentifier("aer-settings-language")
                    }
                    rule
                    settingRow(AerL10n.string("Confirm before quitting"), symbol: "power", detail: AerL10n.string("Ask when you quit with ⌘Q or the menu."), anchor: "confirm-quit") {
                        Toggle(AerL10n.string("Confirm before quitting"), isOn: preferenceBinding(\.confirmBeforeQuitting))
                            .labelsHidden()
                            .accessibilityIdentifier("aer-settings-confirm-quit")
                    }
                }
                SettingsGroup("Downloads", palette: palette) {
                    settingRow(AerL10n.string("Open downloads in"), symbol: "rectangle.on.rectangle",
                               detail: AerL10n.string("Applies to the toolbar button, menu, and keyboard shortcut."),
                               anchor: "downloads-presentation") {
                        Picker(AerL10n.string("Open downloads in"), selection: preferenceBinding(\.appearance.downloadsPresentation)) {
                            Text(AerL10n.string("Compact panel")).tag(DownloadsPresentation.panel)
                            Text(AerL10n.string("Separate tab")).tag(DownloadsPresentation.tab)
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("aer-settings-downloads-presentation")
                    }
                    rule
                    settingRow(AerL10n.string("Downloads button"), symbol: "arrow.down.circle",
                               detail: AerL10n.format("From the browser window, use File → Downloads or %@ to open the list.", shortcutKeys("downloads")),
                               anchor: "download-button-visibility") {
                        Picker(AerL10n.string("Downloads button"), selection: preferenceBinding(\.appearance.downloadButtonVisibility)) {
                            Text(AerL10n.string("Always visible")).tag(DownloadButtonVisibility.always)
                            Text(AerL10n.string("During downloads")).tag(DownloadButtonVisibility.whileDownloading)
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("aer-settings-download-button-visibility")
                    }
                    rule
                    settingRow(AerL10n.string("Show the downloads button on new tabs"), symbol: "plus.rectangle",
                               detail: AerL10n.string("Uses the display mode above."), anchor: "new-tab-download-button") {
                        Toggle(AerL10n.string("Show the downloads button on new tabs"), isOn: homeItemVisibility(.downloads))
                            .labelsHidden()
                            .disabled(model.needsStorageRecovery)
                            .accessibilityIdentifier("aer-settings-new-tab-download-button")
                    }
                    rule
                    settingRow(AerL10n.string("Save downloads to"), symbol: "folder", detail: downloadDirectoryLabel, anchor: "download-directory") {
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
                    settingRow(AerL10n.string("Ask where to save each file"), symbol: "questionmark.folder", detail: AerL10n.string("Choose a location before each download."), anchor: "ask-download-location") {
                        Toggle(AerL10n.string("Ask where to save each file"), isOn: preferenceBinding(\.askDownloadLocation))
                            .labelsHidden()
                            .accessibilityIdentifier("aer-settings-ask-download-location")
                    }
                    rule
                    Button(action: showDownloads) {
                    settingRow(AerL10n.string("Downloads"), symbol: "arrow.down.to.line",
                               detail: AerL10n.string("See recent downloads and show files in Finder."), anchor: "downloads") {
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
                    rule
                    Button(action: showImport) {
                        settingRow(AerL10n.string("Import from another browser…"), symbol: "square.and.arrow.down",
                                   detail: AerL10n.string("Bring bookmarks, history and passwords from another browser."),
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
            }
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

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 24) {
            homeWallpaperSettings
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

    private var passwordSettings: some View {
        let exceptions = preferenceBinding(\.appearance.passwordOptions.saveExceptions)
        return VStack(alignment: .leading, spacing: 24) {
            SettingsGroup("Password manager", palette: palette) {
                settingRow(AerL10n.string("Saved logins"),
                           symbol: "key", detail: AerL10n.string("Find and manage accounts saved in aer."),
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
        VStack(alignment: .leading, spacing: 24) {
            spaceSettings
            tabBehaviorSettings
            tabSleepSettings
            windowLayout
            SettingsGroup("Tabs", palette: palette) {
                settingRow(AerL10n.string("Tab icons"), symbol: "globe", detail: AerL10n.string("Choose what appears on open and pinned tabs."), anchor: "tab-icons") {
                    Picker(AerL10n.string("Tab icons"), selection: preferenceBinding(\.appearance.showSiteIcons)) {
                        Text(AerL10n.string("Site icons")).tag(true)
                        Text(AerL10n.string("Letters")).tag(false)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("aer-settings-tab-icons")
                }
                rule
                appearanceToggle("Show reading progress", symbol: "text.alignleft",
                                 detail: "Fill the active tab as you scroll down the page.",
                                 key: \.showReadingProgress, id: "reading-progress")
                rule
                appearanceToggle("Animate tab presses", symbol: "hand.point.up.left",
                                 detail: "Make a tab sink slightly when pressed.",
                                 key: \.tabPressEffect, id: "tab-press-effect")
                rule
                appearanceToggle("Show tab numbers while holding ⌘", symbol: "number",
                                 detail: "Show the number keys for switching between tabs.",
                                 key: \.showTabNumbers, id: "show-tab-numbers")
                rule
                appearanceToggle("Show domain on active tab", symbol: "globe",
                                 detail: "Hover over the active tab to see its page title.",
                                 key: \.showActiveTabDomain, id: "active-tab-domain")
                rule
                appearanceToggle("Show unread count on pinned tabs", symbol: "number",
                                 detail: "Show a badge when the page title starts with a count such as (3).",
                                 key: \.showPinnedUnreadCount, id: "pinned-unread-count")
            }
        }
    }

    private var spaceSettings: some View {
        SettingsGroup("Spaces", palette: palette) {
            HStack(spacing: 12) {
                settingIcon("square.stack.3d.up")
                Text(AerL10n.string("Keep separate sets of open and pinned tabs."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(AerL10n.string("Create Space…"), action: createSpace)
                    .fixedSize()
                    .disabled(!model.canOpenSpaceCreator)
                    .accessibilityIdentifier("aer-settings-create-space")
                    .inspectTabsLayout("settings-create-space")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .id("create-space")
            if model.hasCustomSpaces {
                rule
                appearanceToggle("Show individual space buttons", symbol: "square.grid.2x2",
                                 detail: "Switch spaces directly from the toolbar when there is room.",
                                 key: \.showSpaceButtons, id: "space-buttons", disabled: model.needsStorageRecovery)
                rule
                settingRow(AerL10n.string("Open external links in spaces"), symbol: "link",
                           detail: AerL10n.string("Apply a rule only when a link to this exact host opens from another app."),
                           anchor: "space-link-rules") {
                    Button(AerL10n.string(spaceLinkRulesExpanded ? "Hide rules" : "Manage rules…")) {
                        spaceLinkRulesExpanded.toggle()
                    }
                    .accessibilityIdentifier("aer-settings-space-link-rules")
                }
                if spaceLinkRulesExpanded {
                    SettingsSpaceLinkRules(model: model, palette: palette)
                }
            }
        }
    }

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
            rule
            appearanceToggle("Dim sleeping tabs", symbol: "moon",
                             detail: "Dim the icon and title until the tab wakes.",
                             key: \.dimSleepingTabs, id: "dim-sleeping-tabs")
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
                Text(AerL10n.string("These sites are excluded from sleep and automatic closing."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                HStack {
                    TextField(AerL10n.string("Website address"), text: $sleepSiteDraft, prompt: Text("example.net"))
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
            rule
            settingRow(AerL10n.string("Open a new tab when closing the last regular tab"), symbol: "rectangle.on.rectangle",
                       detail: AerL10n.string(model.preferences.appearance.tabBehavior.newTabAfterLast
                           ? "If only pinned tabs remain, open a new tab."
                           : "If only pinned tabs remain, switch to a pinned tab."), anchor: "new-tab-after-last") {
                Toggle(AerL10n.string("Open a new tab when closing the last regular tab"),
                       isOn: preferenceBinding(\.appearance.tabBehavior.newTabAfterLast))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityIdentifier("aer-settings-new-tab-after-last")
            }
        }
    }

    private var windowLayout: some View {
        SettingsGroup("Window layout", palette: palette) {
            VStack(alignment: .leading, spacing: 10) {
                Text(AerL10n.string("Tab position")).font(.system(size: 13, weight: .medium))
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(TabLayout.allCases) { layout in
                            tabLayoutChoice(layout).frame(minWidth: 92)
                        }
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 12) {
                        ForEach(TabLayout.allCases) { layout in tabLayoutChoice(layout) }
                    }
                }
            }
            .padding(14)
            .id("tab-layout")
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
            appearanceToggle("Navigation buttons on the left", symbol: "arrow.left.arrow.right",
                             detail: "Place Back, Forward and Reload next to the window buttons.",
                             key: \.navigationOnLeft, id: "navigation-left")
            rule
            let usesTopLayout = model.preferences.appearance.tabLayout == .top
            appearanceToggle("Always show the top tab bar", symbol: "rectangle.on.rectangle",
                             detail: usesTopLayout ? "Keep the top tab strip visible with a single tab."
                                                   : "Choose the top layout to change this setting.",
                             key: \.alwaysShowTabs, id: "always-show-tabs", disabled: !usesTopLayout)
        }
    }

    private func tabLayoutChoice(_ layout: TabLayout) -> some View {
        appearanceChoice(tabLayoutTitle(layout), selected: model.preferences.appearance.tabLayout == layout) {
            preferenceBinding(\.appearance.tabLayout).wrappedValue = layout
        } preview: {
            tabLayoutPreview(layout)
        }
        .accessibilityIdentifier("aer-settings-tab-layout-\(layout.rawValue)")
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

    private func appearanceChoice<Preview: View>(_ title: String, selected: Bool,
                                                  action: @escaping () -> Void, @ViewBuilder preview: () -> Preview) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                preview()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? palette.accent : palette.rule, lineWidth: selected ? 2 : 1))
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    Text(title).lineLimit(1).minimumScaleFactor(0.85)
                    if selected { Image(systemName: "checkmark").foregroundStyle(palette.accent) }
                }
                .font(.system(size: 12, weight: selected ? .medium : .regular))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func tabLayoutTitle(_ layout: TabLayout) -> String {
        switch layout {
        case .top: return AerL10n.string("Top")
        case .left: return AerL10n.string("Left")
        case .right: return AerL10n.string("Right")
        case .icons: return AerL10n.string("Icons only")
        }
    }

    private func tabLayoutPreview(_ layout: TabLayout) -> some View {
        let tabs = ForEach(0..<3) { index in
            Capsule().fill(index == 0 ? palette.accent : palette.rule)
                .frame(width: layout == .icons ? 5 : 14, height: 4)
        }
        let page = RoundedRectangle(cornerRadius: 3).fill(palette.floating)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(palette.rule, lineWidth: 1))
        return Group {
            if layout == .top {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 3) { tabs }
                    page
                }
            } else {
                HStack(alignment: .top, spacing: 5) {
                    if layout != .right { VStack(spacing: 4) { tabs } }
                    page
                    if layout == .right { VStack(spacing: 4) { tabs } }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .frame(height: 49)
        .background(palette.canvas)
    }

    private var glassStrengthDetail: String {
        if reduceTransparency { return "Reduce Transparency in macOS turns off glass." }
        if glassStrength == 0 { return "At 0%, glass is off. Increase the intensity to turn it on." }
        return "Adjust glass on the toolbar and the search field together."
    }

    private var glassSettings: some View {
        SettingsGroup("Glass surfaces", palette: palette) {
            settingRow(AerL10n.string("Glass intensity"), symbol: "slider.horizontal.3",
                       detail: AerL10n.string(glassStrengthDetail), anchor: "glass-strength") {
                HStack(spacing: 10) {
                    Slider(value: Binding(get: { glassStrength }, set: { value in
                        if glassStrengthDraft != nil {
                            glassStrengthDraft = value
                        } else {
                            preferenceBinding(\.appearance.glassStrength).wrappedValue = Int(value)
                        }
                    }), in: 0...100, step: 5) { editing in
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
            appearanceToggle("Glass in Settings", symbol: "gearshape",
                             detail: "Apply glass to the settings sidebar and search.",
                             key: \.settingsGlass, id: "settings-glass")
            rule
            glassPreview
        }
        .disabled(model.needsStorageRecovery)
    }

    private var glassPreview: some View {
        let image = model.customHomeImage
        let background = selectedHomeBackground == .none || (selectedHomeBackground == .custom && image == nil) ? .coast : selectedHomeBackground
        return HStack(spacing: 16) {
            glassPreviewSurface("Toolbar", symbol: "arrow.left")
            glassPreviewSurface("Search field", symbol: "magnifyingglass")
        }
        .frame(maxWidth: .infinity)
        .frame(height: 124)
        .padding(.horizontal, 12)
        .background {
            wallpaper(background, image: image)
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
            .modifier(ToolbarGlassSurface(enabled: showsGlass, strength: glassStrength / 100, palette: palette))
    }

    private var homeWallpaperSettings: some View {
        VStack(spacing: 24) {
            SettingsGroup("Start page background", palette: palette) {
                LazyVGrid(columns: wallpaperColumns, alignment: .leading, spacing: 14) {
                    ForEach(HomeBackground.allCases.filter { $0.colorMode == .preset && $0 != .custom }) { background in
                        backgroundTile(background, title: background.title, selected: selectedHomeBackground == background) {
                            selectHomeBackground(background)
                        }
                    }
                }
                .padding(14)
            }
            .id("home-background")

            SettingsGroup("Color and gradient", palette: palette) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach([HomeBackground.solid, .gradient]) { background in
                            backgroundTile(background, title: background.title, selected: selectedHomeBackground == background) {
                                selectHomeBackground(background)
                            }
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
                        Button(action: chooseHomeImage) {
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

                        ForEach(Array(model.homeWallpapers.enumerated()), id: \.element.id) { index, image in
                            let title = AerL10n.format("Wallpaper %d", index + 1)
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
                    if let homeImageError {
                        Text(AerL10n.string(homeImageError))
                            .foregroundStyle(.red).font(.system(size: 12))
                    }
                }
                .padding(14)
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
            .id("home-wallpapers")
        }
        .disabled(model.needsStorageRecovery)
    }

    private var wallpaperColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 115, maximum: 145), spacing: 12)]
    }

    private func selectHomeBackground(_ background: HomeBackground) {
        var preferences = model.preferences
        preferences.appearance.homeColors.mode = background.colorMode
        if background.colorMode == .preset { preferences.homeBackground = background.rawValue }
        model.updatePreferences(preferences)
    }

    private func backgroundTile(_ background: HomeBackground, title: String, image: NSImage? = nil,
                                selected: Bool, identifier: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                wallpaper(background, image: image)
                    .frame(height: 70)
                    .overlay {
                        VStack(spacing: 5) {
                            Text("aer.").font(.system(size: 16, weight: .semibold)).tracking(-0.7)
                            Capsule().strokeBorder(lineWidth: 1).frame(width: 35, height: 6)
                        }
                        .foregroundStyle(homeBackgroundPreviewInk(background))
                        .shadow(color: background == .custom ? Color.black.opacity(0.55) : .clear, radius: 3)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? palette.accent : palette.rule, lineWidth: selected ? 2 : 1))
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

    private func homeBackgroundPreviewInk(_ background: HomeBackground) -> Color {
        if background == .custom { return .white }
        guard let scheme = background.colorScheme(for: model.preferences.appearance.homeColors, at: 0.5) else { return palette.ink }
        return AerPalette(scheme, neutral: true).ink
    }

    @ViewBuilder private var homeColorControls: some View {
        if selectedHomeBackground == .solid {
            homeColorPicker("Background color", key: \.appearance.homeColors.solid, id: "solid")
        } else if selectedHomeBackground == .gradient {
            HStack(spacing: 16) {
                homeColorPicker("Start color", key: \.appearance.homeColors.start, id: "start")
                homeColorPicker("End color", key: \.appearance.homeColors.end, id: "end")
                Spacer(minLength: 0)
            }
            Picker(AerL10n.string("Gradient direction"), selection: preferenceBinding(\.appearance.homeColors.direction)) {
                Text(AerL10n.string("Diagonal")).tag(HomeBackgroundColors.Direction.diagonal)
                Text(AerL10n.string("Horizontal")).tag(HomeBackgroundColors.Direction.horizontal)
                Text(AerL10n.string("Vertical")).tag(HomeBackgroundColors.Direction.vertical)
            }
            .fixedSize()
            .accessibilityIdentifier("aer-home-gradient-direction")
        }
    }

    private func homeColorPicker(_ title: String, key: WritableKeyPath<Preferences, UInt32>, id: String) -> some View {
        let rgb = preferenceBinding(key)
        let color = Binding(
            get: { Color(hex: rgb.wrappedValue) },
            set: { value in
                guard let converted = NSColor(value).usingColorSpace(.sRGB) else { return }
                let channels = [converted.redComponent, converted.greenComponent, converted.blueComponent]
                guard channels.allSatisfy(\.isFinite) else { return }
                let value = channels.reduce(UInt32.zero) { hex, channel in
                    hex << 8 | UInt32((min(1, max(0, channel)) * 255).rounded())
                }
                if value != rgb.wrappedValue { rgb.wrappedValue = value }
            }
        )
        return ColorPicker(AerL10n.string(title), selection: color, supportsOpacity: false)
            .fixedSize()
            .accessibilityIdentifier("aer-home-color-\(id)")
    }

    private func chooseHomeImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do { try model.importHomeImage(url); homeImageError = nil }
            catch { homeImageError = "Could not import this image." }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 24) {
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
                    appearanceToggle("Animate search field movement", symbol: "arrow.up.and.down",
                                     detail: "Move the field smoothly between the page and the toolbar.",
                                     key: \.animateSearchField, id: "search-field-motion")
                }
            }
        }
    }

    private var homeControls: some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        return VStack(alignment: .leading, spacing: 0) {
            homeControlsHeader
            rule
            HStack(spacing: 10) {
                Text(AerL10n.format("To open Settings with the browser menu hidden, press %@", shortcutKeys("settings")))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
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
                                          detail: item == .bookmarksBar && !model.preferences.appearance.showBookmarksBar
                                              ? "Turning this on also shows the bookmarks bar on websites." : nil,
                                          invalidatesUndo: false)
                    }
                    rule
                    homeControlToggle("Settings button when new tab controls are hidden",
                                      isOn: preferenceBinding(\.appearance.showHomeSettingsButton),
                                      anchor: "home-settings-button", invalidatesUndo: false)
                    rule
                    homeControlToggle("Site information button in the address bar",
                                      isOn: preferenceBinding(\.appearance.showSiteInformationInAddress),
                                      anchor: "address-site-information", invalidatesUndo: false)
                }
                .disabled(model.needsStorageRecovery)
                .transition(.opacity)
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
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                    homeControlsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    settingIcon("slider.horizontal.3")
                    Text(AerL10n.string("New tab controls"))
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    HStack(spacing: 7) {
                        Text(AerL10n.string(homeControlsExpanded ? "Collapse" : "Expand"))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(homeControlsExpanded ? 180 : 0))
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
            .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 10, pressScale: 0.99))
            .accessibilityValue(AerL10n.string(homeControlsExpanded ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier("aer-settings-home-controls")

            Menu(AerL10n.string("All controls")) {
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
            let appearance = model.preferences.appearance
            return !appearance.hiddenHomeItems.contains(item) && (item != .bookmarksBar || appearance.showBookmarksBar)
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

    private func settingRow<Control: View>(_ title: String, symbol: String, detail: String, anchor: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            settingIcon(symbol)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 12)).foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            control()
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .id(anchor)
    }

    private var rule: some View {
        Rectangle().fill(palette.rule).frame(height: 1).accessibilityHidden(true)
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
                .font(.system(size: 14, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(palette.shade.opacity(0.56))
                .accessibilityAddTraits(.isHeader)
            Rectangle().fill(palette.rule).frame(height: 1).accessibilityHidden(true)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.floating, in: RoundedRectangle(cornerRadius: 11))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(palette.rule, lineWidth: 1))
    }
}

private extension AerPalette {
    init(settings scheme: ColorScheme) {
        let browser = AerPalette(scheme, neutral: true)
        let dark = scheme == .dark
        canvas = dark ? Color(hex: 0x1B1C1F) : .white
        ink = Color(hex: dark ? 0xF2F2F4 : 0x26282C)
        subtle = Color(hex: dark ? 0xB3B5BD : 0x60656D)
        rule = Color(hex: dark ? 0x3A3D43 : 0xDFE1E5)
        accent = browser.accent
        controlAccent = browser.controlAccent
        success = browser.success
        floating = Color(hex: dark ? 0x24262A : 0xFFFFFF)
        shade = Color(hex: dark ? 0x222428 : 0xF3F4F6)
        shadow = .black.opacity(scheme == .dark ? 0.18 : 0.08)
    }
}
