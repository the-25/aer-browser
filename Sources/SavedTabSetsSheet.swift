import AppKit
import SwiftUI

#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
@MainActor struct SavedTabSetsSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.aerPowerSavingMotion) private var powerSaving
    @FocusState private var editing: Bool
    @State private var hovered: UUID?
    let model: BrowserModel
    let dismiss: () -> Void
    @State private var sets: [SavedTabSet] = []
    @State private var name: String
    @State private var error: String?
    @State private var pendingRemoval: SavedTabSet?

    init(model: BrowserModel, dismiss: @escaping () -> Void) {
        self.model = model
        self.dismiss = dismiss
        _name = State(initialValue: model.previewSpaces.first(where: { $0.id == model.previewSpaceID })?.name ?? "")
    }

    static func present(for model: BrowserModel, in parent: NSWindow) {
        guard model.canManageSavedTabSets, model.panel == nil,
              parent.attachedSheet == nil else { return }
        model.dismissTabs(restoreSearch: false)
        model.dismissSearch()
        model.panel = .savedTabSets
    }

    private var palette: AerPalette { AerPalette(scheme, neutral: true) }
    private var motion: Animation? {
        AerControlMotion.panel(reduceMotion: reduceMotion || powerSaving || !model.preferences.appearance.interfaceAnimations)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "square.stack").font(.system(size: 16, weight: .medium))
                    .accessibilityHidden(true)
                Text(AerL10n.string("Saved Tab Sets"))
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if !sets.isEmpty {
                    Text("\(sets.count)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .padding(.horizontal, 7).frame(height: 19)
                        .background(palette.ink.opacity(0.09), in: Capsule())
                }
                Spacer()
                Button(action: dismiss) {
                    AerIcon(.close).frame(width: 13, height: 13)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .help(AerText.close).accessibilityLabel(AerText.close)
            }
            .padding(.leading, 5)
            editor
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if sets.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "tray").font(.system(size: 20)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AerL10n.string("No saved tab sets yet")).font(.callout.weight(.medium))
                        Text(AerL10n.string("Saved sets stay on this Mac.")).font(.system(size: 11))
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(sets) { set in
                                savedRow(set).id(set.id)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: CGFloat(min(sets.count, 4) * 62 - 6))
                    .onChange(of: sets.first?.id) { _, first in
                        if let first { reader.scrollTo(first, anchor: .top) }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 446)
        .foregroundStyle(palette.ink)
        .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 13, pressScale: motion == nil ? 1 : 0.97))
        .animation(motion, value: sets.map(\.id))
        .onAppear(perform: reload)
        .alert(AerL10n.string("Remove saved set?"), isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { set in
            Button(AerL10n.string("Remove"), role: .destructive) { remove(set.id) }
            Button(AerL10n.string("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(AerL10n.string("Open tabs won't be closed."))
        }
    }

    private var editor: some View {
        let count = model.savableTabSetCount
        let canSave = count > 0 && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 9) {
            Text(AerL10n.format("Web pages in this Space: %d", count))
                .font(.system(size: 12, weight: .medium))
            HStack(spacing: 8) {
                TextField(AerL10n.string("Name"), text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .focused($editing)
                    .onSubmit { if canSave { save() } }
                    .padding(.horizontal, 12).frame(height: 34)
                    .background(palette.floating.opacity(0.8), in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.ink.opacity(editing ? 0.45 : 0.10)).allowsHitTesting(false))
                    .animation(motion, value: editing)
                Button(action: save) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus").accessibilityHidden(true)
                        Text(AerL10n.string("Save"))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.canvas)
                    .padding(.horizontal, 14).frame(height: 34)
                    .background(palette.ink, in: Capsule())
                }
                .disabled(!canSave)
            }
            Text(AerL10n.string("Saving leaves your tabs open. Private tabs are never included."))
                .font(.system(size: 11)).foregroundStyle(palette.ink.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(plate(emphasized: true))
    }

    private func plate(emphasized: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let opacity = reduceTransparency ? 1.0 : (emphasized ? 0.42 : 0.26)
        return shape.fill(palette.floating.opacity(opacity))
            .overlay(shape.fill(palette.ink.opacity(emphasized ? 0.055 : 0.025)))
            .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.12 : 0.55)))
    }

    private func savedRow(_ set: SavedTabSet) -> some View {
        let active = hovered == set.id
        return HStack(spacing: 8) {
            TabSetPreview(model: model, set: set, palette: palette, spread: active && motion != nil)
                .frame(width: 60, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(set.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(AerL10n.format("Pages: %d", set.tabs.count) + "  ·  " +
                     set.savedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.9)
                    .foregroundStyle(palette.ink.opacity(0.82))
            }
            Spacer(minLength: 0)
            Button { open(set.id) } label: {
                Text(AerL10n.string("Open")).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(palette.ink.opacity(0.09), in: Capsule())
            }
            .help(AerL10n.string("Open in the current Space without replacing tabs."))
            Button { pendingRemoval = set } label: {
                Image(systemName: "trash").font(.system(size: 13)).frame(width: 28, height: 28)
            }
            .help(AerL10n.string("Remove saved set"))
            .accessibilityLabel(AerL10n.string("Remove saved set"))
        }
        .padding(.horizontal, 9).frame(height: 56)
        .background(plate(emphasized: active))
        .onHover { inside in
            if inside { hovered = set.id }
            else if active { hovered = nil }
        }
        .animation(motion, value: active)
    }

    private func reload() {
        do { sets = try model.savedTabSets(); error = nil }
        catch { show(error) }
    }

    private func save() {
        do { try model.saveTabSet(named: name); reload() }
        catch { show(error) }
    }

    private func open(_ id: UUID) {
        do {
            guard try model.restoreTabSet(id) else { throw SavedTabSetError.unavailable }
            dismiss()
        } catch { show(error) }
    }

    private func remove(_ id: UUID) {
        do { _ = try model.deleteTabSet(id); reload() }
        catch { show(error) }
    }

    private func show(_ error: Error) {
        self.error = (error as? SavedTabSetError)?.localizedDescription ?? SavedTabSetError.storage.localizedDescription
    }
}

/// Use only the local favicon cache. Resolve once per visible set, outside typing and hover updates.
@MainActor private struct TabSetPreview: View {
    let model: BrowserModel
    let set: SavedTabSet
    let palette: AerPalette
    let spread: Bool
    @State private var icons: [NSImage?] = []

    var body: some View {
        let tabs = Array(set.tabs.prefix(3))
        ZStack {
            ForEach(tabs.indices, id: \.self) { index in
                let offset = CGFloat(index) - CGFloat(tabs.count - 1) / 2
                Group {
                    if icons.indices.contains(index), let icon = icons[index] {
                        Image(nsImage: icon).resizable().scaledToFit()
                    } else {
                        let host = URL(string: tabs[index].url)?.host ?? ""
                        let domain = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                        Text(String(domain.prefix(1)).uppercased()).font(.system(size: 12, weight: .semibold))
                    }
                }
                .frame(width: 16, height: 16)
                .padding(5)
                .background(palette.floating, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.rule))
                .shadow(color: palette.shadow, radius: 2, y: 1)
                .rotationEffect(.degrees(Double(offset) * (spread ? 0 : 11)))
                .offset(x: offset * (spread ? 17 : 13), y: abs(offset) * (spread ? 0 : 3))
                .zIndex(-Double(index))
            }
        }
        .accessibilityHidden(true)
        .task(id: set.id) {
            icons = tabs.map { tab in
                model.homeSiteIcon(Bookmark(id: tab.url, title: tab.title, url: tab.url))
            }
        }
    }
}
#endif
