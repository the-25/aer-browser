import AppKit
import Darwin
import WebKit

/// Runs the actual app delegate with disposable storage and website data.
/// The sample icons are local preview assets; the production app keeps using
/// the existing favicon loader and cache.
@main enum NativeDesignPreview {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-design-preview-" + UUID().uuidString)
        let store = CoreStore(databaseURL: folder.appendingPathComponent("preview.sqlite3"))
        let browser = AerAppDelegate(store: store, websiteDataStore: .nonPersistent(),
                                     automaticallyShowWelcome: false, usesSettingsTab: true)
        let samples: [(String, String, String)] = [
            ("github", "GitHub", "https://github.com/"), ("figma", "Figma", "https://www.figma.com/"),
            ("notion", "Notion", "https://www.notion.so/"), ("gmail", "Gmail", "https://mail.google.com/"),
            ("linear", "Linear", "https://linear.app/"), ("google-calendar", "Calendar", "https://calendar.google.com/"),
            ("recent", "Recent example", "https://example.net/")
        ]
        Task { @MainActor in
            do {
                _ = try await store.execute(["op": "complete_setup", "preferences": ["theme": "light", "palette": "sage", "language": "ru",
                    "searchEngine": "google", "motionDuration": 0.24, "blockAds": true, "adBlockExceptions": [],
                    "homeBackground": "none"] as [String: Any]])
                var pages: [[String: Any]] = [["id": "home", "title": "", "url": "", "pinned": false]]
                pages += samples.map { ["id": $0.0, "title": $0.1, "url": $0.2, "pinned": $0.0 != "recent"] }
                pages += (1...10).map { ["id": "demo-\($0)", "title": "", "url": "", "pinned": false] }
                _ = try await store.execute(["op": "save_session", "pages": pages, "activeID": "home"])
                for sample in samples where sample.0 != "recent" {
                    _ = try await store.execute(["op": "home_site_add", "title": sample.1, "url": sample.2])
                }
                app.delegate = browser
                browser.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
                for _ in 0..<100 {
                    if browser.model?.needsStorageRecovery == false { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                if let model = browser.model, let resources = Bundle.main.resourceURL {
                    for sample in samples {
                        if let image = NSImage(contentsOf: resources.appendingPathComponent("PreviewIcons/\(sample.0).png")) {
                            model.setPageIcon(sample.0, image: image)
                        }
                    }
                }
                print("aer native preview uses a temporary profile and nonpersistent WebKit.")
            } catch {
                FileHandle.standardError.write(Data("FAIL: native preview: \(error)\n".utf8))
                Darwin.exit(1)
            }
        }
        withExtendedLifetime(browser) { app.run() }
        try? FileManager.default.removeItem(at: folder)
    }
}
