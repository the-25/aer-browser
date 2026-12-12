import SwiftUI

@MainActor
struct SettingsSpacesView: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Binding var showSpaceButtons: Bool
    @Binding var showOnNewTabs: Bool
    @Binding var askExternalLinkSpace: Bool
    @State private var editor: SpaceDraft?
    @State private var spaceToRemove: BrowserSpace?
    @State private var spaceRowFrames: [String: CGRect] = [:]
    @GestureState private var spaceDrag: SpaceReorderDrag?

    private static let listCoordinates = "aer-space-list"

    private var canReorder: Bool { model.canManageSpaces && model.previewSpaces.count > 2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup("Your spaces", palette: palette) {
                HStack(spacing: 12) {
                    Text(AerL10n.string(model.previewSpaces.count >= 9
                        ? "You can have up to nine spaces."
                        : "Keep separate sets of open and pinned tabs."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.subtle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(AerL10n.string("Create Space…")) { editor = SpaceDraft() }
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
            SettingsGroup("Toolbar", palette: palette) {
                Toggle(isOn: $showSpaceButtons) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AerL10n.string("Show individual space buttons"))
                        Text(AerL10n.string("Switch spaces directly from the toolbar when there is room."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.subtle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .accessibilityLabel(AerL10n.string("Show individual space buttons"))
                .accessibilityHint(AerL10n.string("Switch spaces directly from the toolbar when there is room."))
                .id("space-buttons")
                .accessibilityIdentifier("aer-settings-space-buttons")
                rule
                Toggle(isOn: $showOnNewTabs) {
                    Text(AerL10n.string("Show Spaces on new tabs"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .id("spaces-on-new-tabs")
                .accessibilityIdentifier("aer-settings-spaces-on-new-tabs")
            }
            .toggleStyle(.switch)
            .disabled(!model.canManageSpaces || !model.hasCustomSpaces)
            SettingsGroup("External links", palette: palette) {
                Toggle(isOn: $askExternalLinkSpace) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AerL10n.string("Ask which space to use for external links"))
                        Text(AerL10n.string("Ask only when there is more than one space and no host rule matches."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.subtle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .disabled(!model.canManageSpaces)
                .accessibilityIdentifier("aer-settings-ask-external-link-space")
                .inspectTabsLayout("settings-ask-external-link-space")
                .id("ask-external-link-space")
                rule
                Text(AerL10n.string(model.hasCustomSpaces || !model.spaceLinkRules.isEmpty
                    ? "Apply a rule only when a link to this exact host opens from another app."
                    : "Create another space to route links from other apps."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                    .padding(14)
                if model.hasCustomSpaces || !model.spaceLinkRules.isEmpty {
                    SettingsSpaceLinkRules(model: model, palette: palette)
                }
            }
            .id("space-link-rules")
        }
        .sheet(item: $editor) { draft in
            SpaceSettingsEditor(draft: draft, palette: palette) { updated in
                if let id = updated.spaceID {
                    model.updateSpace(id, name: updated.name, symbol: updated.symbol, color: updated.color)
                } else {
                    model.previewCreateSpace(name: updated.name, symbol: updated.symbol, color: updated.color, activate: false)
                }
            }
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
        HStack(spacing: 12) {
            if canReorder {
                reorderHandle(for: space)
                    .frame(width: 16, height: 26)
            }
            spaceMark(symbol: space.symbol, color: space.color)
                .frame(width: 32, height: 32)
                .background(palette.shade, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(space.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .help(space.name)
                if space.id == model.previewSpaceID || space.id == "default" {
                    Text(AerL10n.string(space.id == model.previewSpaceID ? "Active space" : "Main space"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.subtle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("⌥⌘\(index + 1)")
                .font(.system(size: 12).monospaced())
                .foregroundStyle(palette.subtle)
                .fixedSize()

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

private struct SpaceDraft: Identifiable {
    let spaceID: String?
    var id: String { spaceID ?? "new-space" }
    var name: String
    var symbol: String
    var color: Int

    init(space: BrowserSpace? = nil) {
        spaceID = space?.id
        name = space?.name ?? ""
        symbol = space?.symbol ?? SpaceMarkers.symbols[0]
        color = space?.color ?? 0
    }

    var canSave: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf8.count <= 256
    }
}

private struct SpaceSettingsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State var draft: SpaceDraft
    let palette: AerPalette
    let save: (SpaceDraft) -> Void

    private static let iconNames = ["Stack", "Home", "Briefcase", "Book", "Heart", "Sparkles"]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AerL10n.string(draft.spaceID == nil ? "New Space" : "Edit Space"))
                .font(.system(size: 20, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            TextField(AerL10n.string("Name"), text: $draft.name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .accessibilityIdentifier("aer-settings-space-name")
            VStack(alignment: .leading, spacing: 8) {
                Text(AerL10n.string("Choose an icon or a color dot for the toolbar."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                HStack(spacing: 6) {
                    ForEach(Array(SpaceMarkers.symbols.enumerated()), id: \.element) { index, symbol in
                        markerChoice(AerL10n.string(Self.iconNames[index]), symbol: symbol, color: draft.color,
                                     selected: draft.symbol == symbol) { draft.symbol = symbol }
                    }
                }
                HStack(spacing: 6) {
                    ForEach(SpaceMarkers.colors.indices, id: \.self) { index in
                        markerChoice(AerL10n.format("Color %d", index + 1), symbol: "", color: index,
                                     selected: draft.symbol.isEmpty && draft.color == index) {
                            draft.symbol = ""
                            draft.color = index
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(AerL10n.string("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(AerL10n.string(draft.spaceID == nil ? "Create" : "Save")) {
                    save(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.canSave)
                .accessibilityIdentifier("aer-settings-space-save")
            }
        }
        .padding(24)
        .frame(width: 380)
        .defaultFocus($nameFocused, true)
    }

    private func markerChoice(_ label: String, symbol: String, color: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            spaceMark(symbol: symbol, color: color)
                .frame(width: 34, height: 32)
                .background(selected ? palette.shade : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(selected ? palette.ink : palette.rule)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(label)
    }
}

@ViewBuilder private func spaceMark(symbol: String, color: Int) -> some View {
    if symbol.isEmpty {
        Circle().fill(SpaceMarkers.colors[color]).frame(width: 13, height: 13)
    } else {
        Image(systemName: symbol).font(.system(size: 14, weight: .medium))
    }
}
