import AppKit
import WebKit

/// A native consent sheet and an isolated HTTPS web view. No scripts, extension
/// controller, tab adapter, form inspection or cookies from regular browsing.
/// Navigating or returning from a site never counts as proof of authentication.
@available(macOS 15.4, *)
@MainActor final class StorePanelAccount: NSObject, WKNavigationDelegate, WKUIDelegate {
    let sheet: NSPanel
    let start = NSButton()
    let closeButton = NSButton()
    private let notice = NSTextField(wrappingLabelWithString:"")
    private let state = NSTextField(labelWithString:"")
    private let service: StorePanelService
    private let store: WKWebsiteDataStore
    private let shield: ContentBlocker
    private weak var owner: NSWindow?
    private var closed = false
    private(set) var page: WKWebView?
    private var task: Task<Void,Never>?
    var onDismiss: ((Bool) -> Void)?

    init(service:StorePanelService,store:WKWebsiteDataStore,owner:NSWindow) {
        self.service = service
        self.store = store
        self.owner = owner
        self.shield = ContentBlocker.temporary {
            try service.restrictedRules(forAccount:true)
        }
        sheet = NSPanel(contentRect:NSRect(x:0,y:0,width:510,height:195),
                        styleMask:[.titled],backing:.buffered,defer:false)
        super.init()
        sheet.title = "aer. · https://" + service.accountHost
        sheet.isReleasedWhenClosed = false
        let container = NSView(frame:NSRect(x:0,y:0,width:510,height:195))
        sheet.contentView = container
        notice.stringValue = AerL10n.string("This sign-in is separate from your tabs. Use the site's own sign-in. External providers are unavailable. Closing this window refreshes the panel.")
        notice.frame = NSRect(x:22,y:63,width:466,height:74)
        notice.alignment = .center
        state.stringValue = "https://" + service.accountHost
        state.font = .systemFont(ofSize:14,weight:.semibold)
        state.alignment = .center
        state.frame = NSRect(x:10,y:152,width:490,height:22)
        container.addSubview(state)
        container.addSubview(notice)
        start.title = AerL10n.string("Continue")
        start.bezelStyle = .rounded
        start.target = self
        start.action = #selector(begin)
        start.frame = NSRect(x:257,y:18,width:155,height:35)
        container.addSubview(start)
        closeButton.title = AerL10n.string("Cancel")
        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(dismiss)
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.frame = NSRect(x:98,y:18,width:155,height:35)
        container.addSubview(closeButton)
    }

    private var active: Bool { !closed && owner != nil && sheet.sheetParent === owner && owner?.isVisible == true }

    func present() {
        guard !closed, owner?.attachedSheet == nil else { return }
        owner?.beginSheet(sheet)
    }

    @objc private func begin() {
        guard active, !store.isPersistent, task == nil, page == nil else { return }
        start.isEnabled = false
        task = Task { @MainActor [weak self,shield] in
            guard let rules = try? await shield.prepare() else { self?.showIssue(); return }
            guard let self, !Task.isCancelled, self.active, let root = self.sheet.contentView,
                  let url = URL(string:self.service.entry), self.service.allowsAccount(url) else { return }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = self.store
            config.preferences.javaScriptCanOpenWindowsAutomatically = false
            config.userContentController.add(rules)
            let height = min(600,max(330,(self.owner?.contentView?.bounds.height ?? 580) - 84))
            self.sheet.setContentSize(.init(width:510,height:height))
            self.start.isHidden = true
            self.notice.isHidden = true
            self.closeButton.title = AerL10n.string("Close")
            self.closeButton.frame = NSRect(x:390,y:9,width:108,height:30)
            self.state.alignment = .left
            self.state.font = .systemFont(ofSize:12,weight:.medium)
            self.state.frame = NSRect(x:15,y:12,width:370,height:20)
            let view = WKWebView(frame:NSRect(x:0,y:48,width:510,height:height-48),configuration:config)
            self.page = view
            view.allowsLinkPreview = false
            view.uiDelegate = self
            view.navigationDelegate = self
            root.addSubview(view)
            view.load(URLRequest(url:url))
        }
    }

    @objc func dismiss() {
        guard !closed else { return }
        closed = true
        task?.cancel()
        let refresh = page != nil
        page?.stopLoading()
        page?.removeFromSuperview()
        page = nil
        sheet.sheetParent?.endSheet(sheet)
        onDismiss?(refresh)
        onDismiss = nil
    }

    private func showIssue() {
        guard active else { return }
        state.stringValue = service.accountHost + " · " + AerL10n.string("Only this service's own sign-in is supported.")
    }

    func webView(_ webView:WKWebView, decidePolicyFor request:WKNavigationAction) async -> WKNavigationActionPolicy {
        guard active, webView === page, request.targetFrame?.isMainFrame == true,
              !request.shouldPerformDownload, service.allowsAccount(request.request.url),
              ["GET","POST"].contains(request.request.httpMethod ?? "") else { showIssue(); return .cancel }
        return .allow
    }

    func webView(_ webView:WKWebView, decidePolicyFor response:WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard active, webView === page, response.isForMainFrame, response.canShowMIMEType,
              response.response.mimeType == "text/html", service.allowsAccount(response.response.url)
        else { showIssue(); return .cancel }
        return .allow
    }

    func webView(_ webView:WKWebView, didFailProvisionalNavigation navigation:WKNavigation!, withError error:Error) { showIssue() }
    func webView(_ webView:WKWebView, didFail navigation:WKNavigation!, withError error:Error) { showIssue() }
    func webView(_ webView:WKWebView, createWebViewWith configuration:WKWebViewConfiguration,
                 for navigationAction:WKNavigationAction, windowFeatures:WKWindowFeatures) -> WKWebView? { showIssue();return nil }
    func webView(_ webView:WKWebView, runOpenPanelWith parameters:WKOpenPanelParameters,
                 initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping ([URL]?) -> Void) { completionHandler(nil) }
    func webView(_ webView:WKWebView, requestMediaCapturePermissionFor origin:WKSecurityOrigin,
                 initiatedByFrame frame:WKFrameInfo,type:WKMediaCaptureType,
                 decisionHandler:@escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}

extension StorePanelService {
    func restrictedRules(forAccount:Bool) throws -> String {
        var entries:[[String:Any]] = [["trigger":["url-filter":".*"],"action":["type":"block"]]]
        let prefix = forAccount ? "https://" + accountHost : "chrome-extension://" + publisherID
        let action = ["type":"ignore-previous-rules"]
        entries.append(["trigger":["url-filter":"^" + prefix.replacingOccurrences(of:".",with:"\\.") + "/"], "action":action])
        let endpoint = "^https://" + apiHost.replacingOccurrences(of:".",with:"\\.") + "/v1/"
        entries.append(["trigger":["url-filter":endpoint,"resource-type":["raw"]] as [String:Any],"action":action])
        return String(decoding:try JSONSerialization.data(withJSONObject:entries),as:UTF8.self)
    }
}
