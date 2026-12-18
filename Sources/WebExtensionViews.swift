import AppKit
import SwiftUI
import WebKit

@available(macOS 15.4, *)
extension ExtensionLibrary: BrowserExtensionHost {}

/// Keep the progress slot fixed and stop ticking while the permission sheet
/// is open or the browser's motion policy calls for a static indicator.
private struct StoreProgress: View {
    let paused: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { tick in
            let turn = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            ZStack {
                Circle().strokeBorder(lineWidth: 1.5).opacity(0.2)
                Circle().inset(by: 0.75).trim(from: 0, to: 0.72)
                    .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360 - 90))
            }
            .transaction { $0.animation = nil }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AerL10n.string("Checking extension…"))
    }
}

@available(macOS 15.4, *)
@MainActor struct StoreToolbarBadge: View {
    let phase: ExtensionToolbarPhase
    let items: [ExtensionLibrary.Item]
    let paused: Bool
    let animates: Bool
    let compact: Bool

    var body: some View {
        let caption = AerL10n.string("Add to aer.")
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let measured = ceil((caption as NSString).size(withAttributes: [.font: font]).width) + 12
        HStack(spacing: 0) {
            Text(verbatim: caption).font(.system(size: 12, weight: .semibold))
                .fixedSize().padding(.leading, 10)
                .opacity(phase == .offer ? 1 : 0)
                .frame(width: phase.captionWidth(compact ? 0 : measured), alignment: .leading)
                .clipped().accessibilityHidden(true)
            ZStack {
                if phase == .checking {
                    StoreProgress(paused: paused || !animates).frame(width: 16, height: 16)
                        .transition(.opacity)
                } else if phase == .library, items.count == 1, let item = items.first, let icon = item.icon {
                    Image(nsImage: icon).resizable().scaledToFit().frame(width: 18, height: 18)
                        .opacity(item.enabled ? 1 : 0.55).transition(.opacity)
                } else {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 13, weight: .medium)).transition(.opacity)
                }
            }
            .frame(width: 30, height: 30)
            .inspectTabsLayout("store-icon-slot")
            .animation(animates ? .easeInOut(duration: 0.15) : nil, value: phase)
        }
        .frame(height: 30)
        .contentShape(Capsule())
    }
}

@available(macOS 15.4, *)
private struct PanelWebContent: NSViewRepresentable {
    let panel: StoreSidePanel
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ container: NSView, context: Context) {
        guard !panel.closed, panel.page.superview !== container else { return }
        panel.page.frame = container.bounds
        panel.page.autoresizingMask = [.width,.height]
        container.addSubview(panel.page)
    }
}

@available(macOS 15.4, *)
private struct SignedSidePanel: View {
    @ObservedObject var panel: StoreSidePanel
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sidebar.right").foregroundStyle(.secondary)
                Text(verbatim: panel.name).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Button(action:close) {
                    Image(systemName:"xmark").frame(width:22,height:22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(AerL10n.string("Close side panel"))
                .accessibilityLabel(AerL10n.string("Close side panel"))
                .accessibilityIdentifier("aer-close-extension-panel")
            }
            .padding(.leading,12).padding(.trailing,8).frame(height:34)
            Divider()
            if panel.failed {
                Text(AerL10n.string("Could not open the extension."))
                    .foregroundStyle(.secondary).padding().frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                PanelWebContent(panel:panel).frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .background(Color(nsColor:.windowBackgroundColor))
        .overlay(alignment:.leading) { Divider() }
        .accessibilityIdentifier("aer-extension-panel-" + panel.id)
    }
}

@available(macOS 15.4, *)
struct StorePanelShelf: View {
    @ObservedObject var library: ExtensionLibrary
    var body: some View {
        if let panel = library.activePanel {
            SignedSidePanel(panel:panel,close:library.closePanel).id(ObjectIdentifier(panel))
        }
    }
}

@available(macOS 15.4, *)
private enum ExtensionNotice {
    @MainActor static func title(_ item: ExtensionLibrary.Item) -> String {
        item.domainFilters == nil ? item.name : AerL10n.string("Filters from") + " " + item.name
    }

