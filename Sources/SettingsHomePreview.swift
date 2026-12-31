import SwiftUI

/// The target of each edit stays in place so it can be restored in one click.
@MainActor
struct SettingsHomePreview: View {
    @ObservedObject var model: BrowserModel
    let navigation: SettingsNavigationState
    let colors: HomeBackgroundColors
    let palette: AerPalette
    let animated: Bool
    let logo: Binding<Bool>
    let settingsButton: Binding<Bool>
    let showGear: Bool
    let visibility: (HomeChromeItem) -> Binding<Bool>

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hovered: String?
    @State private var lastEdited: String?

    private var appearance: BrowserAppearance { model.preferences.appearance }
    private var wallpaper: HomeBackground { HomeBackground.selected(in: model.homePreferences) }
    private var layout: TabLayout { appearance.tabLayout }
    private var controls: [HomeChromeItem] { HomeChromeItem.available(hasCustomSpaces: model.hasCustomSpaces) }
    private var ink: Color {
        if wallpaper == .custom { return .white }
        let mode = wallpaper.colorScheme(for: colors, at: 0.5) ?? scheme
        return AerPalette(mode, neutral: true).ink
    }
    private var panel: Color { palette.floating.opacity(reduceTransparency ? 1 : 0.9) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 6) {
            VStack(spacing: 4) {
                toolbar
                HStack(spacing: 5) {
                    if layout.isVertical && !appearance.tabsOnRight { tabStrip }
                    VStack(spacing: 4) {
                        if layout == .top { tabStrip }
                        bookmarksBar
                        home
                    }
                    if appearance.tabsOnRight { tabStrip }
                }
            }
            .padding(8)
            .frame(height: 170)
            .background {
                HomeBackgroundView(background: wallpaper, palette: palette, dark: scheme == .dark,
                                   customImage: model.customHomeImage, customColors: colors, artwork: model.spaceArtwork,
                                   fixedBirdOnRight: appearance.fixedBirdOnRight, zoom: model.selectedHomeWallpaper?.zoom ?? 100)
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.rule.opacity(0.7)).allowsHitTesting(false))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("New tab preview"))
            .accessibilityIdentifier("aer-settings-home-preview")

            Text(hint)
                .font(.system(size: 11))
                .foregroundStyle(palette.subtle)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onHover { if !$0 { lastEdited = nil } }
    }

    private var hint: String {
        func status(_ title: String, _ visible: Bool) -> String {
            title + " · " + AerL10n.string(visible ? "Enabled" : "Disabled")
        }
        let id = hovered ?? lastEdited
        if let item = controls.first(where: { $0.rawValue == id }) {
            return status(help(item), visibility(item).wrappedValue)
        }
        if id == "logo" { return status(AerL10n.string("Show the aer. logo"), logo.wrappedValue) }
        if id == "gear", showGear {
            return status(AerL10n.string("Settings button when new tab controls are hidden"), settingsButton.wrappedValue)
        }
        return AerL10n.string("Click an item to hide it. Click its outline to bring it back.")
    }

    private func help(_ item: HomeChromeItem) -> String {
        if item == .downloads && appearance.downloadButtonVisibility == .whileDownloading {
            return AerL10n.string(item.titleKey) + " · " + AerL10n.string("During downloads")
        }
        return AerL10n.string(item.titleKey)
    }

    private var toolbar: some View {
        HStack(spacing: 5) {
            HStack(spacing: 4) {
                ForEach([Color.red, .orange, .green], id: \.self) { color in
                    Circle().fill(color).frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 6)
            .accessibilityHidden(true)
            if appearance.navigationOnLeft { arrows }
            if model.hasCustomSpaces {
                tool(.spaces) { Image(systemName: "square.stack.3d.up") }
            }
            Spacer(minLength: 2)
            if !appearance.navigationOnLeft { arrows }
            tool(.bookmarks) { Image(systemName: "bookmark") }
            tool(.downloads) { AerIcon(.download) }
            tool(.newTab) { AerIcon(.plus) }
            tool(.menu) { AerIcon(.menu) }
            if showGear {
                target("gear", "Settings button when new tab controls are hidden", settingsButton) {
                    Image(systemName: "gearshape").frame(width: 24, height: 22)
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(panel, in: RoundedRectangle(cornerRadius: 10))
        .animation(animated ? .easeInOut(duration: 0.2) : nil, value: showGear)
    }

    private var arrows: some View {
        HStack(spacing: 3) {
            tool(.back) { AerIcon(.back) }
            tool(.forward) { AerIcon(.forward) }
            tool(.reload) { AerIcon(.reload) }
        }
    }

    private func tool<Content: View>(_ item: HomeChromeItem, @ViewBuilder label: () -> Content) -> some View {
        target(item.rawValue, item.titleKey, visibility(item), detail: help(item)) {
            label().frame(width: 14, height: 14).frame(width: 26, height: 24)
        }
    }

    private var tabStrip: some View {
        let stack = layout.isVertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        return target("tabs", HomeChromeItem.tabs.titleKey, visibility(.tabs)) {
            stack {
                ForEach(0..<3) { index in
                    HStack(spacing: 5) {
                        Image(systemName: ["mountain.2.fill", "globe", "waveform"][index])
                            .font(.system(size: 9))
                        if layout != .icons {
                            Text(["Atlas", AerL10n.string("New Tab"), "Wave"][index])
                                .font(.system(size: 10, weight: index == 1 ? .medium : .regular))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: appearance.tabDensity == .compact ? 16 : 19)
                    .background(index == 1 ? palette.ink.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .foregroundStyle(palette.ink)
            .padding(2)
            .frame(width: layout.isVertical ? (layout == .icons ? 30 : 113) : nil)
            .frame(maxHeight: layout.isVertical ? .infinity : nil, alignment: .top)
            .background(panel, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private var bookmarksBar: some View {
        target("bookmarksBar", HomeChromeItem.bookmarksBar.titleKey, visibility(.bookmarksBar),
               detail: help(.bookmarksBar)) {
            HStack(spacing: 7) {
                Image(systemName: "bookmark.fill")
                Text(AerL10n.string(HomeChromeItem.bookmarksBar.titleKey)).lineLimit(1)
            }
            .font(.system(size: 10))
            .foregroundStyle(palette.ink)
            .frame(maxWidth: .infinity, minHeight: 19)
            .background(panel, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private var home: some View {
        VStack(spacing: 4) {
            target("logo", "Show the aer. logo", logo) {
                Text(verbatim: "aer.")
                    .font(.system(size: 26, weight: .medium)).tracking(-1.3)
                    .foregroundStyle(ink)
                    .shadow(color: wallpaper == .custom ? .black.opacity(0.6) : .clear, radius: 3)
                    .frame(width: 70, height: 31)
            }
            HStack(spacing: 7) {
                AerIcon(.search).frame(width: 12, height: 12)
                Text(SearchEngine.normalized(model.preferences.searchEngine).displayName)
                    .font(.system(size: 11))
                Spacer()
            }
            .foregroundStyle(palette.subtle)
            .padding(.horizontal, 9)
            .frame(maxWidth: 210, minHeight: 25)
            .background {
                let glass = AerGlass(strength: reduceTransparency ? 0 : Double(appearance.glassStrength) / 100,
                                     frosted: appearance.frostedGlass)
                if glass.transmission > 0 {
                    Capsule().fill(glass.fallback).id(glass.frosted).transition(.opacity)
                        .overlay(SearchGlassReflection(shape: Capsule(), strength: glass.transmission))
                } else {
                    Capsule().fill(palette.floating)
                }
            }
            .overlay(Capsule().strokeBorder(palette.ink.opacity(0.12), lineWidth: 0.8))
            .inspectTabsLayout("settings-home-search-field")
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func target<Content: View>(_ id: String, _ title: String, _ binding: Binding<Bool>,
                                       detail: String? = nil, @ViewBuilder label: () -> Content) -> some View {
        let visible = binding.wrappedValue
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button {
            if id == "logo" { navigation.discardHomeVisibilityUndo() }
            lastEdited = id
            binding.wrappedValue.toggle()
        } label: {
            label()
                .opacity(visible ? 1 : 0.18)
                .background {
                    shape.fill(Color.blue.opacity(hovered == id ? 0.12 : 0))
                }
                .overlay {
                    let onWallpaper = id == "logo" || id == "tabs" || id == "bookmarksBar"
                    shape.strokeBorder(onWallpaper ? ink : palette.ink,
                                       style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        .opacity(visible ? 0 : 0.7)
                        .allowsHitTesting(false)
                    shape.strokeBorder(Color.blue).opacity(visible && hovered == id ? 0.85 : 0)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .animation(animated ? .easeInOut(duration: 0.22) : nil, value: visible)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = id }
            else if hovered == id { hovered = nil }
        }
        .help(detail ?? AerL10n.string(title))
        .accessibilityLabel(AerL10n.string(title))
        .accessibilityValue(AerL10n.string(visible ? "Enabled" : "Disabled"))
        .accessibilityHint(detail ?? "")
        .accessibilityIdentifier("aer-settings-home-preview-" + id)
        .inspectTabsLayout("settings-home-preview-" + id)
    }
}
