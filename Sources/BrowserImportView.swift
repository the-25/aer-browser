import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BrowserImportAccessRequest: Identifiable, Equatable {
    let id = UUID()
    let browser: ImportBrowser
    let folderURL: URL

    func accepts(_ url: URL) -> Bool {
        url.isFileURL && url.standardizedFileURL.resolvingSymlinksInPath() == folderURL.standardizedFileURL.resolvingSymlinksInPath()
    }
}

@MainActor
final class BrowserImportSession: ObservableObject {
    @Published private(set) var browser: ImportBrowser = .safari
    @Published private(set) var payload: BrowserImportPayload?
    @Published private(set) var preview: BrowserMigrationPreview?
    @Published private(set) var result: BrowserMigrationResult?
    @Published var includeTabs = true
    @Published var includePasswords = false
    @Published var includeCookies = false
    @Published var excludedTabIndices: Set<Int> = []
    @Published var excludedSiteURLs: Set<String> = []
    private var sourceURL: URL?
    private let keyProvider: any SafeStorageKeyProvider
    @Published private(set) var sources: [BrowserImportSource] = []
    @Published var selectedSourceID: String? {
        didSet {
            if oldValue != selectedSourceID, !importing {
                resetReview()
            }
        }
    }
    @Published private(set) var reading = false
    @Published private(set) var importing = false
    @Published private(set) var accessRequest: BrowserImportAccessRequest?
    @Published private(set) var accessStillDenied = false
    @Published private(set) var error: String?
    @Published private(set) var imported = false
    @Published private(set) var manualPreview = false
    @Published var includeHistory = true
    @Published var includeSites = true
    private let homeURL: URL
    private let automaticallyImportProfiles: Bool
    private var authorizedFolder: URL?
    private var readTask: Task<Void, Never>?
    fileprivate var generation = 0
    private enum PendingOperation {
        case discovery
        case read(URL, automaticallyImport: Bool)
    }
    private var pendingOperation: PendingOperation?
    var busy: Bool { reading || importing }
    var needsAccess: Bool { accessRequest != nil }
    var accessFolder: URL { accessRequest?.folderURL ?? BrowserImportSources.accessFolder(for: browser, homeURL: homeURL) }

    init(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
         keyProvider: any SafeStorageKeyProvider = KeychainSafeStorageKeyProvider(),
         automaticallyImportProfiles: Bool = false) {
        self.homeURL = homeURL
        self.keyProvider = keyProvider
        self.automaticallyImportProfiles = automaticallyImportProfiles
    }

    var reviewSourceName: String? {
        guard let sourceURL else { return nil }
        if let source = sources.first(where: { $0.url.standardizedFileURL == sourceURL.standardizedFileURL }) {
            return "\(AerL10n.string(browser.title)) · \(source.title)"
        }
        return sourceURL.lastPathComponent
    }

    var canImport: Bool { !selectedCategories.isEmpty }

    private var selectedCategories: Set<BrowserMigrationCategory> {
        guard let preview else { return [] }
        var categories = preview.availableCategories
        if !includeHistory { categories.remove(.history) }
        if !includeSites || !preview.data.sites.contains(where: { !excludedSiteURLs.contains($0.url) }) {
            categories.remove(.bookmarks)
        }
        if !includeTabs || (!preview.protectedTabs && !preview.tabs.indices.contains(where: { !excludedTabIndices.contains($0) })) {
            categories.remove(.tabs)
        }
        if !includePasswords { categories.remove(.passwords) }
        if !includeCookies { categories.remove(.signIns) }
        return categories
    }

    func resetReview() {
        guard !importing else { return }
        cancelReading()
        payload = nil
        preview = nil
        sourceURL = nil
        result = nil
        error = nil
        imported = false
        manualPreview = false
    }

    func select(_ value: ImportBrowser) {
        guard !busy, value != browser else { return }
        cancelReading()
        browser = value
        sources = []
        selectedSourceID = nil
        authorizedFolder = nil
        payload = nil
        preview = nil
        sourceURL = nil
        result = nil
        error = nil
        accessStillDenied = false
        imported = false
        manualPreview = false
    }

    func cancelReading() {
        generation += 1
        readTask?.cancel()
        readTask = nil
        reading = false
        if accessRequest != nil { error = nil }
        accessRequest = nil
        pendingOperation = nil
        accessStillDenied = false
    }