    @MainActor static func capabilities(_ item: ExtensionLibrary.Item) -> [String] {
        if item.basicFiltering {
            return [
                AerL10n.string("Basic: WebKit filters requests in regular tabs using the extension’s built-in rules. Some Chrome rules are unsupported."),
                AerL10n.string("Runs the original worker, timers, script registration and local storage. All-sites access is withheld."),
                AerL10n.string("Click the popup on an HTTPS site to share its hostname only. No page contents, advanced modes or custom filters.")
            ]
        }
        if let lists = item.domainFilters {
            if lists.exceptions != nil {
                return [
                    AerL10n.string("Only filters, not the extension. No code, site access, redirects, header changes or automatic updates."),
                    AerL10n.string("Domains") + ": " + String(lists.domains.count),
                    AerL10n.string("On regular HTTP and HTTPS pages only: third-party scripts, images, styles and fonts requested by the top frame. Only simple domain rules with at least three labels. Exceptions may exclude more requests.")
                ]
            }
            return [
                AerL10n.string("Domain lists") + " (\(lists.names.count)/\(lists.availableCount)): " + lists.names.joined(separator:", "),
                AerL10n.string("Domains") + ": " + String(lists.domains.count),
                AerL10n.string("On all regular HTTP and HTTPS sites, aer. blocks third-party images, scripts, styles and fonts from these domains."),
                AerL10n.string(item.canCompileImage && item.enabled
                    ? "Domain lists run without extension code. The separate optional image compiler never runs automatically."
                    : "Only standalone lists. No extension code, site access, mixed rules, exceptions from other lists or automatic updates.")
            ]
        }
        var labels = item.permissions.compactMap { name -> String? in
            if item.onDemand && (name == "scripting" || name == "activeTab") { return nil }
            if item.originPopup && name == "activeTab" { return nil }
            switch name {
            case "storage": return "Store extension data on this Mac"
            case "webRequest": return "See network requests on the listed sites, including addresses and request data, without changing them"
            case "contextMenus", "menus": return "Add items to context menus"
            case "alarms": return "Schedule background tasks"
            case "scripting": return "Run scripts on the listed sites"
            case "activeTab": return "Use the active tab on these sites when you click the extension"
            default: return name
            }
        }
        if item.panelService != nil {
            labels.insert("Side panel only. No access to browser tabs or page content. Saving the current tab, shortcuts and menus are unavailable.",at:0)
        } else if item.panelPath != nil {
            labels.insert("Local side panel only. Open it from Extensions. No access to tabs or websites.",at:0)
        }
        if item.hasWorker { labels.append("Run a background service worker") }
        if item.hasCommands { labels.append("Run extension commands from the menu on allowed sites. No global shortcuts.") }
        if item.originPopup {
            labels.insert("When you open this popup, it receives only the HTTPS site name. No page text, full address, scripts or automatic site access.",at:0)
        }
        if item.optionalDenied { labels.append("Optional permissions are off, including extra sites or downloads.") }
        if item.onDemand { labels.insert("Read and change the active HTTPS page only when you click this extension.",at:0) }
        if item.toolbarOnly {
            labels.insert("Popup only. Access to all sites, page scripts and background audio are unavailable.", at:0)
        }
        var copy = labels.map { AerL10n.string($0) }
        if let service = item.panelService {
            copy.insert(AerL10n.string("Panel service") + ": https://" + service.apiHost,at:1)
            copy.insert(AerL10n.string("Separate sign-in") + ": https://" + service.accountHost,at:2)
        }
        return copy
    }
}

@MainActor private final class ExtensionAnchor: ObservableObject {
    weak var view: NSView?
}

private struct ExtensionAnchorView: NSViewRepresentable {
    let anchor: ExtensionAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

@available(macOS 15.4, *)
@MainActor struct StoreInstallButton: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var library: ExtensionLibrary
    let id: String?
    let palette: AerPalette
    let animates: Bool
    @State private var request: Task<Void, Never>?
    @StateObject private var anchor = ExtensionAnchor()
    @State private var activationFailed = false
    @State private var explainBasicPage = false
    @State private var awaitingConsent = false
    @State private var showingLibrary = false

    private var phase: ExtensionToolbarPhase {
        ExtensionToolbarPhase.resolve(privateWindow: model.isPrivate, count: library.items.count,
            detailInstalled: id.map { identifier in library.items.contains { $0.id == identifier } },
            checking: request != nil)
    }

    private var transfer: ((ExtensionLibrary.Item) -> Void)? {
        guard !model.isPrivate, model.extensionPage != nil else { return nil }
        return translateSelection
    }

