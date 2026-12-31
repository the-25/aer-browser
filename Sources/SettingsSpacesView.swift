import SwiftUI

@MainActor
struct SettingsSpacesView: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Binding var showSpaceButtons: Bool
    @Binding var showInToolbar: Bool
    @Binding var askExternalLinkSpace: Bool
    @Binding var editor: SpaceDraft?
    let showWallpaper: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var spaceToRemove: BrowserSpace?
    @State private var spaceRowFrames: [String: CGRect] = [:]
    @GestureState private var spaceDrag: SpaceReorderDrag?

    private static let listCoordinates = "aer-space-list"

    private var canReorder: Bool { model.canManageSpaces && model.previewSpaces.count > 2 }

    private var spaceHint: String {
        if !model.hasCustomSpaces {
            return "Create a space for work to keep its tabs and pins separate from your personal ones."
        }
        return model.previewSpaces.count >= 9
            ? "You can have up to nine spaces."
            : "Keep separate sets of open and pinned tabs."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsGroup("Your spaces", palette: palette) {
                HStack(spacing: 12) {
                    SettingsInfoButton(detail: AerL10n.string(spaceHint))
                    Spacer()
                    Button { editor = SpaceDraft() } label: {
                        Label(AerL10n.string("Create Space…"), systemImage: "plus")
                    }
                    .fixedSize()
                    .disabled(!model.canOpenSpaceCreator)
                    .accessibilityIdentifier("aer-settings-create-space")
                    .inspectTabsLayout("settings-create-space")
                }
                .padding(14)
                .id("create-space")
                ForEach(Array(model.previewSpaces.enumerated()), id: \.element.id) { index, space in
                    rule
                    spaceRow(space, at: index)
                }
            }
            .coordinateSpace(name: Self.listCoordinates)
            .onPreferenceChange(SpaceRowFrames.self) { spaceRowFrames = $0 }
            toolbarSettings
            externalLinkSettings
        }
        .alert(AerL10n.format("Remove %@?", spaceToRemove?.name ?? ""), isPresented: Binding(
            get: { spaceToRemove != nil }, set: { if !$0 { spaceToRemove = nil } }
        ), presenting: spaceToRemove) { space in
            Button(AerL10n.string("Cancel"), role: .cancel) {}
            Button(AerL10n.string("Remove"), role: .destructive) { model.removeSpace(space.id) }
        } message: { _ in
            Text(AerL10n.format("Tabs will move to %@. Rules that open links in this space will be removed.",
                               model.previewSpaces.first(where: { $0.id == "default" })?.name ?? AerL10n.string("Personal")))
        }
    }

    private func option(_ title: String, detail: String, value: Binding<Bool>) -> some View {
        HStack(spacing: 5) {
            Text(AerL10n.string(title))
            SettingsInfoButton(detail: AerL10n.string(detail))
            Spacer(minLength: 8)
            Toggle(AerL10n.string(title), isOn: value)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityHint(AerL10n.string(detail))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
    }

    @ViewBuilder private var toolbarSettings: some View {
        if model.hasCustomSpaces {
            SettingsGroup("Toolbar", palette: palette) {
                option("Show Spaces in the toolbar", detail: "Use the space menu or press ⌥⌘1–9 to switch.",
                       value: $showInToolbar)
                    .id("spaces-on-new-tabs")
                    .accessibilityIdentifier("aer-settings-spaces-on-new-tabs")
                rule
                option("Show individual space buttons", detail: "Switch spaces directly from the toolbar when there is room.",
                       value: $showSpaceButtons)
                    .disabled(!showInToolbar)
                    .id("space-buttons")
                    .accessibilityIdentifier("aer-settings-space-buttons")
            }
            .disabled(!model.canManageSpaces)
        }
    }

    private var externalLinkSettings: some View {
        SettingsGroup("External links", palette: palette) {
            option("Ask which space to use for external links", detail: askExternalLinkSpace
                   ? "Ask only when there is more than one space and no host rule matches."
                   : "Links without a matching rule open in the active space.", value: $askExternalLinkSpace)
                .disabled(!model.canManageSpaces)
                .accessibilityIdentifier("aer-settings-ask-external-link-space")
                .inspectTabsLayout("settings-ask-external-link-space")
                .id("ask-external-link-space")
            if model.hasCustomSpaces || !model.spaceLinkRules.isEmpty {
                rule
                HStack(spacing: 5) {
                    Text(AerL10n.string("Site rules"))
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    SettingsInfoButton(detail: AerL10n.string("Apply a rule only when a link to this exact host opens from another app."))
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                SettingsSpaceLinkRules(model: model, palette: palette)
            }
        }
        .id("space-link-rules")
    }

    private func spaceRow(_ space: BrowserSpace, at index: Int) -> some View {
        let isTarget = spaceDrag.flatMap(dropTarget) == space.id
        return spaceRowContent(space, at: index)
            .opacity(spaceDrag?.spaceID == space.id ? 0.60 : 1)
            .background(isTarget ? palette.accent.opacity(0.10) : Color.clear)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: SpaceRowFrames.self,
                                           value: [space.id: geometry.frame(in: .named(Self.listCoordinates))])
                }
            }
    }

    private func dropTarget(for drag: SpaceReorderDrag) -> String? {
        spaceRowFrames.first {
            $0.key != "default" && $0.key != drag.spaceID && $0.value.contains(drag.location)
        }?.key
    }

    private func spaceRowContent(_ space: BrowserSpace, at index: Int) -> some View {
        let active = space.id == model.previewSpaceID
        let tabs = model.topLevelPages(in: space.id)
        let tile = SpaceMarkers.tile(space.color, scheme: scheme, opacity: active ? 0.17 : 0.08)
        return HStack(spacing: 10) {
            if canReorder {
                reorderHandle(for: space)
                    .frame(width: 16, height: 26)
            }
            SpaceMark(symbol: space.symbol, color: space.color, size: 15, hasTile: true)
                .frame(width: 36, height: 36)
                .background(tile, in: RoundedRectangle(cornerRadius: 11))
                .overlay(alignment: .bottomTrailing) {
                    if active {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(palette.floating, palette.success)
                            .offset(x: 3, y: 3)
                    }
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(space.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .help(space.name)
                    if active || space.id == "default" {
                        Text(AerL10n.string(active ? "Active space" : "Main space"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(active ? palette.success : palette.subtle)
                            .lineLimit(1)
                    }
                }
                Text(AerL10n.format("Tabs %d · Pinned %d", tabs.count, tabs.filter(\.pinned).count))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(palette.subtle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if model.hasCustomSpaces {
                wallpaperPreview(for: space, active: active)
                Text("⌥⌘\(index + 1)")
                    .font(.system(size: 11).monospaced())
                    .foregroundStyle(palette.subtle)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(palette.shade, in: RoundedRectangle(cornerRadius: 5))
            }
            if !active {
                Button(AerL10n.string("Open")) { model.previewSwitchSpace(space.id) }
                    .fixedSize()
                    .accessibilityLabel(AerL10n.format("Switch to %@", space.name))
                    .accessibilityIdentifier("aer-settings-space-switch-\(space.id)")
            }
            Button(AerL10n.string("Edit…")) { editor = SpaceDraft(space: space) }
                .accessibilityLabel(AerL10n.format("Edit %@", space.name))
                .accessibilityIdentifier("aer-settings-space-edit-\(space.id)")
                .fixedSize()

            Group {
                if space.id == "default" {
                    Color.clear.frame(height: 1).accessibilityHidden(true)
                } else {
                    spaceActions(space, at: index)
                }
            }
            .frame(width: 21)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .disabled(!model.canManageSpaces)
    }

    @ViewBuilder private func wallpaperPreview(for space: BrowserSpace, active: Bool) -> some View {
        let preferences = model.wallpaperPreferences(for: space.id)
        let appearance = preferences.appearance
        let background = HomeBackground.selected(in: preferences)
        let photo = model.homeWallpapers.first { $0.id == appearance.homeWallpaperID } ?? model.homeWallpapers.first
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let preview = HomeBackgroundView(background: background, palette: palette, dark: scheme == .dark,
                                         customImage: photo?.thumbnail, customColors: appearance.homeColors,
                                         artwork: model.spaceArtwork(for: space.id),
                                         fixedBirdOnRight: appearance.fixedBirdOnRight, zoom: photo?.zoom ?? 100)
            .frame(width: 42, height: 27)
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.ink.opacity(0.14)))
        if active {
            let title = AerL10n.format("Change wallpaper for %@", space.name)
            Button(action: showWallpaper) {
                preview.overlay(alignment: .bottomTrailing) {
                    Image(systemName: "pencil")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(palette.ink)
                        .frame(width: 15, height: 15)
                        .background(palette.floating, in: Circle())
                        .offset(x: 3, y: 3)
                }
            }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier("aer-settings-active-space-wallpaper")
            .inspectTabsLayout("settings-active-space-wallpaper")
        } else {
            preview.accessibilityHidden(true)
        }
    }

    @ViewBuilder private func reorderHandle(for space: BrowserSpace) -> some View {
        if space.id == "default" {
            Color.clear.accessibilityHidden(true)
        } else {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.subtle)
                .frame(width: 20, height: 28)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.listCoordinates))
                        .updating($spaceDrag) { value, drag, _ in
                            drag = SpaceReorderDrag(spaceID: space.id, location: value.location)
                        }
                        .onEnded { value in
                            let drag = SpaceReorderDrag(spaceID: space.id, location: value.location)
                            if let destination = dropTarget(for: drag) {
                                model.moveSpace(space.id, to: destination)
                            }
                        }
                )
                .help(AerL10n.string("Drag to reorder"))
                .accessibilityLabel(AerL10n.string("Drag to reorder"))
                .accessibilityIdentifier("aer-settings-space-drag-\(space.id)")
        }
    }

    private func spaceActions(_ space: BrowserSpace, at index: Int) -> some View {
        let label = AerL10n.format("Actions for %@", space.name)
        return Menu {
            Button(AerL10n.string("Move up")) { model.moveSpace(space.id, by: -1) }
                .disabled(index == 0 || model.previewSpaces[index - 1].id == "default")
            Button(AerL10n.string("Move down")) { model.moveSpace(space.id, by: 1) }
                .disabled(index + 1 == model.previewSpaces.count || model.previewSpaces[index + 1].id == "default")
            Divider()
            Button(AerL10n.string("Remove Space…"), role: .destructive) { spaceToRemove = space }
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel(label)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(label)
        .accessibilityIdentifier("aer-settings-space-actions-\(space.id)")
    }

    private var rule: some View {
        Rectangle().fill(palette.rule).frame(height: 1).accessibilityHidden(true)
    }
}

