import AppKit
import SwiftUI

/// Page metadata only: opening the drawer never loads pages or captures previews.
@MainActor struct TabsDrawer: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let dismiss: () -> Void
    var openOverview: (() -> Void)? = nil
    @State private var selectedID: String?
    @FocusState private var keyboardFocused: Bool
    private var tabIDs: [String] { model.topLevelPages.map(\.id) + model.openUtilityTabs.map(\.rawValue) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text(AerText.tabs)
                    .font(.system(size: 16, weight: .medium))
                Text("\(model.selectableTabCount)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.subtle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(palette.ink.opacity(0.045), in: Capsule())
                Spacer()
                if let openOverview {
                    Button(action: openOverview) {
                        Image(systemName: "square.grid.2x2").font(.system(size: 14, weight: .medium))
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AerL10n.string("Tab Overview"))
                    .help(AerL10n.string("Tab Overview"))
                }
                Button(action: dismiss) {
                    AerIcon(.close)
                        .frame(width: 15, height: 15)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AerText.closeTabs)
                .help(AerText.closeTabs)
            }
            .padding(.horizontal, 16)
            .frame(height: 56)

            Rectangle().fill(palette.rule.opacity(0.6)).frame(height: 1)

            ScrollViewReader { reader in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 4) {
                        ForEach(model.topLevelPages) { page in
                            DrawerPageRow(
                                page: page,
                                icon: model.tabIcon(page.id),
                                paneCount: model.tabPaneCount(page.id),
                                active: page.id == model.selectedTabID,
                                selected: page.id == selectedID,
                                palette: palette,
                                activate: { model.activateTab(page.id) },
                                togglePin: { model.togglePagePin(page.id) },
                                returnToPinnedAddress: model.canReturnPinnedTab(page.id) ? { model.returnPinnedTab(page.id) } : nil,
                                close: { model.closeTab(page.id) },
                                canCopyLink: model.tabLink(page.id) != nil,
                                copyLink: { model.copyTabLink(page.id) }
                            )
                            .id(page.id)
                        }
                        ForEach(model.openUtilityTabs, id: \.self) { tab in
                            utilityRow(tab)
                                .id(tab.rawValue)
                        }
                    }
                    .padding(10)
                }
                .onAppear {
                    selectedID = model.selectedTabID
                    reader.scrollTo(model.selectedTabID, anchor: .center)
                    keyboardFocused = model.tabsPinned
                }
                .onChange(of: selectedID) { _, id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
            }

            Rectangle().fill(palette.rule.opacity(0.6)).frame(height: 1)

            Button(action: model.newPage) {
                HStack(spacing: 10) {
                    AerIcon(.plus).frame(width: 17, height: 17)
                    Text(AerText.newPage).font(.system(size: 13, weight: .medium))
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AerText.newPage)
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .foregroundStyle(palette.ink)
        .background(palette.floating, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.rule.opacity(0.9), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .focusable(model.tabsPinned)
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape]) { press in
            guard model.tabsPinned,
                  press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
            switch press.key {
            case .upArrow: moveSelection(-1)
            case .downArrow: moveSelection(1)
            case .return:
                if let selectedID { model.activateTab(selectedID) }
            case .escape: dismiss()
            default: return .ignored
            }
            return .handled
        }
        .onChange(of: model.tabsPinned) { _, pinned in keyboardFocused = pinned }
        .onChange(of: model.selectedTabID) { _, id in selectedID = id }
        .onChange(of: tabIDs) { _, ids in
            if selectedID.map({ !ids.contains($0) }) ?? true { selectedID = model.selectedTabID }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerText.openPages)
    }

    private func utilityRow(_ tab: BrowserModel.UtilityTab) -> some View {
        let active = model.selectedTabID == tab.rawValue
        return HStack(spacing: 0) {
            Button { model.activateTab(tab.rawValue) } label: {
                Label(tab.title, systemImage: tab.symbol)
                    .font(.system(size: 13, weight: active ? .medium : .regular))
                    .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                    .padding(.leading, 11)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            Button { model.closeTab(tab.rawValue) } label: {
                AerIcon(.close).frame(width: 14, height: 14)
                    .frame(width: 34, height: 58)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(palette.subtle)
            .accessibilityLabel(AerL10n.format("Close tab: %@", tab.title))
            .help(AerText.closePage)
        }
        .background(palette.ink.opacity(active ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selectedID == tab.rawValue ? palette.accent.opacity(0.7) : .clear)
                .allowsHitTesting(false)
        }
    }

    private func moveSelection(_ direction: Int) {
        let ids = tabIDs
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex { $0 == selectedID } ?? ids.firstIndex(of: model.selectedTabID) ?? 0
        let next = max(0, min(ids.count - 1, index + direction))
        selectedID = ids[next]
    }
}

@MainActor private struct DrawerPageRow: View {
    let page: PageRecord
    let icon: NSImage?
    let paneCount: Int
    let active: Bool
    let selected: Bool
    let palette: AerPalette
    let activate: () -> Void
    let togglePin: () -> Void
    let returnToPinnedAddress: (() -> Void)?
    let close: () -> Void
    let canCopyLink: Bool
    let copyLink: () -> Void
    @State private var hovered = false
    @State private var pinHovered = false
    @State private var closeHovered = false

    private var title: String {
        if paneCount == 1 && page.url.isEmpty { return AerText.newPage }
        let value = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (page.url.isEmpty ? AerText.newPage : page.url.displayHost) : value
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: activate) {
                HStack(spacing: 11) {
                    siteIcon
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 13, weight: active ? .medium : .regular))
                            .foregroundStyle(palette.ink)
                        HStack(spacing: 5) {
                            if paneCount > 1 {
                                Image(systemName: "rectangle.split.2x1")
                                    .font(.system(size: 10))
                                Text(AerL10n.format("%d panes", paneCount))
                            } else {
                                Text(page.url.isEmpty ? AerText.blankPage : page.url.displayHost)
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(palette.subtle)
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 11)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity)
                .frame(height: 58)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AerL10n.format(active ? "Active tab: %@" : "Tab: %@", title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityValue(paneCount > 1 ? AerL10n.format("%d panes", paneCount) : "")
            .help(page.url.isEmpty ? title : "\(title)\n\(page.url)")

            Button(action: togglePin) {
                AerIcon(page.pinned ? .pinFilled : .pin)
                    .frame(width: 16, height: 16)
                    .foregroundStyle(page.pinned ? palette.accent : (pinHovered ? palette.ink : palette.subtle))
                    .frame(width: 24, height: 24)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(pinHovered ? palette.accent.opacity(0.09) : .clear)
                    }
                    .frame(width: 30, height: 58)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { pinHovered = $0 }
            .accessibilityLabel("\(page.pinned ? AerText.unpinTab : AerText.pinTab): \(title)")
            .help(page.pinned ? AerText.unpinTab : AerText.pinTab)

            Button(action: close) {
                AerIcon(.close)
                    .frame(width: 14, height: 14)
                    .foregroundStyle(closeHovered ? palette.ink : palette.subtle)
                    .frame(width: 24, height: 24)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(closeHovered ? palette.ink.opacity(0.08) : .clear)
                    }
                    .frame(width: 34, height: 58)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { closeHovered = $0 }
            .accessibilityLabel(AerL10n.format("Close tab: %@", title))
            .help(AerText.closePage)
        }
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.ink.opacity(active ? 0.06 : (hovered ? 0.035 : 0)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? palette.accent.opacity(0.7) : .clear, lineWidth: 1)
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button(action: copyLink) {
                Label { Text(AerText.copyLink) } icon: { AerIcon(.copy).frame(width: 16, height: 16) }
            }
            .disabled(!canCopyLink)
            Divider()
            if let returnToPinnedAddress {
                Button(AerL10n.string(paneCount > 1 ? "Return to Original Addresses" : "Return to Original Address"),
                       action: returnToPinnedAddress)
            }
            Button(action: togglePin) {
                Label {
                    Text(page.pinned ? AerText.unpinTab : AerText.pinTab)
                } icon: {
                    AerIcon(page.pinned ? .pinFilled : .pin).frame(width: 16, height: 16)
                }
            }
            Button(action: close) {
                Label {
                    Text(AerText.closePage)
                } icon: {
                    AerIcon(.close).frame(width: 16, height: 16)
                }
            }
        }
    }

    @ViewBuilder private var siteIcon: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable().interpolation(.high).scaledToFit()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        } else {
            AerIcon(page.url.isEmpty ? .page : .globe)
                .foregroundStyle(palette.subtle)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        }
    }
}