    private var title: String {
        switch phase {
        case .offer: return AerL10n.string("Add to aer.")
        case .checking: return AerL10n.string("Checking extension…")
        default: return AerL10n.string("Extensions")
        }
    }

    var body: some View {
        if phase != .hidden {
            Button {
                if phase == .offer { begin() }
                else if phase == .library { showingLibrary.toggle() }
            } label: {
                ViewThatFits(in: .horizontal) {
                    StoreToolbarBadge(phase: phase, items: library.items, paused: awaitingConsent, animates: animates, compact: false)
                    StoreToolbarBadge(phase: phase, items: library.items, paused: awaitingConsent, animates: animates, compact: true)
                }
                .foregroundStyle(palette.ink)
            }
            .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 15,
                                               pressScale: animates ? 0.96 : 1, hitCornerRadius: 15))
            .background { Capsule().fill(palette.ink.opacity(0.10)) }
            .animation(animates ? .timingCurve(0.22, 0.78, 0.18, 1, duration: 0.26) : nil,
                       value: phase == .offer)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier(phase == .library ? "aer-extensions" : "aer-add-from-store")
            .inspectTabsLayout(phase == .library ? "extensions" : "add-from-store")
            .popover(isPresented: $showingLibrary, arrowEdge: .bottom) {
                InstalledExtensionsList(library: library, activate: activate, translate: transfer, manage: {
                    showingLibrary = false
                    model.manageExtensions()
                })
            }
            .background { ExtensionAnchorView(anchor:anchor).allowsHitTesting(false) }
            .alert(AerL10n.string(explainBasicPage ? "Open the extension on a regular HTTPS page, not the store or a new tab."
                : "Could not open the extension."), isPresented:$activationFailed) {
                Button("OK", role:.cancel) {}
            }
            .onChange(of: id) { _, _ in resetTransientState() }
            .onDisappear { resetTransientState() }
        }
    }

    private func activate(_ item: ExtensionLibrary.Item, options: Bool) {
        showingLibrary = false
        guard !model.isPrivate, item.enabled, let view = anchor.view else { return }
        let original = model.activeID
        let page = model.extensionPage
        let generation = page?.navigationGeneration
        let url = page?.webView.url
        Task { @MainActor in
            await Task.yield()
            guard model.activeID == original, view.window?.isVisible == true else { return }
            explainBasicPage=item.siteNameOnly
            if (item.onDemand || item.siteNameOnly) && !options {
                guard let page, model.extensionPage === page, generation == page.navigationGeneration,
                      url == page.webView.url, NSApp.isActive,
                      view.window?.isKeyWindow == true || view.window?.isMainWindow == true else {
                    activationFailed = true
                    return
                }
            }
            do { try library.showAction(id:item.id, from:view, options:options, activePage:page?.webView) }
            catch ExtensionLimit.access { activationFailed = true }
            catch { explainBasicPage=false; activationFailed = true }
        }
    }

    private func translateSelection(_ item: ExtensionLibrary.Item) {
        showingLibrary = false
        guard item.canReceiveSelection, !model.isPrivate, let page = model.extensionPage,
              let anchor = anchor.view, let window = page.webView.window else { return }
        let tab = model.activeID
        let generation = page.navigationGeneration
        let url = page.webView.url
        let isCurrent = { @MainActor [weak model, weak page, weak window] in
            guard let model, let page, let window else { return false }
            return NSApp.isActive && window.isVisible && !model.isPrivate && model.activeID == tab &&
                model.extensionPage === page && page.webView.window === window &&
                page.navigationGeneration == generation && page.webView.url == url
        }
        Task { @MainActor in
            await Task.yield()
            guard isCurrent() else { return }
            do {
                _ = try await library.shareSelection(id:item.id,from:anchor,page:page.webView,isCurrent:isCurrent) { text in
                    guard isCurrent(), window.attachedSheet == nil, window.isMainWindow || window.isKeyWindow else { return false }
                    let alert = NSAlert()
                    alert.messageText = AerL10n.string("Share this text with Google Translate?")
                    alert.informativeText = text + "\n\n" + AerL10n.string("Only this selection goes to the extension. Press Return in its popup to translate.")
                    alert.addButton(withTitle:AerL10n.string("Send to Google Translate")).keyEquivalent = ""
                    alert.addButton(withTitle:AerL10n.string("Cancel")).keyEquivalent = "\u{1b}"
                    return await alert.beginSheetModal(for:window) == .alertFirstButtonReturn && isCurrent()
                }
            } catch {
                guard isCurrent(), window.attachedSheet == nil else { return }
                let message: String
                switch error {
                case ExtensionLibrary.SelectionError.noText:
                    message = "Select regular page text (up to 400 characters), not a field or editor."
                case ExtensionLibrary.SelectionError.stale:
                    message = "The page or selection changed. Select the text again."
                default: message = "Could not open the extension."
                }
                let issue = NSAlert()
                issue.messageText = AerL10n.string(message)
                await issue.beginSheetModal(for:window)
            }
        }
    }

    private func resetTransientState() {
        request?.cancel()
        showingLibrary = false
    }

    private func begin() {
        guard let id, request == nil, phase == .offer, !library.working, let page = model.extensionPage,
              let window = page.webView.window, window.isKeyWindow, window.attachedSheet == nil,
              StoreSite.extensionID(page.webView.url) == id else { return }
        let generation = page.navigationGeneration
        let originalURL = page.webView.url
        let isCurrent = { @MainActor [weak model, weak page, weak window] in
            guard let model, let page, let window, window.isVisible, model.extensionPage === page,
                  page.webView.window === window, page.navigationGeneration == generation,
                  page.webView.url == originalURL, StoreSite.extensionID(page.webView.url) == id else { return false }
            return true
        }
        request = Task { @MainActor in
            defer { request = nil }
            do {
                var listsOnly=false
                var approvedStyleHost: String?
                _ = try await library.install(id:id,offerBasic:true,isCurrent:isCurrent,listsOnly:{listsOnly},
                                              styleHost:{approvedStyleHost}) { item in
                    guard window.isKeyWindow, window.attachedSheet == nil else { return false }
                    let alert = Self.confirmation(item)
                    let styleField: NSTextField? = item.localStyleMode ? NSTextField(frame:NSRect(x:0,y:0,width:250,height:24)) : nil
                    if let styleField {
                        styleField.placeholderString = "example.com"
                        styleField.setAccessibilityLabel(AerL10n.string("HTTPS hostname"))
                        alert.accessoryView = styleField
                    }
                    awaitingConsent = true
                    defer { awaitingConsent = false }
                    let result = await alert.beginSheetModal(for: window)
                    listsOnly=item.basicFiltering && result == .alertThirdButtonReturn
                    if result == .alertFirstButtonReturn { approvedStyleHost = styleField?.stringValue }
                    return (result == .alertFirstButtonReturn || listsOnly) && NSApp.isActive && isCurrent()
                }
            } catch {
                guard !Task.isCancelled, isCurrent(), window.attachedSheet == nil else { return }
                let alert = NSAlert()
                request = nil
                alert.messageText = AerL10n.string("Extension not added")
                let message: String
                switch error {
                case let limitation as ExtensionLimit: message = limitation.message
                case StoreFailure.signature: message = "Could not verify the extension from the Chrome Web Store."
                case StoreFailure.expandedSize: message = "An unpacked file exceeds 48 MiB or the extension exceeds 96 MiB unpacked."
                case StoreFailure.archive: message = "The extension archive is invalid or exceeds safe extraction limits."
                case StoreFailure.runtimeSize: message = "Executable extensions are limited to 64 MiB."
                case StoreFailure.size: message = "This package exceeds the 88 MiB transfer limit. Executable extensions are limited to 64 MiB."
                case StoreFailure.unsupported: message = "This extension requires features or access that aer. does not support yet."
                case StoreFailure.download, is URLError: message = "Could not download this extension. Try again."
                default: message = "Could not update the installed extensions."
                }
                alert.informativeText = AerL10n.string(message)
                await alert.beginSheetModal(for: window)
            }
        }
    }

    static func confirmation(_ item: ExtensionLibrary.Item) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = AerL10n.string(item.basicFiltering ? "Add uBlock Origin Lite in Basic mode?"
            : item.domainFilters == nil ? "Add this extension?" : "Use only the domain lists?")
        var sections = ["\(ExtensionNotice.title(item)) · \(item.version)", "\(AerL10n.string("Chrome Web Store"))\n\(item.id)"]
        if item.localStyleMode {
            sections.append(AerL10n.string("Enter one HTTPS hostname to let Dark Reader read and recolor pages there. All other sites, subdomains and private windows are excluded. Disable or remove the extension and reload to undo its changes."))
        } else if !item.sites.isEmpty {
            sections.append(AerL10n.string("Read and change pages on:") + "\n" + item.sites.joined(separator:"\n"))
        } else if !item.siteNameOnly && item.domainFilters == nil && item.panelService == nil {
            sections.append(AerL10n.string(item.onDemand ? "Only on click" : "No site access"))
        }
        if item.localSubtitleMode {
            sections.append(AerL10n.string("Local SRT files were verified in the preview. Online subtitle search was not tested."))
        }
        if item.localReaderMode {
            sections.append(AerL10n.string("Only local article reading is verified. Account sign-in, cloud tools, and automatic activation are not enabled."))
        }
        let details = ExtensionNotice.capabilities(item)
        if !details.isEmpty { sections.append(details.map { "• " + $0 }.joined(separator:"\n")) }
        if item.domainFilters != nil {
            sections.append(AerL10n.string("Lists are off in private windows."))
        } else {
            sections.append(AerL10n.string(details.isEmpty ? "No other browser permissions. Private windows are excluded." : "Private windows are excluded."))
        }
        alert.informativeText = sections.joined(separator:"\n\n")
        alert.addButton(withTitle: AerL10n.string(item.basicFiltering ? "Enable Basic"
            : item.domainFilters == nil ? "Add to aer." : "Use lists")).keyEquivalent = ""
        alert.addButton(withTitle: AerL10n.string("Cancel")).keyEquivalent = "\u{1b}"
        if item.basicFiltering { alert.addButton(withTitle:AerL10n.string("Lists only…")).keyEquivalent = "" }
        return alert
    }
}