    /// Discovery starts only after the user requests an import. Multiple browser
    /// profiles require a choice before any history or saved sites are read.
    func importFromBrowser(using model: BrowserModel) {
        guard browser.supportsDirectImport, !busy, !imported else { return }
        if let source = sources.first(where: { $0.id == selectedSourceID }) {
            read(source.url, autoImportUsing: model)
            return
        }
        discover(using: model)
    }

    func startFromBrowser(_ value: ImportBrowser, using model: BrowserModel) {
        guard !busy, value.supportsDirectImport else { return }
        select(value)
        resetReview()
        sources = []
        selectedSourceID = nil
        discover(using: model)
    }

    private func discover(using model: BrowserModel) {
        cancelReading()
        let token = generation
        let browser = browser
        let home = homeURL
        let grant = authorizedFolder
        reading = true
        error = nil
        accessStillDenied = false
        payload = nil
        manualPreview = false
        readTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                let access = grant?.startAccessingSecurityScopedResource() == true
                defer { if access { grant?.stopAccessingSecurityScopedResource() } }
                return Result { try BrowserImportSources.discover(browser: browser, homeURL: home) }
            }.value
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.reading = false
            self.readTask = nil
            switch result {
            case .success(let found):
                self.sources = found
                self.selectedSourceID = found.first?.id
                if found.count == 1, let source = found.first {
                    self.read(source.url, autoImportUsing: model)
                }
            case .failure(let error):
                if let denial = error as? BrowserImportAccessFailure {
                    self.requireAccess(to: denial.folderURL, retrying: .discovery)
                    return
                }
                switch error as? BrowserImportSourceError {
                case .accessRequired:
                    self.requireAccess(to: BrowserImportSources.accessFolder(for: browser, homeURL: home), retrying: .discovery)
                case .notFound: self.error = "No browser data found on this Mac."
                default: self.error = "Could not find a readable browser profile."
                }
            }
        }
    }

    /// The selected folder grant is kept only for this session. Each detached
    /// operation owns its scope, including after cancellation, until it finishes.
    func allowAccess(to folder: URL, requestID: UUID? = nil, using model: BrowserModel) {
        guard !busy, !imported, let request = accessRequest, request.browser == browser,
              requestID == nil || requestID == request.id, let operation = pendingOperation else { return }
        guard request.accepts(folder) else {
            error = "Allow access to the folder already selected by aer."
            return
        }
        authorizedFolder = folder
        resume(operation, using: model)
    }

    func retryAccess(using model: BrowserModel) {
        guard !busy, !imported, accessRequest != nil, let operation = pendingOperation else { return }
        resume(operation, using: model)
    }

    private func resume(_ operation: PendingOperation, using model: BrowserModel) {
        switch operation {
        case .discovery: discover(using: model)
        case .read(let url, let automaticallyImport): read(url, autoImportUsing: automaticallyImport ? model : nil)
        }
    }

    private func requireAccess(to folder: URL, retrying operation: PendingOperation) {
        let request = BrowserImportAccessRequest(browser: browser, folderURL: folder)
        accessStillDenied = authorizedFolder.map(request.accepts) == true
        pendingOperation = operation
        accessRequest = request
        error = accessStillDenied ? "macOS still blocks access. Allow aer in Privacy & Security → Full Disk Access, then try again." : nil
    }

    func read(_ url: URL, autoImportUsing model: BrowserModel? = nil) {
        guard !importing else { return }
        cancelReading()
        let token = generation
        let source = browser
        let grant = authorizedFolder
        let automaticallyImport = automaticallyImportProfiles && model != nil
        reading = true
        payload = nil
        preview = nil
        sourceURL = nil
        result = nil
        error = nil
        accessStillDenied = false
        imported = false
        manualPreview = true
        readTask = Task { [weak self] in
            let readResult = await Task.detached(priority: .userInitiated) {
                let folderAccess = grant?.startAccessingSecurityScopedResource() == true
                let access = url.startAccessingSecurityScopedResource()
                defer {
                    if access { url.stopAccessingSecurityScopedResource() }
                    if folderAccess { grant?.stopAccessingSecurityScopedResource() }
                }
                return Result {
                    try BrowserMigrationPreviewReader.read(at: url, browser: source, inspectProtectedData: !automaticallyImport)
                }
            }.value
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.reading = false
            self.readTask = nil
            switch readResult {
            case .success(let found):
                self.preview = found
                self.payload = found.data
                self.sourceURL = url
                self.includeHistory = !found.data.history.isEmpty
                self.includeSites = !found.data.sites.isEmpty
                self.includeTabs = !found.tabs.isEmpty || (found.protectedTabs && !automaticallyImport)
                self.includePasswords = found.isPasswordFile && found.secrets.passwordCount > 0
                self.includeCookies = false
                self.excludedTabIndices = []
                self.excludedSiteURLs = []
                if automaticallyImport, let model, self.canImport {
                    await self.performImport(using: model)
                }
            case .failure(let error):
                if BrowserImportError.readFailure(for: error) == .accessRequired, source == .other {
                    self.error = "The bookmarks file could not be read. Choose a readable HTML export."
                } else if BrowserImportError.readFailure(for: error) == .accessRequired {
                    self.requireAccess(to: url.hasDirectoryPath ? url : url.deletingLastPathComponent(),
                                       retrying: .read(url, automaticallyImport: model != nil))
                } else {
                    self.error = (error as? BrowserImportError)?.errorDescription ?? "Unable to read this data. Choose another file."
                }
            }
        }
    }

    func performImport(using model: BrowserModel) async {
        let categories = selectedCategories
        guard !busy, let preview, let sourceURL, !imported, !categories.isEmpty else { return }
        guard !model.isPrivate else { error = "Import is unavailable in a private window."; return }
        let selected = BrowserImportPayload(browser: preview.data.browser,
            history: categories.contains(.history) ? preview.data.history : [],
            sites: categories.contains(.bookmarks) ? preview.data.sites.filter { !excludedSiteURLs.contains($0.url) } : [])
        let selectedTabs = categories.contains(.tabs) ? preview.tabs.enumerated().filter { !excludedTabIndices.contains($0.offset) }.map(\.element) : []
        let unlockTabs = categories.contains(.tabs) && preview.protectedTabs
        let takePasswords = categories.contains(.passwords)
        let takeCookies = categories.contains(.signIns)
        let grant = authorizedFolder
        let key = BrowserMigrationKey(provider: keyProvider)
        generation += 1
        let token = generation
        importing = true
        error = nil
        defer { importing = false }
        // Decryption stays off the UI actor. The explicit Import data action is
        // the authorization boundary; preview never touches a Safe Storage key.
        let protected = await Task.detached(priority: .userInitiated) {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            let folderScoped = grant?.startAccessingSecurityScopedResource() == true
            defer {
                if scoped { sourceURL.stopAccessingSecurityScopedResource() }
                if folderScoped { grant?.stopAccessingSecurityScopedResource() }
            }
            var tabs = selectedTabs
            var secrets = ImportSecretsReport()
            var notes: [String] = []
            if unlockTabs {
                do {
                    let decrypt = BrowserImportSecretsReader.makeChromiumDecryptor(browser: preview.data.browser, keyProvider: key)
                    tabs = try BrowserImportTabsReader.read(profileURL: sourceURL, browser: preview.data.browser) { bytes in
                        guard let value = try decrypt(bytes) else { throw BrowserImportTabsError.encryptedSession }
                        return value
                    }
                } catch { notes.append("Protected open tabs could not be unlocked. Other selected data can still be imported.") }
            }
            if takePasswords || takeCookies {
                do {
                    secrets = preview.isPasswordFile ? try BrowserImportSecretsReader.readPasswordCSV(at: sourceURL) :
                        try BrowserImportSecretsReader.read(profileURL: sourceURL, browser: preview.data.browser,
                            passwords: takePasswords, cookies: takeCookies, keyProvider: key)
                } catch {
                    secrets.skippedPasswords = takePasswords ? preview.secrets.passwordCount : 0
                    secrets.skippedCookies = takeCookies ? preview.secrets.cookieCount : 0
                    notes.append("Protected data could not be unlocked. Other selected data can still be imported.")
                }
            }
            return (tabs, secrets, notes)
        }.value
        guard !Task.isCancelled, generation == token else { return }
        var outcome = BrowserMigrationResult(tabs: protected.0.count, bookmarks: selected.sites.count, history: selected.history.count)
        outcome.categories = categories
        outcome.notes = Array(Set(preview.notes + preview.secrets.notes + protected.2 + protected.1.notes)).sorted()
        let oldPages = Set(model.pages.map(\.id))
        let oldBookmarks = Set(model.bookmarks.map(\.url))
        let oldHistory = Set(model.history.map(\.id))
        do {
            try await model.importBrowserData(selected, tabs: protected.0)
            outcome.tabs = model.pages.filter { !oldPages.contains($0.id) }.count
            outcome.bookmarks = model.bookmarks.filter { !oldBookmarks.contains($0.url) }.count
            outcome.history = model.history.filter { !oldHistory.contains($0.id) }.count
        } catch {
            self.error = "Tabs, bookmarks and history could not be imported. Nothing in those categories was changed."
            return
        }
        if takePasswords {
            outcome.passwords = await model.passwords.importPasswords(protected.1.passwords)
            outcome.passwords.skipped += protected.1.skippedPasswords
        }
        if takeCookies {
            outcome.cookies = await model.importWebsiteCookies(protected.1.cookies)
            outcome.cookies.skipped += protected.1.skippedCookies
        }
        guard generation == token else { return }
        result = outcome
        imported = true
    }

}

