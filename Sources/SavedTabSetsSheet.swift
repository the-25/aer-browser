import AppKit
import SwiftUI

#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
@MainActor struct SavedTabSetsSheet: View {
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
        guard model.canManageSavedTabSets, parent.attachedSheet == nil else { return }
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = AerL10n.string("Saved Tab Sets")
        sheet.titleVisibility = .hidden
        sheet.isReleasedWhenClosed = false
        sheet.contentViewController = NSHostingController(rootView: SavedTabSetsSheet(model: model, dismiss: {
            [weak parent, weak sheet] in
            if let sheet, parent?.attachedSheet === sheet { parent?.endSheet(sheet) }
        }))
        parent.beginSheet(sheet)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .center, spacing: 11) {
                Image(systemName: "square.on.square")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 39, height: 39)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(AerL10n.string("Saved Tab Sets")).font(.title2.weight(.semibold))
                    Text(AerL10n.string("Save tabs from this Space to reopen later."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(AerL10n.format("Web pages in this Space: %d", model.savableTabSetCount))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                HStack(spacing: 9) {
                    TextField(AerL10n.string("Name"), text: $name)
                        .textFieldStyle(.roundedBorder)
                    Button(AerL10n.string("Save"), action: save)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.savableTabSetCount == 0 || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text(AerL10n.string("Saving leaves your tabs open. Private tabs are never included."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if sets.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "tray").font(.system(size: 20)).foregroundStyle(.tertiary)
                    Text(AerL10n.string("No saved tab sets yet")).font(.callout.weight(.medium))
                    Text(AerL10n.string("Saved sets stay on this Mac.")).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(sets) { set in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(set.name).font(.callout.weight(.medium)).lineLimit(1)
                                    Text(AerL10n.format("Pages: %d", set.tabs.count) + "  ·  " +
                                         set.savedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(AerL10n.string("Open")) { open(set.id) }
                                    .help(AerL10n.string("Open in the current Space without replacing tabs."))
                                Button { pendingRemoval = set } label: {
                                    Image(systemName: "trash")
                                }
                                .help(AerL10n.string("Remove saved set"))
                                .accessibilityLabel(AerL10n.string("Remove saved set"))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(AerL10n.string("Close"), action: dismiss).keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 510, height: 375)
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
#endif
