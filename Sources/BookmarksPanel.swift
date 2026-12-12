import SwiftUI

@MainActor struct BrowserBookmarksBar: View {
    private static let contentHeight: CGFloat = 32
    private static let bottomInset: CGFloat = 1
    static let height = contentHeight + bottomInset

    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Binding var presented: Bool

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if model.bookmarks.isEmpty {
                    Button { model.toggleBookmarksPanel($presented) } label: {
                        Label(AerL10n.string("Bookmarks"), systemImage: "bookmark")
                            .padding(.horizontal, 8).frame(height: 25)
                    }
                    .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 6))
                    .disabled(!model.canShowBookmarksPanel)
                }
                ForEach(model.bookmarks) { bookmark in
                    let title = bookmark.title.isEmpty ? bookmark.url.displayHost : bookmark.title
                    Button {
                        guard let url = URL(string: bookmark.url) else { return }
                        model.navigate(url)
                    } label: {
                        Label(title, systemImage: "bookmark")
                            .lineLimit(1)
                            .frame(maxWidth: 162)
                            .padding(.horizontal, 8)
                            .frame(height: 25)
                    }
                    .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 6))
                    .help(title)
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 16)
            .frame(height: Self.contentHeight)
        }
        .scrollIndicators(.hidden)
        .frame(height: Self.contentHeight)
        .background(palette.canvas.opacity(0.82))
        .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 1).allowsHitTesting(false) }
        .padding(.bottom, Self.bottomInset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("Bookmarks bar"))
    }
}

@MainActor struct BookmarksButton: View {
    @Environment(\.toolbarDockActionGate) private var canAct
    @Environment(\.toolbarDockPaintOpacity) private var dockPaint
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Binding var presented: Bool
    var controlWidth: CGFloat = 32

    var body: some View {
        Button { if canAct?() != false { model.toggleBookmarksPanel($presented) } } label: {
            Image(systemName: "bookmark")
                .font(.system(size: 17, weight: .regular))
                .frame(width: controlWidth, height: 32).contentShape(Rectangle())
        }
        .aerInteractive(selection: presented ? palette.accent : nil)
        .foregroundStyle((presented ? palette.accent : palette.subtle).opacity(dockPaint))
        .help(AerL10n.string("Bookmarks"))
        .accessibilityLabel(AerL10n.string("Bookmarks"))
        .accessibilityIdentifier("aer-bookmarks")
        .disabled(!model.canShowBookmarksPanel)
        .popover(isPresented: $presented, arrowEdge: .top) {
            BookmarksPanel(model: model, palette: palette, dismiss: { presented = false })
                .onExitCommand { presented = false }
        }
        .onChange(of: model.panel) { _, panel in if panel != nil { presented = false } }
        .onChange(of: model.welcomePresented) { _, showing in if showing { presented = false } }
    }
}

private extension BrowserModel {
    var canShowBookmarksPanel: Bool { !welcomePresented && !preparingWelcome && !dataImportBusy }

    func toggleBookmarksPanel(_ presented: Binding<Bool>) {
        guard canShowBookmarksPanel else { return }
        if !presented.wrappedValue {
            panel = nil
            dismissTabs(restoreSearch: false)
            if !isNewPage { dismissSearch() }
        }
        presented.wrappedValue.toggle()
    }
}

@MainActor private struct BookmarksPanel: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let dismiss: () -> Void
    @State private var error: String?

    private var current: PageRecord? { model.activePage }
    private var isSaved: Bool { current.map { page in model.bookmarks.contains { $0.url == page.url } } ?? false }
    private var canSave: Bool {
        guard let url = current?.url, let parsed = URL(string: url) else { return false }
        return AddressResolver().resolveExternal(parsed) != nil && !isSaved && !model.bookmarksBusy
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(AerL10n.string("Bookmarks")).font(.system(size: 15, weight: .semibold))
                if !model.bookmarks.isEmpty {
                    Text(model.bookmarks.count.formatted()).font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.subtle)
                }
                Spacer()
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(AerControlButtonStyle(palette: palette)).foregroundStyle(palette.subtle)
                    .help(AerText.close).accessibilityLabel(AerText.close)
            }.padding(.horizontal, 18).frame(height: 50)

            Button {
                guard let page = current else { return }
                Task { await perform { try await model.addBookmark(url: page.url, title: page.title) } }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isSaved ? "checkmark" : "plus").frame(width: 18)
                    Text(AerL10n.string(isSaved ? "Page saved" : "Save current page"))
                    Spacer()
                }.font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).frame(height: 38).contentShape(Rectangle())
            }
            .buttonStyle(AerControlButtonStyle(palette: palette))
            .foregroundStyle(canSave ? palette.accent : palette.subtle)
            .disabled(!canSave)
            .accessibilityIdentifier("aer-bookmarks-save")
            .padding(.horizontal, 8)
            Rectangle().fill(palette.rule).frame(height: 1).padding(.horizontal, 18).padding(.top, 8)
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true).padding(16)
            }
            if model.bookmarks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bookmark").font(.system(size: 22)).foregroundStyle(palette.accent)
                    Text(AerL10n.string("No bookmarks yet")).font(.system(size: 13, weight: .medium))
                    Text(AerL10n.string("Save a page to find it here later."))
                        .font(.system(size: 11)).foregroundStyle(palette.subtle)
                }.frame(maxWidth: .infinity).padding(.vertical, 32)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(model.bookmarks) { bookmark in
                            HStack(spacing: 4) {
                                Button {
                                    guard let url = URL(string: bookmark.url) else { return }
                                    dismiss()
                                    model.navigate(url)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "bookmark.fill").font(.system(size: 12))
                                            .foregroundStyle(palette.accent).frame(width: 18)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(bookmark.title.isEmpty ? bookmark.url.displayHost : bookmark.title)
                                                .font(.system(size: 12, weight: .medium)).foregroundStyle(palette.ink).lineLimit(1)
                                            Text(bookmark.url.displayHost).font(.system(size: 11))
                                                .foregroundStyle(palette.subtle).lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }.padding(.leading, 10).frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                                }.buttonStyle(AerControlButtonStyle(palette: palette))
                                Button {
                                    Task { await perform { try await model.removeBookmark(bookmark.id) } }
                                } label: {
                                    Image(systemName: "trash").font(.system(size: 12)).frame(width: 30, height: 30).contentShape(Rectangle())
                                }.buttonStyle(AerControlButtonStyle(palette: palette)).foregroundStyle(palette.subtle)
                                    .disabled(model.bookmarksBusy)
                                    .help(AerL10n.string("Remove bookmark"))
                                    .accessibilityLabel(AerL10n.format("Remove bookmark: %@", bookmark.title))
                            }
                        }
                    }.padding(8)
                }.frame(maxHeight: 300)
            }
        }
        .frame(width: 340)
        .background(palette.floating)
        .foregroundStyle(palette.ink)
    }
    private func perform(_ action: () async throws -> Void) async {
        do { try await action(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}
