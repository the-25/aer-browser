import AppKit
import Combine
import WebKit

/// A native host for one signed, self-contained side_panel.default_path.
/// There is no chrome.sidePanel shim and no bridge from ordinary websites.
@available(macOS 15.4, *)
@MainActor final class StoreSidePanel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let id: String
    let name: String
    let page: WKWebView
    let target: URL
    private let context: WKWebExtensionContext
    private let controller: WKWebExtensionController
    private(set) var closed = false
    private(set) var account: StorePanelAccount?
    private let service: StorePanelService?
    private static let registerStoreScheme: Void = WKWebExtension.MatchPattern.registerCustomURLScheme("chrome-extension")
    @Published private(set) var failed = false

    static func resource(_ manifest:[String:Any], in folder:URL) throws -> String {
        guard let declaration = manifest["side_panel"] as? [String:String],
              declaration.count == 1, let path = declaration["default_path"],
              path.hasSuffix(".html"), path.utf8.count < 256,
              path.utf8.allSatisfy({ (97...122).contains($0) || (65...90).contains($0) ||
                                    (48...57).contains($0) || [45,46,47,95].contains($0) }),
              let parts = try? StoreArchive.components(path) else { throw ExtensionLimit.panel }
        let file = parts.reduce(folder) { $0.appendingPathComponent($1) }
        guard file.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path + "/"),
              let info = try? file.resourceValues(forKeys:[.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, (1...1_048_576).contains(size) else { throw ExtensionLimit.panel }
        return path
    }

    /// Only one context exists in this controller, and none of the ordinary
    /// browser views use it. Restrict subresources before WebKit loads the page.
    static func isolationRules(service:StorePanelService?) -> ContentBlocker {
        ContentBlocker.temporary {
            if let service { return try service.restrictedRules(forAccount:false) }
            return #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^webkit-extension://"},"action":{"type":"ignore-previous-rules"}}]"#
        }
    }

    static func controller(storageID:UUID, persistent:Bool, rules:WKContentRuleList) -> WKWebExtensionController {
        let data = WKWebsiteDataStore.nonPersistent()
        let config:WKWebExtensionController.Configuration = persistent ? .init(identifier:storageID) : .nonPersistent()
        let template = WKWebViewConfiguration()
        template.websiteDataStore = data
        template.userContentController.add(rules)
        template.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.webViewConfiguration = template
        config.defaultWebsiteDataStore = data
        let controller = WKWebExtensionController(configuration:config)
        controller.delegate = StorePanelDenyGrants.shared
        return controller
    }

    init(item:ExtensionLibrary.Item, source:WKWebExtension, storageID:UUID,
         controller:WKWebExtensionController, rules:WKContentRuleList) throws {
        guard let path = item.panelPath, item.enabled, item.sites.isEmpty,
              (item.permissions == ["storage"] || item.ownedPopupPanel), controller.extensionContexts.count <= 1 else { throw ExtensionLimit.panel }
        let identity = item.panelService?.publisherID ?? storageID.uuidString.lowercased()
        var scheme = "webkit-extension"
        if let service = item.panelService {
            guard service.publisherID == item.id, StoreSite.validID(item.id),
                  service == StorePanelService.verified(id:item.id,manifest:source.manifest) else { throw ExtensionLimit.panel }
            // Let WebKit construct the genuine, signed package's own origin.
            // Never set request headers or weaken WebKit's cross-origin policy.
            _ = Self.registerStoreScheme
            scheme = "chrome-extension"
        }
        guard let origin = URL(string:scheme + "://" + identity + "/") else { throw ExtensionLimit.panel }
        let ext: WKWebExtensionContext
        // A nonpersistent WebKit profile keeps storage.local on this context.
        // Closing the view ends the document, not the extension's storage session.
        if let loaded = controller.extensionContexts.first {
            guard loaded.webExtension === source, loaded.uniqueIdentifier == identity,
                  loaded.baseURL == origin else { throw ExtensionLimit.panel }
            ext = loaded
        } else {
            guard !item.ownedPopupPanel else { throw ExtensionLimit.panel }
            ext = WKWebExtensionContext(for:source)
            ext.uniqueIdentifier = identity
            ext.baseURL = origin
            ext.hasAccessToPrivateData = false
            for permission in source.requestedPermissions.union(source.optionalPermissions) {
                ext.setPermissionStatus(permission == .storage ? .grantedExplicitly : .deniedExplicitly,for:permission)
            }
            try controller.load(ext)
        }
        guard ext.isLoaded, ext.currentPermissions == (item.ownedPopupPanel ? StoreActionPanel.nativePermissions : [.storage]),
              ext.currentPermissionMatchPatterns.isEmpty, !ext.hasAccessToAllURLs, !ext.hasAccessToAllHosts,
              !ext.hasAccessToPrivateData, ext.baseURL == origin,
              let config = ext.webViewConfiguration,
              config.webExtensionController === controller, !config.websiteDataStore.isPersistent else {
            try? controller.unload(ext)
            throw ExtensionLimit.panel
        }
        config.userContentController = WKUserContentController()
        config.userContentController.add(rules)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        self.service = item.panelService
        self.id = item.id
        self.name = item.name
        self.context = ext
        self.controller = controller
        if item.ownedPopupPanel {
            var url = URLComponents(url:origin.appendingPathComponent("popup.html"),resolvingAgainstBaseURL:false)
            url?.queryItems=[URLQueryItem(name:"view",value:"panel")]
            guard let isolated = url?.url else {throw ExtensionLimit.panel}
            self.target=isolated
        } else {
            self.target=ext.baseURL.appendingPathComponent(path)
        }
        self.page = WKWebView(frame:.init(x:0,y:0,width:350,height:520),configuration:config)
        super.init()
        page.navigationDelegate = self
        page.uiDelegate = self
        page.allowsLinkPreview = false
        page.load(URLRequest(url:target))
    }

    func stop() {
        guard !closed else { return }
        closed = true
        account?.dismiss()
        account = nil
        page.stopLoading()
        page.removeFromSuperview()
        // Don't keep a network-capable worker alive after closing its panel.
        // Local-only panels retain ephemeral storage until disabled or removed.
        if service != nil, context.isLoaded { try? controller.unload(context) }
    }

    func accepts(_ url:URL?) -> Bool {
        guard !closed, context.isLoaded, let url,
              var parts = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return false }
        parts.fragment = nil
        return parts.url == target
    }

    func webView(_ webView:WKWebView, decidePolicyFor request:WKNavigationAction) async -> WKNavigationActionPolicy {
        if let service, request.targetFrame == nil, request.navigationType == .linkActivated,
           !request.shouldPerformDownload, request.request.httpMethod == "GET",
           request.request.url?.absoluteString == service.entry, request.sourceFrame.isMainFrame,
           request.sourceFrame.securityOrigin.protocol == target.scheme,
           request.sourceFrame.securityOrigin.host == target.host, webView === page, accepts(page.url),
           account == nil, let window = page.window, window.isVisible, window.attachedSheet == nil {
            // A link is just a request. Only the native Continue button loads
            // the independently configured account page, never an extension URL.
            let signIn = StorePanelAccount(service:service,store:page.configuration.websiteDataStore,owner:window)
            account = signIn
            signIn.onDismiss = { [weak self] refresh in
                guard let self else { return }
                self.account = nil
                if refresh, !self.closed, self.context.isLoaded { self.page.load(URLRequest(url:self.target)) }
            }
            signIn.present()
            return .cancel
        }
        guard webView === page, request.targetFrame?.isMainFrame == true,
              request.request.httpMethod == "GET", !request.shouldPerformDownload,
              accepts(request.request.url) else { return .cancel }
        return .allow
    }

    func webView(_ webView:WKWebView, decidePolicyFor response:WKNavigationResponse) async -> WKNavigationResponsePolicy {
        webView === page && response.isForMainFrame && response.canShowMIMEType &&
            response.response.mimeType == "text/html" && accepts(response.response.url) ? .allow : .cancel
    }

    func webView(_ webView:WKWebView, didFailProvisionalNavigation navigation:WKNavigation!, withError error:Error) {
        if !closed && webView.url == nil { failed = true }
    }

    func webView(_ webView:WKWebView, didFail navigation:WKNavigation!, withError error:Error) { failed = true }
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView) { failed = true }

    func webView(_ webView:WKWebView, createWebViewWith configuration:WKWebViewConfiguration,
                 for navigationAction:WKNavigationAction, windowFeatures:WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView:WKWebView, runOpenPanelWith parameters:WKOpenPanelParameters,
                 initiatedByFrame frame:WKFrameInfo, completionHandler:@escaping ([URL]?) -> Void) {
        completionHandler(nil)
    }

    func webView(_ webView:WKWebView, requestMediaCapturePermissionFor origin:WKSecurityOrigin,
                 initiatedByFrame frame:WKFrameInfo, type:WKMediaCaptureType,
                 decisionHandler:@escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}

