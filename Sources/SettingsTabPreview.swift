import SwiftUI

// Only sample IDs live here. Tab zero stays pinned at the leading edge.
struct SettingsDemoTabs: Equatable {
    private(set) var tabs = [0, 1, 2]
    private(set) var active = 1
    private var history = [0, 1]
    private var nextID = 3

    var canAdd: Bool { tabs.count < 5 }

    mutating func select(_ id: Int) {
        guard tabs.contains(id) else { return }
        history.removeAll { $0 == id }
        history.append(id)
        active = id
    }

    mutating func add(_ behavior: TabBehavior) {
        guard canAdd, let index = tabs.firstIndex(of: active) else { return }
        switch behavior.newTabPosition {
        case .beginning: tabs.insert(nextID, at: 1)
        case .afterCurrent: tabs.insert(nextID, at: index + 1)
        case .end: tabs.append(nextID)
        }
        select(nextID)
        nextID += 1
    }

    mutating func close(_ behavior: TabBehavior) {
        guard active != 0, let index = tabs.firstIndex(of: active) else { return }
        tabs.remove(at: index)
        history.removeAll { $0 == active }
        if tabs.count == 1, behavior.newTabAfterLast {
            select(0)
            add(behavior)
        } else if behavior.closeSelection == .recent, let recent = history.last {
            select(recent)
        } else {
            select(tabs[min(index, tabs.count - 1)])
        }
    }
}

struct SettingsTabPreview: View {
    let appearance: BrowserAppearance
    let palette: AerPalette
    let animated: Bool
    let wallpaper: HomeBackground
    var artwork: WallpaperArtwork? = nil
    let photo: NSImage?
    let colors: HomeBackgroundColors
    var zoom = 100
    @State private var demo = SettingsDemoTabs()
    @Environment(\.colorScheme) private var scheme

    @State private var revealSidebar = false
    private var floating: Bool { appearance.floatsSidebar }
    private var layout: TabLayout { appearance.tabLayout }
    private var sidebarHasTitle: Bool { appearance.usesFullHeightPage && !floating && !appearance.showBookmarksBar }
    private var sharedTitleRow: Bool { sidebarHasTitle && (appearance.tabSidebarWidth ?? 188) >= 208 }
    private var motion: Animation? { animated ? .smooth(duration: 0.24) : nil }
    private var height: CGFloat { appearance.tabDensity.rowHeight * 0.625 }

    var body: some View {
        VStack(spacing: 6) {
            VStack(spacing: 4) {
                if !sidebarHasTitle { toolbar }
                if layout == .top && (appearance.alwaysShowTabs || demo.tabs.count > 1) {
                    strip
                }
                HStack(spacing: layout.hasResizableSidebar ? 0 : 6) {
                    if layout.isVertical && !appearance.tabsOnRight && !floating { dockedSidebar }
                    page
                    if appearance.tabsOnRight && !floating { dockedSidebar }
                }
                .overlay(alignment: appearance.tabsOnRight ? .trailing : .leading) {
                    if floating && revealSidebar {
                        sidebar
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(palette.rule.opacity(0.7)).allowsHitTesting(false)
                            }
                            .shadow(color: palette.shadow, radius: 5, y: 2)
                            .padding(3)
                            .transition(.move(edge: appearance.tabsOnRight ? .trailing : .leading).combined(with: .opacity))
                    }
                }
            }
            .padding(layout.hasResizableSidebar ? 4 : 6)
            .frame(height: 148)
            .background {
                if layout.hasResizableSidebar && appearance.sidebar.material != .standard {
                    SidebarWindowMaterial(style: appearance.sidebar, palette: palette, overlay: true)
                } else {
                    palette.shade
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.rule))
            .animation(motion, value: demo)
            .animation(motion, value: layout)
            .animation(motion, value: appearance.tabDensity)
            .animation(motion, value: appearance.docksAddressBar)
            .animation(motion, value: appearance.docksToolbarButtons)
            .animation(motion, value: sidebarHasTitle)
            .animation(motion, value: floating)
            .animation(motion, value: appearance.sidebar.material)
            .animation(motion, value: revealSidebar)
            .onChange(of: appearance.floatsSidebar) { _, _ in revealSidebar = false }
            .onChange(of: layout) { _, _ in revealSidebar = false }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("Tab preview"))
            .accessibilityIdentifier("aer-settings-tab-preview")

