import AppKit
import WebKit

/// One card of the tab overview.
struct TabCardData: Identifiable, Equatable {
    let id: String
    var title: String
    var favicon: NSImage?
    /// The page's last picture; nil until the tab has been seen once.
    var snapshot: NSImage?
    var paneCount = 1
    /// A new tab: its picture is the empty start page.
    var isBlank = false
    var symbol: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.favicon === rhs.favicon
            && lhs.snapshot === rhs.snapshot && lhs.paneCount == rhs.paneCount
            && lhs.isBlank == rhs.isBlank && lhs.symbol == rhs.symbol
    }
}

/// What the overview needs from a browser window. The browser model provides
/// it; the demo window provides it with sample tabs.
@MainActor protocol TabOverviewHost: AnyObject {
    var overviewCards: [TabCardData] { get }
    var overviewActiveID: String { get }
    var overviewPresented: Bool { get }
    /// False while setup, import or a sheet owns the window.
    var overviewAvailable: Bool { get }
    func overviewPresent()
    func overviewDismiss()
    /// Select the tab underneath the overview, once its card fills the pane.
    func overviewOpen(_ id: String)
    func overviewClose(_ id: String)
    /// A blank tab, selected underneath the overview.
    func overviewNewTab()
    /// The view showing the active tab, for the pane's frame; nil shows the whole window.
    func overviewPaneView() -> NSView?
    /// A full-size picture of the active tab, taken now.
    func overviewLivePicture(_ completion: @escaping (NSImage?) -> Void)
    /// Calls back once the active tab has drawn a frame, so the overview can
    /// step aside without a blank or white flash in between.
    func overviewWhenDrawn(_ completion: @escaping () -> Void)
    /// The chosen card has started to grow into its tab: the window may
    /// begin moving its own chrome (the start page's field) along with it.
    func overviewWillReveal()
}

extension TabOverviewHost {
    func overviewWillReveal() {}

    func overviewWhenDrawn(_ completion: @escaping () -> Void) {
        DispatchQueue.main.async(execute: completion)
    }
}

extension BrowserModel: TabOverviewHost {
    var overviewCards: [TabCardData] {
        topLevelPages.map { page in
            let panes = tabPaneCount(page.id)
            return TabCardData(id: page.id, title: Self.overviewTitle(of: page, paneCount: panes),
                               favicon: tabIcon(page.id), snapshot: tabSnapshot(page.id), paneCount: panes,
                               isBlank: panes == 1 && page.url.isEmpty)
        } + openUtilityTabs.map { tab in
            TabCardData(id: tab.rawValue, title: tab.title, symbol: tab.symbol)
        }
    }

    var overviewActiveID: String { selectedTabID }
    var overviewPresented: Bool { tabOverviewPresented }
    var overviewAvailable: Bool { canShowTabOverview }
    func overviewPresent() { showTabOverview() }
    func overviewDismiss() { dismissTabOverview() }
    func overviewOpen(_ id: String) { activateFromOverview(id) }
    func overviewClose(_ id: String) { closeTab(id) }
    func overviewNewTab() { newPageFromOverview() }

    func overviewPaneView() -> NSView? {
        guard !isUtilityTabSelected, let webView = webView(for: activeID), webView.window != nil,
              webView.bounds.width > 1, webView.bounds.height > 1 else { return nil }
        return webView
    }

    func overviewLivePicture(_ completion: @escaping (NSImage?) -> Void) {
        // A start page is drawn by aer, not WebKit: its web view, if any, is blank.
        guard !isNewPage, let webView = overviewPaneView() as? WKWebView else { completion(nil); return }
        webView.takeSnapshot(with: nil) { image, _ in completion(image) }
    }

    func overviewWillReveal() { beginLeavingTabOverview() }

    func overviewWhenDrawn(_ completion: @escaping () -> Void) {
        guard !isNewPage, let webView = overviewPaneView() as? WKWebView else {
            DispatchQueue.main.async(execute: completion)
            return
        }
        // WebKit answers a snapshot after its next rendering update, i.e. once
        // the newly shown page has a frame on screen. A tiny one is enough.
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 1
        webView.takeSnapshot(with: configuration) { _, _ in completion() }
    }

    static func overviewTitle(of page: PageRecord, paneCount: Int) -> String {
        if paneCount == 1 && page.url.isEmpty { return AerL10n.string("Start Page") }
        let value = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (page.url.isEmpty ? AerText.newPage : page.url.displayHost) : value
    }
}