/// Isolated panel controllers cannot request extra site access or tabs.
@available(macOS 15.4, *)
@MainActor private final class StorePanelDenyGrants: NSObject, WKWebExtensionControllerDelegate {
    static let shared = StorePanelDenyGrants()
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.Permission>, Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls:Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<URL>,Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns patterns:Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.MatchPattern>,Date?) { ([],nil) }
}

/// A restricted action-popup adapter, not a general bridge to aer or user tabs.
@available(macOS 15.4, *)
@MainActor final class StoreActionPanel: NSObject, WKScriptMessageHandlerWithReply, NSPopoverDelegate {
    nonisolated static let id = "plhnjpnbkmdmooideifhkonobdkgbbof"
    nonisolated static let version = "2026.12.0"
    nonisolated static let digest = "1f0b7e240f8673e303040a1581236c49999388a9fbdaa9381ae87367f428fb74"
    nonisolated static let manifestPath = "popup.html?view=panel"
    nonisolated static let permissions = ["alarms", "contextMenus", "storage"]
    static let nativePermissions:Set<WKWebExtension.Permission> = [.alarms,.contextMenus,.storage]
    private static let channel = "aerOwnedPanel"
    @MainActor private final class OwnWindow: NSObject, WKWebExtensionWindow {}
    private let hostWindow = OwnWindow()
    let controller:WKWebExtensionController
    private let context:WKWebExtensionContext
    private let scripts:WKUserContentController
    private var popover:NSPopover?
    private weak var anchor:NSView?
    private var closed = false
    private var opened = false
    var onOpen: (() throws -> Void)?
    var onDismiss: (() -> Void)?
    var popup:WKWebView? { context.action(for:nil)?.popupWebView }
    private var popupURL:URL { context.baseURL.appendingPathComponent("popup.html") }