            Text(AerL10n.string("Try switching, opening or closing tabs here."))
                .font(.system(size: 11))
                .foregroundStyle(palette.subtle)
        }
    }

    private var trafficLights: some View {
        HStack(spacing: 4) {
            ForEach([Color.red, .orange, .green], id: \.self) { color in
                Circle().fill(color.opacity(0.8)).frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, 6)
        .accessibilityHidden(true)
    }

    private var address: some View {
        Text(domain(demo.active))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .frame(maxWidth: 145, minHeight: 19)
            .background(palette.floating, in: Capsule())
            .inspectTabsLayout("settings-preview-address")
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            trafficLights
            if floating {
                Button { revealSidebar.toggle() } label: {
                    Image(systemName: appearance.tabsOnRight ? "sidebar.right" : "sidebar.left")
                        .font(.system(size: 11)).frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AerL10n.string(revealSidebar ? "Hide sidebar" : "Show sidebar"))
            }
            if !appearance.docksToolbarButtons && appearance.navigationOnLeft { navigation }
            Spacer(minLength: 2)
            if !appearance.docksAddressBar { address }
            Spacer(minLength: 2)
            if !appearance.docksToolbarButtons && !appearance.navigationOnLeft { navigation }
            if layout == .icons && demo.active != 0 { closeButton }
            if !appearance.docksToolbarButtons { actions }
        }
        .frame(height: 22)
    }

    private var dockedSidebar: some View {
        sidebar.transition(.move(edge: appearance.tabsOnRight ? .trailing : .leading).combined(with: .opacity))
    }

    private var sidebar: some View {
        VStack(spacing: 2) {
            if sidebarHasTitle && !sharedTitleRow {
                trafficLights.frame(maxWidth: .infinity, minHeight: 12,
                                    alignment: appearance.tabsOnRight ? .trailing : .leading)
            }
            if appearance.docksToolbarButtons {
                HStack(spacing: 0) {
                    if sharedTitleRow && !appearance.tabsOnRight { trafficLights }
                    if !sharedTitleRow || !appearance.tabsOnRight { Spacer(minLength: 2) }
                    navigation.frame(height: 22)
                    if !sharedTitleRow || appearance.tabsOnRight { Spacer(minLength: 2) }
                    if sharedTitleRow && appearance.tabsOnRight { trafficLights }
                }
            }
            if appearance.docksAddressBar { address }
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    strip
                }
                .scrollIndicators(.hidden)
                .onChange(of: demo.active) { _, id in proxy.scrollTo(id) }
            }
            if appearance.docksToolbarButtons { actions.inspectTabsLayout("settings-preview-actions") }
        }
        .frame(width: layout == .icons ? 30 : (sharedTitleRow ? 154 : 127))
        .padding(floating ? 4 : 0)
        .background {
            if floating {
                SidebarWindowMaterial(style: appearance.sidebar, palette: palette, overlay: true)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            Button { demo.add(appearance.tabBehavior) } label: {
                Image(systemName: "plus").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .disabled(!demo.canAdd)
            .help(AerL10n.string("New Tab"))
            .accessibilityLabel(AerL10n.string("New Tab"))
            .accessibilityIdentifier("aer-settings-preview-add")
            Button { demo = SettingsDemoTabs() } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .help(AerL10n.string("Reset"))
            .accessibilityLabel(AerL10n.string("Reset"))
            .accessibilityIdentifier("aer-settings-preview-reset")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(palette.ink)
    }

    private var navigation: some View {
        HStack(spacing: 9) {
            Image(systemName: "chevron.left")
            Image(systemName: "chevron.right")
            Image(systemName: "arrow.clockwise")
        }
        .font(.system(size: 9))
        .foregroundStyle(palette.subtle)
        .inspectTabsLayout("settings-preview-navigation")
        .accessibilityHidden(true)
    }

    private var strip: some View {
        let stack = layout.isVertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 3))
        return stack {
            ForEach(demo.tabs, id: \.self) { id in tab(id) }
        }
    }

    private func tab(_ id: Int) -> some View {
        let selected = id == demo.active
        let iconOnly = layout == .icons || (id == 0 && !layout.isVertical)
        let label = title(id)
        return HStack(spacing: 0) {
            Button { demo.select(id) } label: {
                HStack(spacing: 5) {
                    icon(id)
                    if !iconOnly {
                        Text(selected && appearance.showActiveTabDomain ? domain(id) : label)
                            .font(.system(size: 10, weight: selected ? .semibold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: height)
                .contentShape(Rectangle())
            }
            .buttonStyle(PreviewTabPress(enabled: animated))
            .accessibilityLabel(AerL10n.format("Tab: %@", label))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("aer-settings-preview-tab-\(id)")
            if selected && id != 0 && !iconOnly { closeButton }
        }
        .frame(width: iconOnly ? 30 : nil, height: height)
        .foregroundStyle(selected ? palette.ink : palette.subtle)
        .background {
            if selected {
                if layout.isVertical {
                    SidebarTabHighlight(palette: palette, selected: true, cornerRadius: 6)
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(palette.floating)
                        .shadow(color: palette.shadow, radius: 2, y: 1)
                }
                if appearance.showReadingProgress && id < 3 {
                    GeometryReader { proxy in
                        Rectangle().fill(.blue.opacity(0.16)).frame(width: proxy.size.width * 0.58)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .help(label)
    }

    private var closeButton: some View {
        Button { demo.close(appearance.tabBehavior) } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                .frame(width: 20, height: max(20, height)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(AerL10n.string("Close Tab"))
        .accessibilityLabel(AerL10n.format("Close tab: %@", title(demo.active)))
        .accessibilityIdentifier("aer-settings-preview-close")
    }

    private func icon(_ id: Int) -> some View {
        Group {
            if appearance.showSiteIcons {
                Image(systemName: id == 0 ? "envelope.fill" : id == 1 ? "mountain.2.fill" : id == 2 ? "waveform" : "globe")
                    .foregroundStyle(id == 0 ? Color.blue : id == 1 ? .teal : id == 2 ? .pink : palette.subtle)
            } else {
                Text(String(title(id).prefix(1)))
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .frame(width: 12)
        .overlay(alignment: .topTrailing) {
            if id == 0 && appearance.showPinnedUnreadCount {
                Text("3").font(.system(size: 7, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 10, height: 10).background(.red, in: Circle()).offset(x: 4, y: -3)
            }
        }
    }

    private func title(_ id: Int) -> String {
        switch id {
        case 0: return "Post"
        case 1: return "Atlas"
        case 2: return "Wave"
        default: return AerL10n.string("New Tab")
        }
    }

    private func domain(_ id: Int) -> String {
        id < 3 ? title(id).lowercased() + ".example" : title(id)
    }

    private var page: some View {
        let id = demo.active
        let usesPhoto = wallpaper == .custom && photo != nil
        let ink = wallpaper.colorScheme(for: colors, at: 0.5) ?? scheme
        return HomeBackgroundView(background: wallpaper, palette: palette, dark: scheme == .dark,
                                  customImage: photo, customColors: colors, artwork: artwork,
                                  fixedBirdOnRight: appearance.fixedBirdOnRight, zoom: zoom)
            .inspectTabsLayout("settings-preview-wallpaper-" + wallpaper.rawValue)
            .overlay {
                Text(id < 3 ? title(id) : "aer.")
                    .font(.system(size: 23, weight: .medium)).tracking(-1)
                    .foregroundStyle(usesPhoto ? Color.white : AerPalette(ink, neutral: true).ink)
                    .shadow(color: usesPhoto ? .black.opacity(0.7) : .clear, radius: 3)
            }
            .clipShape(RoundedRectangle(cornerRadius: layout.isVertical ? 5 : 0, style: .continuous))
            .id(id)
            .transition(.opacity)
            .accessibilityHidden(true)
    }
}

private struct PreviewTabPress: ButtonStyle {
    let enabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(enabled && configuration.isPressed ? 0.94 : 1)
            .animation(enabled ? .smooth(duration: 0.15) : nil, value: configuration.isPressed)
    }
}
