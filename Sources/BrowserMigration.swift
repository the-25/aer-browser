import Foundation

enum BrowserMigrationCategory: CaseIterable, Hashable, Sendable {
    case tabs, history, bookmarks, passwords, signIns
}

struct BrowserMigrationPreview: Sendable {
    let data: BrowserImportPayload
    var tabs: [ImportedTab] = []
    var protectedTabs = false
    var secrets = ImportSecretsPreview()
    var notes: [String] = []
    var isPasswordFile = false

    var availableCategories: Set<BrowserMigrationCategory> {
        var categories = Set<BrowserMigrationCategory>()
        if !tabs.isEmpty || protectedTabs { categories.insert(.tabs) }
        if !data.history.isEmpty { categories.insert(.history) }
        if !data.sites.isEmpty { categories.insert(.bookmarks) }
        if secrets.passwordCount > 0 { categories.insert(.passwords) }
        if secrets.cookieCount > 0 { categories.insert(.signIns) }
        return categories
    }
}

struct BrowserMigrationResult {
    var tabs = 0
    var bookmarks = 0
    var history = 0
    var passwords = MigrationApplyCount()
    var cookies = MigrationApplyCount()
    var notes: [String] = []
    var categories: Set<BrowserMigrationCategory> = []
    var hasIssues: Bool {
        !notes.isEmpty || passwords.failed > 0 || passwords.skipped > 0 || cookies.failed > 0 || cookies.skipped > 0
    }
}

/// Only metadata is published in the preview. Protected values are read after
/// explicit category selection and remain local to the applying task.
enum BrowserMigrationPreviewReader {
    static func read(at url: URL, browser: ImportBrowser, inspectProtectedData: Bool = true) throws -> BrowserMigrationPreview {
        let empty = BrowserImportPayload(browser: browser, history: [], sites: [])
        if url.pathExtension.lowercased() == "csv" {
            let metadata = try BrowserImportSecretsReader.preview(profileURL: url, browser: browser)
            return BrowserMigrationPreview(data: empty, secrets: metadata, isPasswordFile: true)
        }
        var preview = BrowserMigrationPreview(data: empty)
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw BrowserImportError.unsupported }
        let directory = values.isDirectory == true
        var history: [ImportedVisit] = []
        var sites: [ImportedSite] = []
        if directory, browser.isChromium {
            // Categories fail independently; encrypted bookmarks must not hide
            // readable history, open tabs or password metadata.
            for name in ["History", "Bookmarks", "AccountBookmarks"] {
                let source = url.appendingPathComponent(name)
                do {
                    let data = try BrowserImportReader.read(at: source, browser: browser)
                    history += data.history
                    sites += data.sites
                } catch {
                    let failure = BrowserImportError.readFailure(for: error)
                    if failure == .accessRequired { throw failure }
                    if FileManager.default.fileExists(atPath: source.path), failure != .noData {
                        preview.notes.append(failure.errorDescription ?? "This category could not be read.")
                    }
                }
            }
            for (plain, protected) in [("Bookmarks", "EncryptedBookmarks2"), ("Bookmarks", "EncryptedBookmarks"),
                                       ("AccountBookmarks", "EncryptedAccountBookmarks2"), ("AccountBookmarks", "EncryptedAccountBookmarks")] {
                if !FileManager.default.fileExists(atPath: url.appendingPathComponent(plain).path),
                   FileManager.default.fileExists(atPath: url.appendingPathComponent(protected).path) {
                    preview.notes.append(BrowserImportError.encryptedBookmarks.errorDescription ?? "Export protected bookmarks as HTML.")
                }
            }
        } else {
            do {
                let data = try BrowserImportReader.read(at: url, browser: browser)
                history = data.history
                sites = data.sites
            } catch {
                let failure = BrowserImportError.readFailure(for: error)
                if failure == .accessRequired { throw failure }
                if !directory { throw failure }
                if failure != .noData { preview.notes.append(failure.errorDescription ?? "This category could not be read.") }
            }
        }
        var seen = Set<String>()
        sites = sites.filter { seen.insert($0.url).inserted }
        if directory, browser.supportsDirectImport {
            if browser.isChromium {
                do { preview.tabs = try BrowserImportTabsReader.read(profileURL: url, browser: browser) }
                catch BrowserImportTabsError.encryptedSession {
                    preview.protectedTabs = true
                    if !inspectProtectedData { preview.notes.append("Protected tabs require a separate confirmation.") }
                }
                catch {
                    let failure = BrowserImportError.readFailure(for: error)
                    if failure == .accessRequired { throw failure }
                    if failure != .noData { preview.notes.append("Open tabs could not be read from this profile.") }
                }
            } else if browser == .safari, inspectProtectedData {
                preview.notes.append("Open tabs and existing sign-ins are not supported for Safari yet.")
            }
            if inspectProtectedData, browser != .firefox {
                do { preview.secrets = try BrowserImportSecretsReader.preview(profileURL: url, browser: browser) }
                catch {
                    let failure = BrowserImportError.readFailure(for: error)
                    if failure == .accessRequired { throw failure }
                    preview.notes.append("Protected data could not be inspected. You can import a password export instead.")
                }
            }
        }
        let data = BrowserImportPayload(browser: browser, history: Array(history.prefix(500)), sites: sites)
        let result = BrowserMigrationPreview(data: data, tabs: preview.tabs, protectedTabs: preview.protectedTabs,
            secrets: preview.secrets, notes: Array(Set(preview.notes)).sorted())
        guard !data.history.isEmpty || !data.sites.isEmpty || !result.tabs.isEmpty || result.protectedTabs ||
                result.secrets.passwordCount > 0 || result.secrets.cookieCount > 0 ||
                !result.notes.isEmpty || !result.secrets.notes.isEmpty else { throw BrowserImportError.noData }
        return result
    }
}

/// A per-operation cache avoids repeated OS prompts for the same selected
/// browser. No key is persisted or shared between import sessions.
final class BrowserMigrationKey: SafeStorageKeyProvider {
    private let provider: any SafeStorageKeyProvider
    private var cached: [ImportBrowser: Data] = [:]
    private var attempted = Set<ImportBrowser>()
    init(provider: any SafeStorageKeyProvider) { self.provider = provider }
    func password(for browser: ImportBrowser) throws -> Data? {
        if let value = cached[browser] { return value }
        guard attempted.insert(browser).inserted else { return nil }
        if let value = try provider.password(for: browser) { cached[browser] = value; return value }
        return nil
    }
}