    init(source:WKWebExtension, storageID:UUID, persistent:Bool, rules:WKContentRuleList) throws {
        let cfg:WKWebExtensionController.Configuration = persistent ? .init(identifier:storageID) : .nonPersistent()
        let store=WKWebsiteDataStore.nonPersistent()
        let template=WKWebViewConfiguration()
        template.websiteDataStore=store
        template.preferences.javaScriptCanOpenWindowsAutomatically=false
        let scripts=template.userContentController
        scripts.add(rules)
        self.scripts=scripts
        cfg.defaultWebsiteDataStore=store
        cfg.webViewConfiguration=template
        controller=WKWebExtensionController(configuration:cfg)
        context=WKWebExtensionContext(for:source)
        context.uniqueIdentifier=storageID.uuidString.lowercased()
        guard let origin=URL(string:"webkit-extension://"+context.uniqueIdentifier+"/") else {throw ExtensionLimit.panel}
        context.baseURL=origin
        super.init()
        controller.delegate=StorePanelDenyGrants.shared
        context.hasAccessToPrivateData=false
        for permission in source.requestedPermissions {
            context.setPermissionStatus(Self.nativePermissions.contains(permission) ? .grantedExplicitly : .deniedExplicitly,for:permission)
        }
        scripts.addScriptMessageHandler(self,contentWorld:.page,name:Self.channel)
        scripts.addUserScript(WKUserScript(source:#"""
        (() => {
          if (location.protocol !== "webkit-extension:" || location.pathname !== "/popup.html" || location.search) return;
          for (const api of new Set([globalThis.chrome,globalThis.browser])) {
            if (!api || api.sidePanel) continue;
            Object.defineProperty(api,"sidePanel",{value:Object.freeze({
              async open(options) {
                const w=await api.windows.getCurrent();
                if (!w || !Number.isSafeInteger(w.id) || options?.windowId!==w.id ||
                    Object.keys(options).length!==1) throw new Error("Only this extension's window is supported");
                return window.webkit.messageHandlers.aerOwnedPanel.postMessage("open");
              }
            })});
          }
        })();
        """#,injectionTime:.atDocumentStart,forMainFrameOnly:true,in:.page))
        do {
            try controller.load(context)
            guard context.errors.isEmpty, context.currentPermissions==Self.nativePermissions,
                  context.currentPermissionMatchPatterns.isEmpty, !context.hasAccessToPrivateData,
                  context.openTabs.isEmpty else {throw ExtensionLimit.panel}
            context.didOpenWindow(hostWindow)
            context.didFocusWindow(hostWindow)
        } catch {
            stop()
            throw error
        }
    }

    func show(from anchor:NSView) throws {
        guard !closed, let window=anchor.window,window.isVisible,window.attachedSheet==nil,
              let popup=context.action(for:nil)?.popupPopover else {throw ExtensionLimit.panel}
        self.anchor=anchor
        popover=popup
        popup.delegate=self
        popup.behavior = .transient
        popup.show(relativeTo:anchor.bounds,of:anchor,preferredEdge:.minY)
        Task { @MainActor [weak self] in
            guard let self,!self.closed,self.context.isLoaded else {return}
            try? await self.context.loadBackgroundContent()
        }
    }

    func userContentController(_ c:WKUserContentController,didReceive m:WKScriptMessage,replyHandler:@escaping(Any?,String?)->Void) {
        guard !closed,!opened,popover?.isShown==true,let window=anchor?.window,window.isVisible,window.attachedSheet==nil,
              let popup, m.webView === popup,m.frameInfo.isMainFrame, m.frameInfo.request.url==popupURL,
              popup.url==popupURL,m.body as? String=="open",context.isLoaded,
              context.openTabs.isEmpty, let open=onOpen else {replyHandler(nil,"Panel not available");return}
        do {
            try open()
            opened=true
            replyHandler(true,nil)
            popover?.performClose(nil)
        }catch{replyHandler(nil,"Panel could not open")}
    }

    func popoverDidClose(_ notification:Notification) {
        popover?.delegate=nil
        popover=nil
        if !opened { onDismiss?() }
    }

    func stop() {
        guard !closed else{return}
        closed=true
        onOpen=nil;onDismiss=nil
        popover?.delegate=nil
        popover?.performClose(nil);popover=nil
        scripts.removeScriptMessageHandler(forName:Self.channel,contentWorld:.page)
        if context.isLoaded {
            context.didCloseWindow(hostWindow)
            try? controller.unload(context)
        }
    }
}