private struct SpaceReorderDrag {
    let spaceID: String
    let location: CGPoint
}

private struct SpaceRowFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct SpaceDraft {
    let spaceID: String?
    var name: String
    var symbol: String
    var color: Int

    init(space: BrowserSpace? = nil) {
        spaceID = space?.id
        name = space?.name ?? ""
        symbol = space?.symbol ?? SpaceMarkers.stack.symbol
        color = space?.color ?? 0
    }

    var canSave: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf8.count <= 256
    }
}

struct SpaceSettingsEditor: View {
    @Environment(\.colorScheme) private var scheme
    let dismiss: () -> Void
    @FocusState private var nameFocused: Bool
    @State var draft: SpaceDraft
    let palette: AerPalette
    let interfaceAnimations: Bool
    let save: (SpaceDraft) -> Void

    var body: some View {
        GeometryReader { bounds in
            // Center the expanded editor once. Shorter modes collapse from the bottom.
            let top = max(12, (bounds.size.height - 420) / 2)
            panel(compact: bounds.size.height < 444)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, top)
                .padding(.bottom, 12)
        }
        .task {
            // Wait for the field to join the existing Settings window's responder chain.
            await Task.yield()
            if !Task.isCancelled { nameFocused = true }
        }
        .onExitCommand(perform: dismiss)
    }

    private func panel(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: 16) {
            Text(AerL10n.string(draft.spaceID == nil ? "New Space" : "Edit Space"))
                .font(.system(size: 20, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .inspectTabsLayout("settings-space-title")
            HStack(spacing: 10) {
                SpaceMark(symbol: draft.symbol, color: draft.color, size: 24, hasTile: true)
                    .frame(width: 48, height: 48)
                    .background(SpaceMarkers.tile(draft.color, scheme: scheme, opacity: 0.12),
                                in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityHidden(true)
                TextField(AerL10n.string("Name"), text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .accessibilityIdentifier("aer-settings-space-name")
            }
            let picker = SpaceIconPicker(symbol: $draft.symbol, color: $draft.color, interfaceAnimations: interfaceAnimations)
            if compact {
                ScrollView { picker.padding(.vertical, 4) }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                picker
            }
            HStack {
                Spacer()
                Button(action: dismiss) {
                    Text(AerL10n.string("Cancel")).padding(.horizontal, 14).frame(height: 30)
                }
                .keyboardShortcut(.cancelAction)
                Button {
                    save(draft)
                    dismiss()
                } label: {
                    Text(AerL10n.string(draft.spaceID == nil ? "Create" : "Save"))
                        .padding(.horizontal, 16).frame(height: 30)
                        .foregroundStyle(palette.canvas)
                        .background(palette.ink, in: Capsule())
                        .opacity(draft.canSave ? 1 : 0.4)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.canSave)
                .accessibilityIdentifier("aer-settings-space-save")
            }
            .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 15))
            .font(.system(size: 13, weight: .medium))
        }
        .padding(24)
        .frame(width: 380)
        .background {
            shape.fill(palette.floating).shadow(color: palette.shadow, radius: 20, y: 8)
        }
        .overlay(shape.strokeBorder(palette.rule).allowsHitTesting(false))
        .inspectTabsLayout("settings-space-editor")
    }
}