/// The native panel grants permission to a known folder; it is not a source picker.
@MainActor
final class BrowserImportFolderGrant: NSObject, NSOpenSavePanelDelegate {
    let request: BrowserImportAccessRequest

    init(request: BrowserImportAccessRequest) { self.request = request }

    func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = AerL10n.format("Allow %@ access", request.browser.title)
        panel.message = AerL10n.string("The folder is already open. Click Allow access to continue.")
        panel.prompt = AerL10n.string("Allow access")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = request.folderURL
        panel.delegate = self
        return panel
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let target = request.folderURL.standardizedFileURL.resolvingSymlinksInPath().path
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
        return request.accepts(url) || target.hasPrefix(candidate.hasSuffix("/") ? candidate : candidate + "/")
    }

    func panel(_ sender: Any, validate url: URL) throws {
        guard request.accepts(url) else {
            throw NSError(domain: "dev.aer.import-access", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: AerL10n.string("Allow access to the folder already selected by aer.")])
        }
    }
}

@MainActor
struct BrowserImportView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var session: BrowserImportSession
    let palette: AerPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if session.imported {
                migrationResult
                Button(AerL10n.string("Import more"), action: session.resetReview)
                    .accessibilityIdentifier("aer-import-more")
            } else if let preview = session.preview {
                migrationSelection(preview)
                Button(AerL10n.string("Change source"), action: session.resetReview)
                    .disabled(session.busy)
                    .accessibilityIdentifier("aer-import-change-source")
            } else {
                sourceSelection
            }
            if let error = session.error {
                Text(AerL10n.string(error))
                    .font(.system(size: 12)).foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(AerL10n.format("Import error: %@", AerL10n.string(error)))
                    .accessibilityIdentifier("aer-import-error")
            }
        }
        .frame(maxWidth: 400, alignment: .leading)
        .foregroundStyle(palette.ink)
        .tint(palette.controlAccent)
    }

    private static let browserIcons: [ImportBrowser: NSImage] = {
        var icons = [ImportBrowser: NSImage]()
        for browser in ImportBrowser.allCases where browser.supportsDirectImport && browser != .safari {
            if let url = Bundle.main.url(forResource: browser.rawValue, withExtension: "png", subdirectory: "ImportBrowserIcons"),
               let image = NSImage(contentsOf: url) {
                icons[browser] = image
            }
        }
        let workspace = NSWorkspace.shared
        if let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            icons[.safari] = workspace.icon(forFile: url.path)
        }
        return icons
    }()
    @State private var showsOtherSources = false

    private var sourceSelection: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                ForEach([ImportBrowser.chrome, .firefox, .safari]) { browser in
                    browserButton(browser)
                }
            }

            if session.needsAccess {
                VStack(spacing: 8) {
                    Label(AerL10n.format("Confirm access to %@. The folder is already selected.", session.browser.title), systemImage: "lock")
                        .font(.system(size: 12)).foregroundStyle(palette.subtle)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("aer-import-access-explanation")
                    primaryButton(AerL10n.string(session.accessStillDenied ? "Try again" : "Allow access"), identifier: "aer-import-direct") {
                        if session.accessStillDenied { session.retryAccess(using: model) }
                        else { allowAccess() }
                    }
                    .disabled(session.busy)
                    if session.accessStillDenied {
                        Button(AerL10n.string("Open Privacy Settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("aer-import-privacy-settings")
                    }
                }
            } else if session.sources.count > 1 {
                VStack(spacing: 8) {
                    Picker(AerL10n.string("Profile"), selection: $session.selectedSourceID) {
                        ForEach(session.sources) { source in
                            Text(source.title).tag(Optional(source.id))
                        }
                    }
                    .fixedSize()
                    .disabled(session.busy)
                    .accessibilityIdentifier("aer-import-profile")
                    primaryButton(AerL10n.string("Import selected profile"), identifier: "aer-import-direct") {
                        session.importFromBrowser(using: model)
                    }
                    .disabled(session.busy || session.selectedSourceID == nil)
                }
            }
            if session.reading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(AerL10n.string("Reading data…")).foregroundStyle(palette.subtle)
                    Button(AerL10n.string("Cancel"), action: session.cancelReading)
                }
                .font(.system(size: 12))
            }

            Button {
                showsOtherSources.toggle()
            } label: {
                Label(AerL10n.string("From another browser"), systemImage: showsOtherSources ? "chevron.up" : "chevron.down")
                    .font(.system(size: 12, weight: .medium))
            }
            .disabled(session.busy)
            .accessibilityIdentifier("aer-import-other")

            if showsOtherSources {
                otherSources
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func browserButton(_ browser: ImportBrowser, compact: Bool = false) -> some View {
        Button {
            session.startFromBrowser(browser, using: model)
        } label: {
            VStack(spacing: compact ? 4 : 8) {
                Group {
                    if let image = Self.browserIcons[browser] {
                        Image(nsImage: image).resizable().scaledToFit()
                    } else {
                        Image(systemName: browser == .safari ? "safari" : "globe")
                            .font(.system(size: compact ? 20 : 32))
                            .foregroundStyle(palette.subtle)
                    }
                }
                .frame(width: compact ? 24 : 40, height: compact ? 24 : 40)
                .accessibilityHidden(true)
                Text(browser.title).font(.system(size: 12, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 54 : 86)
            .background(palette.shade, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(palette.rule).allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(session.busy)
        .accessibilityLabel(AerL10n.format("Import from %@", browser.title))
        .accessibilityIdentifier("aer-import-source-\(browser.rawValue)")
    }

    private var otherSources: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                Text(AerL10n.string("More browsers")).font(.system(size: 12, weight: .semibold))
                HStack(spacing: 12) {
                    ForEach([ImportBrowser.vivaldi, .edge, .brave]) { browser in
                        browserButton(browser, compact: true)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                Text(AerL10n.string("Import manually")).font(.system(size: 12, weight: .semibold))
                VStack(spacing: 0) {
                    importFileRow("Bookmarks", detail: AerL10n.string("Export bookmarks as HTML in your browser."),
                                  icon: "bookmark", label: "Choose bookmarks file…",
                                  identifier: "aer-import-choose-bookmarks", action: chooseBookmarks)
                    importFileDivider
                    importFileRow("Passwords", detail: AerL10n.string("Export passwords as CSV in your password manager."),
                                  icon: "key", label: "Choose password export…",
                                  identifier: "aer-import-password-file", action: choosePasswords)
                    if session.browser.supportsDirectImport {
                        importFileDivider
                        importFileRow("Browser data", detail: AerL10n.format("File or profile folder from %@", session.browser.title),
                                      icon: "folder", label: "Choose browser data file or folder…",
                                      identifier: "aer-import-choose-data", action: chooseData)
                    }
                }
                .background(palette.shade, in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(palette.rule).allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(session.busy)
    }

    private var importFileDivider: some View {
        Rectangle().fill(palette.rule).frame(height: 1).padding(.leading, 40)
    }

    private func importFileRow(_ title: String, detail: String, icon: String, label: String,
                               identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.subtle)
                    .frame(width: 19)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AerL10n.string(title)).font(.system(size: 12, weight: .medium))
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(AerL10n.string("Choose…"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.floating, in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AerL10n.string(label))
        .accessibilityHint(detail)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var reviewSource: some View {
        if let source = session.reviewSourceName {
            Label(source, systemImage: "doc")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(source)
                .accessibilityLabel(AerL10n.format("Import source: %@", source))
                .accessibilityIdentifier("aer-import-review-source")
        }
    }

    private func migrationSelection(_ preview: BrowserMigrationPreview) -> some View {
        let categories = preview.availableCategories
        return VStack(alignment: .leading, spacing: 11) {
            reviewSource
            Text(AerL10n.string("Choose what to bring into aer."))
                .font(.system(size: 13, weight: .medium)).foregroundStyle(palette.ink)
            if categories.contains(.tabs) {
                Toggle(preview.protectedTabs ? AerL10n.string("Open tabs · requires access") :
                       AerL10n.format("Open tabs (%d)", preview.tabs.count), isOn: $session.includeTabs)
                    .accessibilityIdentifier("aer-import-tabs")
                if session.includeTabs, !preview.tabs.isEmpty {
                    DisclosureGroup(AerL10n.string("Review tabs")) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(preview.tabs.enumerated()), id: \.offset) { index, tab in
                                    Toggle(isOn: Binding(get: { !session.excludedTabIndices.contains(index) }, set: { selected in
                                        if selected { session.excludedTabIndices.remove(index) } else { session.excludedTabIndices.insert(index) }
                                    })) {
                                        HStack(spacing: 5) {
                                            if tab.pinned { Image(systemName: "pin.fill").font(.system(size: 9)) }
                                            Text(tab.title.isEmpty ? tab.url : tab.title).lineLimit(1)
                                        }
                                    }
                                }
                            }.padding(.top, 6)
                        }.frame(maxHeight: 140)
                    }
                }
            }
            if categories.contains(.history) {
                Toggle(AerL10n.format("History (%d)", preview.data.history.count), isOn: $session.includeHistory)
                    .accessibilityIdentifier("aer-import-history")
            }
            if categories.contains(.bookmarks) {
                Toggle(AerL10n.format("Bookmarks (%d)", preview.data.sites.count), isOn: $session.includeSites)
                    .accessibilityIdentifier("aer-import-sites")
                if session.includeSites, !preview.data.sites.isEmpty {
                    DisclosureGroup(AerL10n.string("Review bookmarks")) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(preview.data.sites, id: \.url) { site in
                                    Toggle(site.title.isEmpty ? site.url : site.title, isOn: Binding(
                                        get: { !session.excludedSiteURLs.contains(site.url) }, set: { selected in
                                            if selected { session.excludedSiteURLs.remove(site.url) } else { session.excludedSiteURLs.insert(site.url) }
                                        })).lineLimit(1)
                                }
                            }.padding(.top, 6)
                        }.frame(maxHeight: 120)
                        Text(AerL10n.string("Bookmarks will be available in Search."))
                            .font(.system(size: 11)).foregroundStyle(palette.subtle)
                    }
                }
            }
            if categories.contains(.passwords) {
                Toggle(AerL10n.format("Saved passwords (%d)", preview.secrets.passwordCount), isOn: $session.includePasswords)
                    .accessibilityIdentifier("aer-import-passwords")
            }
            if categories.contains(.signIns) {
                Toggle(AerL10n.string("Website sign-ins"), isOn: $session.includeCookies)
                    .accessibilityIdentifier("aer-import-cookies")
            }
            if categories.isEmpty {
                Text(AerL10n.string("No importable data found in this source."))
                    .font(.system(size: 12)).foregroundStyle(palette.subtle)
            }
            if preview.isPasswordFile, categories.contains(.passwords) {
                Text(AerL10n.string("Existing saved logins are kept."))
                    .font(.system(size: 11)).foregroundStyle(palette.subtle)
            } else if session.includePasswords || session.includeCookies || (session.includeTabs && preview.protectedTabs) {
                Text(AerL10n.string("macOS may ask you to allow access. Some sites may require a new sign-in."))
                    .font(.system(size: 11)).foregroundStyle(palette.subtle).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(Set(preview.notes + preview.secrets.notes)).sorted(), id: \.self) { note in
                Text(AerL10n.string(note)).font(.system(size: 11)).foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            primaryButton(AerL10n.string(session.importing ? "Importing…" : "Import selected data"), identifier: "aer-import-submit") {
                Task { await session.performImport(using: model) }
            }.disabled(!session.canImport || session.busy)
        }
        .toggleStyle(.checkbox).font(.system(size: 12)).foregroundStyle(palette.ink)
        .disabled(session.busy)
    }

    private var migrationResult: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(AerL10n.string(session.result?.hasIssues == true ? "Import finished with notes" : "Import complete"),
                  systemImage: session.result?.hasIssues == true ? "info.circle" : "checkmark.circle.fill")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(palette.success)
                .accessibilityIdentifier("aer-import-success")
            reviewSource
            if let result = session.result {
                ForEach(BrowserMigrationCategory.allCases.filter { result.categories.contains($0) }, id: \.self) { category in
                    Text(migrationResultText(category, result: result))
                }
                ForEach(result.notes, id: \.self) { note in Text(AerL10n.string(note)) }
            }
        }.font(.system(size: 11)).foregroundStyle(palette.subtle).fixedSize(horizontal: false, vertical: true)
    }

    private func migrationResultText(_ category: BrowserMigrationCategory, result: BrowserMigrationResult) -> String {
        switch category {
        case .tabs: return AerL10n.format("Tabs added: %d", result.tabs)
        case .history: return AerL10n.format("Visits added: %d", result.history)
        case .bookmarks: return AerL10n.format("Bookmarks added: %d", result.bookmarks)
        case .passwords:
            return AerL10n.format("Passwords: %d added, %d existing, %d skipped, %d failed", result.passwords.imported,
                                  result.passwords.existing, result.passwords.skipped, result.passwords.failed)
        case .signIns:
            return AerL10n.format("Website data: %d copied, %d existing, %d skipped, %d failed", result.cookies.imported,
                                  result.cookies.existing, result.cookies.skipped, result.cookies.failed)
        }
    }

    private func choosePasswords() {
        guard !session.busy else { return }
        let generation = session.generation
        let panel = NSOpenPanel()
        panel.title = AerL10n.string("Choose password export")
        panel.message = AerL10n.string("Choose a CSV password export from Safari, Chrome or a compatible browser.")
        panel.prompt = AerL10n.string("Choose")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.allowsOtherFileTypes = false
        present(panel) {
            guard !session.busy, session.generation == generation else { return }
            session.read($0)
        }
    }

    private func primaryButton(_ title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if session.busy { ProgressView().controlSize(.small).tint(.white) }
                Text(title).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.white).padding(.horizontal, 18).frame(height: 36)
            .background(palette.controlAccent, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .opacity(session.busy ? 0.65 : 1)
        .accessibilityIdentifier(identifier)
    }

    private func allowAccess() {
        guard !session.busy, let request = session.accessRequest else { return }
        let grant = BrowserImportFolderGrant(request: request)
        let panel = grant.makePanel()
        present(panel) { [grant] in
            session.allowAccess(to: $0, requestID: grant.request.id, using: model)
        }
    }

    private func chooseData() {
        guard !session.busy, session.browser.supportsDirectImport else { return }
        let browser = session.browser
        let generation = session.generation
        let panel = NSOpenPanel()
        panel.title = AerL10n.format("Choose %@ data", session.browser.title)
        panel.message = AerL10n.string("Choose an exported file or a browser data folder.")
        panel.prompt = AerL10n.string("Choose")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        present(panel) {
            guard !session.busy, session.browser == browser, session.generation == generation else { return }
            session.read($0)
        }
    }

    private func chooseBookmarks() {
        guard !session.busy else { return }
        let browser = session.browser
        let generation = session.generation
        let panel = NSOpenPanel()
        panel.title = AerL10n.string("Choose bookmarks file")
        panel.message = AerL10n.string("Choose an HTML bookmarks export (.html or .htm).")
        panel.prompt = AerL10n.string("Choose")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.html]
        panel.allowsOtherFileTypes = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        present(panel) {
            guard !session.busy, session.browser == browser, session.generation == generation else { return }
            session.select(.other)
            session.read($0)
        }
    }

    private func present(_ panel: NSOpenPanel, selected: @escaping (URL) -> Void) {
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let url = panel.url { selected(url) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }
}