private struct ExtensionCommands: NSViewRepresentable {
    let items:[NSMenuItem]
    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame:.zero,pullsDown:true)
        button.isBordered = false
        button.setAccessibilityLabel(AerL10n.string("Extension commands"))
        return button
    }
    func updateNSView(_ button:NSPopUpButton,context:Context) {
        let menu = NSMenu()
        let title = NSMenuItem(title:"",action:nil,keyEquivalent:"")
        title.image=NSImage(systemSymbolName:"ellipsis.circle",accessibilityDescription:nil)
        menu.addItem(title)
        for item in items where item.menu == nil { menu.addItem(item) }
        button.menu=menu
    }
}

@available(macOS 15.4, *)
@MainActor struct InstalledExtensionsList: View {
    @ObservedObject var library: ExtensionLibrary
    @State private var failed = false
    private var items: [ExtensionLibrary.Item] { library.items }
    let activate: (ExtensionLibrary.Item, Bool) -> Void
    let translate: ((ExtensionLibrary.Item) -> Void)?
    let manage: () -> Void

    private func name(_ item: ExtensionLibrary.Item) -> some View {
        HStack(spacing:9) {
            Group {
                if let image = item.icon { Image(nsImage: image).resizable().scaledToFit() }
                else { Image(systemName: "puzzlepiece.extension") }
            }.frame(width: 20, height: 20).accessibilityHidden(true)
            Text(verbatim: ExtensionNotice.title(item)).font(.system(size: item.domainFilters == nil ? 13 : 12, weight: .medium))
                .lineLimit(1).truncationMode(.tail).help(ExtensionNotice.title(item))
            Spacer(minLength: 4)
            if item.enabled && (item.hasPopup || item.hasAction) {
                Image(systemName:item.panelPath == nil ? "chevron.right" : "sidebar.right")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AerL10n.string("Extensions")).font(.headline)
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(items) { item in
                        HStack(spacing: 9) {
                            if item.enabled && (item.hasPopup || item.hasAction) {
                                Button { activate(item,false) } label: {
                                    name(item).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).help(AerL10n.string(item.panelPath == nil ? "Open extension" : "Toggle side panel"))
                                .accessibilityIdentifier("aer-open-extension-" + item.id)
                            } else { name(item) }
                            if item.enabled && item.hasOptions {
                                Button { activate(item,true) } label: {
                                    Image(systemName:"gearshape").frame(width:22,height:22)
                                }
                                .buttonStyle(.plain).help(AerL10n.string("Extension options"))
                                .accessibilityLabel(AerL10n.string("Extension options"))
                            }
                            if item.enabled && (item.hasCommands || item.permissions.contains("contextMenus") || item.permissions.contains("menus")) {
                                let menu = library.menuItems(id:item.id)
                                if !menu.isEmpty {
                                    ExtensionCommands(items:menu).frame(width:22,height:22)
                                }
                            }
                            if item.domainFilters != nil {
                                Toggle(AerL10n.string("Enable domain lists"), isOn:Binding(get:{ item.enabled },set:{ enabled in
                                    do { try library.setEnabled(enabled,id:item.id) } catch { failed = true }
                                }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.mini).fixedSize()
                                .disabled(library.working)
                                .accessibilityLabel(AerL10n.string("Enable domain lists") + ": " + item.name)
                                .accessibilityIdentifier("aer-domain-lists-" + item.id)
                            } else {
                                Text(AerL10n.string(item.enabled ? "Enabled" : "Disabled"))
                                    .font(.caption).foregroundStyle(.secondary).fixedSize()
                            }
                        }
                        .frame(height: 24)
                        .inspectTabsLayout("installed-entry-" + item.id)
                        if item.canReceiveSelection, let translate {
                            Button { translate(item) } label: {
                                HStack(spacing:6) {
                                    Image(systemName:"text.quote")
                                    Text(AerL10n.string("Selection → Google Translate"))
                                        .lineLimit(1).minimumScaleFactor(0.86)
                                    Spacer(minLength:0)
                                }
                                .font(.system(size:12,weight:.medium))
                                .frame(height:24).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("aer-share-selection-with-translator")
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(228, CGFloat(max(1, items.count) * 34 - 10 +
                (translate != nil && items.contains(where:{ $0.canReceiveSelection }) ? 34 : 0))))
            Divider()
            Button(action: manage) {
                HStack {
                    Text(AerL10n.string("Manage extensions"))
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("aer-manage-extensions")
        }
        .padding(16).frame(width: 292)
        .alert(AerL10n.string("Could not change extension"), isPresented:$failed) {
            Button("OK", role:.cancel) {}
        }
    }
}

@available(macOS 15.4, *)
@MainActor private struct StoreImageRuleEditor: View {
    @ObservedObject var library: ExtensionLibrary
    let item: ExtensionLibrary.Item
    let palette: AerPalette
    @State private var input = ""
    @State private var review: String?
    @State private var failed = false

    var body: some View {
        let domain = StoreImageRule.normalize(input)
        VStack(alignment:.leading,spacing:7) {
            Divider().padding(.vertical,3)
            Text(AerL10n.string("Image rule · Experimental"))
                .font(.system(size:12,weight:.medium))
            if let saved=item.blockedImageDomain {
                HStack {
                    Text(verbatim:saved).lineLimit(2).textSelection(.enabled)
                    Button(AerL10n.string("Remove image rule")) {
                        do { try library.clearImageRule(id:item.id) } catch { failed=true }
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("aer-image-rule-remove")
                }
            }
            if library.compilingImageFor==item.id {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(AerL10n.string("Compiling locally. This may take a minute."))
                    Button(AerL10n.string("Cancel")) { library.cancelImageCompilation() }
                }
            } else if item.enabled {
                Text(AerL10n.string("Block third-party images from one domain and its subdomains. The compiler runs only after confirmation."))
                    .foregroundStyle(palette.subtle)
                HStack {
                    TextField("ads.example.org",text:$input)
                        .textFieldStyle(.roundedBorder).controlSize(.small)
                        .accessibilityLabel(AerL10n.string("Image source domain"))
                        .accessibilityIdentifier("aer-image-domain")
                        .onChange(of:input) { _,value in
                            if value.count>160 { input=String(value.prefix(160)) }
                        }
                    Button(AerL10n.string("Review…")) { review=domain }
                        .disabled(domain==nil || domain==item.blockedImageDomain)
                        .accessibilityIdentifier("aer-image-rule-review")
                }
                if !input.isEmpty && domain==nil {
                    Text(AerL10n.string("Use a subdomain like ads.example.org, without https:// or a path."))
                        .foregroundStyle(palette.subtle)
                }
            }
        }
        .font(.system(size:12))
        .alert(AerL10n.string("Run the uBlock Origin Lite compiler once?"),
               isPresented:Binding(get:{review != nil},set:{ if !$0 { review=nil } }),
               presenting:review) { approved in
            Button(AerL10n.string("Cancel"),role:.cancel) {}
            Button(AerL10n.string("Compile and apply")) {
                Task { @MainActor in
                    do {
                        let accepted = try await library.compileImageRule(id:item.id,domain:approved,confirm:{ $0==approved })
                        if accepted && StoreImageRule.normalize(input)==approved { input="" }
                    } catch { failed=true }
                }
            }
        } message: { host in
            Text(verbatim:host+"\n\n"+AerL10n.string("Block third-party images from this domain and its subdomains on regular HTTP(S) pages only. Replaces your previous image rule. Private windows are excluded.")+"\n\n"+AerL10n.string("The extension’s background code runs locally in an isolated copy with temporary storage, alarms, scripting and network rules. It receives only the domain, with no website or internet access. This does not install the full extension."))
        }
        .alert(AerL10n.string("Image rule not changed"),isPresented:$failed) {
            Button("OK",role:.cancel) {}
        } message: { Text(AerL10n.string("The isolated compiler could not confirm this rule. Your lists were not changed.")) }
    }
}

@available(macOS 15.4, *)
@MainActor struct StoreExtensionSettings: View {
    @ObservedObject var library: ExtensionLibrary
    let palette: AerPalette
    @State private var toRemove: ExtensionLibrary.Item?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AerL10n.string("Extensions are off in private windows. Reload open pages to apply changes."))
                .font(.system(size: 12)).foregroundStyle(palette.subtle)
            if library.restoreFailures > 0 {
                Text(AerL10n.string("Some saved extensions could not be loaded.")).font(.system(size: 12))
            }
            ForEach(library.items) { item in
                HStack(alignment: .top, spacing: 12) {
                    Group {
                        if let icon = item.icon { Image(nsImage: icon).resizable().scaledToFit() }
                        else { Image(systemName: "puzzlepiece.extension").font(.title2) }
                    }
                    .frame(width: 32, height: 32).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: ExtensionNotice.title(item)).font(.system(size: 14, weight: .medium))
                        Text(verbatim: item.version).font(.caption).foregroundStyle(palette.subtle)
                        if item.siteNameOnly {
                            Text(AerL10n.string(item.basicFiltering ? "Basic network filtering" : "Site name on click"))
                                .font(.system(size:12,weight:.medium)).padding(.top,4)
                        } else if item.domainFilters == nil {
                            Text(AerL10n.string(item.enabled ? "Site access" : "Requested sites (access off)"))
                                .font(.system(size: 12, weight: .medium)).padding(.top, 4)
                            Text(verbatim: item.panelService != nil ? AerL10n.string("No access to browser tabs")
                                : item.sites.isEmpty ? AerL10n.string(item.onDemand ? "Only on click" : "No site access") : item.sites.joined(separator: "\n"))
                                .font(.system(size: 12)).foregroundStyle(palette.subtle).textSelection(.enabled)
                        }
                        Text(verbatim: ExtensionNotice.capabilities(item).joined(separator:"\n"))
                            .font(.system(size: 12)).foregroundStyle(palette.subtle).textSelection(.enabled)
                        if item.canCompileImage {
                            StoreImageRuleEditor(library:library,item:item,palette:palette)
                        }
                    }
                    Spacer(minLength: 8)
                    Toggle(AerL10n.string("Enable extension"), isOn: Binding(get: { item.enabled }, set: { enabled in
                        do { try library.setEnabled(enabled, id: item.id) } catch { failed = true }
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel(AerL10n.string(item.domainFilters == nil ? "Enable extension" : "Enable domain lists") + ": " + item.name)
                    .accessibilityIdentifier("aer-extension-enabled-" + item.id)
                    Button { toRemove = item } label: {
                        Image(systemName: "trash").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain).help(AerL10n.string("Remove"))
                    .accessibilityLabel(AerL10n.string("Remove") + ": " + item.name)
                    .accessibilityIdentifier("aer-extension-remove-" + item.id)
                }
                .padding(16).background(palette.floating, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.rule) }
                .disabled(library.working)
            }
        }
        .alert(AerL10n.string(toRemove?.domainFilters == nil ? "Remove this extension?" : "Remove these lists?"), isPresented: Binding(get: { toRemove != nil },
               set: { if !$0 { toRemove = nil } }), presenting: toRemove) { item in
            Button(AerL10n.string("Remove"), role: .destructive) {
                do { try library.remove(id: item.id) } catch { failed = true }
            }
            Button(AerL10n.string("Cancel"), role: .cancel) {}
        } message: { item in Text(verbatim: ExtensionNotice.title(item)) }
        .alert(AerL10n.string("Could not change extension"), isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
    }
}
