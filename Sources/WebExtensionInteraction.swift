import AppKit
import WebKit

/// Only the active web view of this *regular* browser is represented, and only
/// for an already approved origin. Never hand WebKit a private/utility tab,
/// a stale URL, or an object belonging to another controller.
@available(macOS 15.4, *)
@MainActor private final class ExtensionActiveWindow: NSObject, WKWebExtensionWindow {
    weak var context: WKWebExtensionContext?
    let tab: ExtensionActiveTab
    var commandLease:UUID?

    init(_ context: WKWebExtensionContext, webView: WKWebView) {
        self.context = context
        tab = ExtensionActiveTab()
        super.init()
        tab.owner = self
        tab.view = webView
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        self.context === context ? [tab] : []
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        self.context === context ? tab : nil
    }
}

@available(macOS 15.4, *)
@MainActor private final class ExtensionActiveTab: NSObject, WKWebExtensionTab {
    weak var owner: ExtensionActiveWindow?
    weak var view: WKWebView?
    var clickedURL: URL?

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        owner?.context === context ? owner : nil
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int { 0 }
    func isSelected(for context: WKWebExtensionContext) -> Bool { owner?.context === context }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { view?.isLoading == false }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        guard owner?.context === context, let view, let url = view.url,
              view.configuration.webExtensionController === context.webExtensionController,
              url.scheme == "https", let host = url.host, ExtensionPolicy.allowedHost(host),
              (clickedURL == nil ? context.hasAccess(to:url) : (clickedURL == url && !view.isLoading)) else { return nil }
        return view
    }

    func url(for context: WKWebExtensionContext) -> URL? { webView(for:context)?.url }
    func title(for context: WKWebExtensionContext) -> String? { webView(for:context)?.title }
}

/// Basic filtering and site-name-only utilities need just the selected origin.
/// It receives neither the page object nor title, path, query or credentials.
/// Per-tab temporary script injection requires a WebView; none is attached.
@available(macOS 15.4, *)
@MainActor private final class BasicSiteWindow: NSObject, WKWebExtensionWindow {
    weak var context:WKWebExtensionContext?
    let tab:BasicSiteTab
    init(_ context:WKWebExtensionContext, origin:URL) {
        self.context=context
        self.tab=BasicSiteTab(origin:origin)
        super.init()
        self.tab.owner=self
    }
    func tabs(for context:WKWebExtensionContext) -> [any WKWebExtensionTab] { self.context === context ? [tab] : [] }
    func activeTab(for context:WKWebExtensionContext) -> (any WKWebExtensionTab)? { self.context === context ? tab : nil }
}

@available(macOS 15.4, *)
@MainActor private final class BasicSiteTab: NSObject, WKWebExtensionTab {
    weak var owner:BasicSiteWindow?
    let origin:URL
    init(origin:URL) { self.origin=origin }
    func indexInWindow(for context:WKWebExtensionContext) -> Int { 0 }
    func shouldGrantPermissionsOnUserGesture(for context:WKWebExtensionContext) -> Bool { owner?.context === context }
    func isSelected(for context:WKWebExtensionContext) -> Bool { owner?.context === context }
    func isLoadingComplete(for context:WKWebExtensionContext) -> Bool { owner?.context === context }
    func window(for context:WKWebExtensionContext) -> (any WKWebExtensionWindow)? { owner?.context === context ? owner : nil }
    func webView(for context:WKWebExtensionContext) -> WKWebView? { nil }
    func url(for context:WKWebExtensionContext) -> URL? { owner?.context === context ? origin : nil }
}

@available(macOS 15.4, *)
@MainActor final class ExtensionBrowserBridge: NSObject, WKWebExtensionControllerDelegate, WKNavigationDelegate {
    private let basicContexts = NSHashTable<WKWebExtensionContext>.weakObjects()
    private var siteWindow:BasicSiteWindow?
    private var windows: [ObjectIdentifier: ExtensionActiveWindow] = [:]
    private weak var current: WKWebView?
    private weak var stylePage: WKWebView?
    private var styleURLObservation: NSKeyValueObservation?
    private let styleContexts = NSHashTable<WKWebExtensionContext>.weakObjects()
    private weak var presentedContext: WKWebExtensionContext?
    private var presented: NSPopover?
    private weak var anchor: NSView?

    func update(_ view: WKWebView?, controller: WKWebExtensionController) {
        let valid = view?.configuration.webExtensionController === controller ? view : nil
        if current !== valid { dismiss() }
        current = valid
        for context in controller.extensionContexts { sync(context) }
    }

    // Early URL notifications are only used for the audited style mode. A
    // provisional URL is never a new grant: sync still checks the exact host,
    // HTTPS, and this controller. Other extensions retain the old focus path.
    func updateStyleNavigation(_ page: WKWebView?) {
        guard stylePage !== page else { return }
        stylePage = page
        observeStyleURL()
        for context in styleContexts.allObjects { sync(context) }
    }

    private func observeStyleURL() {
        styleURLObservation?.invalidate()
        styleURLObservation = nil
        guard let page = stylePage, !styleContexts.allObjects.isEmpty else { return }
        styleURLObservation = page.observe(\.url, options: [.new]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                guard let self, self.stylePage === view else { return }
                for context in self.styleContexts.allObjects { self.sync(context) }
            }
        }
    }

    func registerStyleNavigation(_ context: WKWebExtensionContext) {
        styleContexts.add(context)
        observeStyleURL()
        sync(context)
    }

    func unregisterStyleNavigation(_ context: WKWebExtensionContext) {
        guard styleContexts.contains(context) else { return }
        styleContexts.remove(context)
        observeStyleURL()
    }

    func sync(_ context: WKWebExtensionContext) {
        if basicContexts.contains(context) {
            if let window=siteWindow, window.context === context,
               current?.url?.host != window.tab.origin.host || current?.url?.scheme != "https" ||
                   current?.isLoading != false || !context.isLoaded {
                dismiss()
            }
            return
        }
        let key = ObjectIdentifier(context)
        if let active = windows[key]?.tab, active.clickedURL != nil {
            if current == nil || active.view !== current || active.webView(for:context) == nil ||
                !context.isLoaded || !context.hasActiveUserGesture(in:active) {
                disconnect(context)
            }
            return
        }
        let scopedStyle = styleContexts.contains(context)
        let source = scopedStyle ? stylePage : current
        guard let current = source, let url = current.url, url.scheme == "https",
              let host = url.host, ExtensionPolicy.allowedHost(host),
              (!scopedStyle || (url.user == nil && url.password == nil)),
              current.configuration.webExtensionController === context.webExtensionController,
              context.isLoaded, context.hasAccess(to:url) else {
            if windows[key] != nil { disconnect(context) }
            return
        }
        if windows[key]?.tab.view === current { return }
        disconnect(context)
        let window = ExtensionActiveWindow(context, webView:current)
        windows[key] = window
        context.didOpenWindow(window)
        context.didFocusWindow(window)
    }

    func disconnect(_ context: WKWebExtensionContext) {
        if presentedContext === context { dismiss() }
        guard let window = windows.removeValue(forKey:ObjectIdentifier(context)) else { return }
        context.clearUserGesture(in:window.tab)
        if context.isLoaded { context.didCloseWindow(window) }
        window.tab.view = nil
    }

    func registerSiteAction(_ context:WKWebExtensionContext) {
        basicContexts.add(context)
    }

    private func endSiteGesture() {
        guard let window=siteWindow else { return }
        siteWindow=nil
        if let context=window.context, context.isLoaded {
            context.clearUserGesture(in:window.tab)
            context.didCloseWindow(window)
        }
        window.context=nil
    }

    @objc private func sitePopupClosing(_ note:Notification) {
        guard let popup=note.object as? NSPopover, popup === presented else { return }
        NotificationCenter.default.removeObserver(self,name:NSPopover.willCloseNotification,object:popup)
        endSiteGesture()
        presented=nil
        presentedContext=nil
        anchor=nil
    }

    func showSiteAction(_ context:WKWebExtensionContext, from anchor:NSView, page:WKWebView) throws {
        guard basicContexts.contains(context), context.isLoaded, current === page,
              !context.hasAccessToPrivateData, !context.hasAccessToAllURLs, !context.hasAccessToAllHosts,
              context.currentPermissionMatchPatterns.isEmpty, context.hasPermission(.activeTab),
              page.configuration.webExtensionController === context.webExtensionController,
              anchor.window?.isVisible == true, page.window === anchor.window,
              !page.isLoading, let url=page.url, url.scheme=="https", url.user==nil, url.password==nil,
              url.port==nil || url.port==443, let host=url.host, ExtensionPolicy.allowedHost(host),
              StoreDomainFilters.validDomain(host), let origin=URL(string:"https://"+host+"/")
        else { throw ExtensionLimit.access }
        dismiss()
        guard context.openTabs.isEmpty else { throw ExtensionLimit.access }
        let window=BasicSiteWindow(context,origin:origin)
        siteWindow=window
        context.didOpenWindow(window)
        context.didFocusWindow(window)
        context.userGesturePerformed(in:window.tab)
        guard let action=context.action(for:window.tab), action.isEnabled, action.presentsPopup,
              let popup=action.popupPopover else {
            endSiteGesture()
            throw ExtensionLimit.webKit
        }
        self.anchor=anchor
        presented=popup
        presentedContext=context
        popup.behavior = .transient
        NotificationCenter.default.addObserver(self,selector:#selector(sitePopupClosing(_:)),
                                               name:NSPopover.willCloseNotification,object:popup)
        popup.show(relativeTo:anchor.bounds,of:anchor,preferredEdge:.minY)
        guard popup.isShown else { dismiss(); throw ExtensionLimit.webKit }
    }

    private func dismiss() {
        if let presented {
            NotificationCenter.default.removeObserver(self,name:NSPopover.willCloseNotification,object:presented)
            presented.performClose(nil)
        }
        endSiteGesture()
        presented = nil
        presentedContext = nil
        anchor = nil
    }

    func tab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let tab = windows[ObjectIdentifier(context)]?.tab,
              tab.webView(for:context) != nil else { return nil }
        return tab
    }

    @MainActor private final class SiteCommand: NSObject {
        let perform: () -> Void
        init(_ perform: @escaping () -> Void) { self.perform = perform }
        @objc func invoke(_ item: NSMenuItem) { perform() }
    }

    /// Deliberately menu-only. Suggested shortcuts can collide with macOS
    /// (even Log Out). A menu made on one page cannot act on the next page.
    func commandItems(_ context: WKWebExtensionContext) -> [NSMenuItem] {
        guard context.isLoaded, !context.hasAccessToPrivateData,
              let tab = windows[ObjectIdentifier(context)]?.tab,
              let page = tab.webView(for:context), page === current, !page.isLoading,
              let url = page.url, context.hasAccess(to:url),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return [] }
        return context.commands.compactMap { command in
            guard command.id != "_execute_action", !command.title.isEmpty, command.title.count <= 100,
                  !command.title.unicodeScalars.contains(where:{
                      $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
                  }) else { return nil }
            command.activationKey = nil
            command.modifierFlags = []
            let handler = SiteCommand { [weak self, weak context, weak tab, weak page] in
                guard let self, let context, let tab, let page, page === self.current,
                      context.isLoaded, !context.hasAccessToPrivateData, context.hasAccess(to:url),
                      self.windows[ObjectIdentifier(context)]?.tab === tab,
                      tab.webView(for:context) === page, !page.isLoading, page.url == url,
                      page.window?.isVisible == true,
                      context.commands.contains(where:{ $0 === command }) else { return }
                context.performCommand(command)
            }
            let item=NSMenuItem(title:command.title,action:#selector(SiteCommand.invoke(_:)),keyEquivalent:"")
            item.representedObject=handler
            item.target=handler
            return item
        }
    }

    // This menu is read-only until the owner actually invokes an item.
    // No key equivalent, and no access to any other page or controller.
    func onDemandCommandItems(_ context:WKWebExtensionContext) -> [NSMenuItem] {
        guard let page=current,let url=page.url,allowsOnDemandCommand(context,page:page,url:url) else {return []}
        return context.commands.compactMap { command in
            guard command.id != "_execute_action",!command.title.isEmpty,command.title.count<=100,
                  !command.title.unicodeScalars.contains(where:{
                      $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
                  }) else {return nil}
            command.activationKey=nil
            command.modifierFlags=[]
            let target=SiteCommand { [weak self,weak context,weak page] in
                guard let self,let context,let page,
                      self.allowsOnDemandCommand(context,page:page,url:url),
                      context.commands.contains(where:{$0===command}) else {return}
                self.disconnect(context)
                let key=ObjectIdentifier(context)
                let window=ExtensionActiveWindow(context,webView:page)
                window.tab.clickedURL=url
                let lease=UUID()
                window.commandLease=lease
                self.windows[key]=window
                context.didOpenWindow(window)
                context.didFocusWindow(window)
                context.userGesturePerformed(in:window.tab)
                guard context.hasActiveUserGesture(in:window.tab),context.hasAccess(to:url,in:window.tab),
                      !context.hasAccess(to:url) else {self.disconnect(context);return}
                context.performCommand(command)
                Task { @MainActor [weak self,weak context,weak window] in
                    try? await Task.sleep(for:.seconds(15))
                    guard let self,let context,let window,self.windows[key]===window,
                          window.commandLease==lease else {return}
                    self.disconnect(context)
                }
            }
            let item=NSMenuItem(title:command.title,action:#selector(SiteCommand.invoke(_:)),keyEquivalent:"")
            item.representedObject=target
            item.target=target
            return item
        }
    }

    private func allowsOnDemandCommand(_ context:WKWebExtensionContext,page:WKWebView,url:URL) -> Bool {
        guard context.isLoaded, !context.hasAccessToPrivateData,
              context.currentPermissions.isSuperset(of:[.activeTab,.scripting]),
              context.currentPermissions.isSubset(of:[.activeTab,.scripting,.storage]),
              context.currentPermissionMatchPatterns.isEmpty, page===current,
              page.configuration.webExtensionController===context.webExtensionController,
              page.window?.isVisible==true, !page.isLoading,page.url==url,url.scheme=="https",
              let host=url.host,ExtensionPolicy.allowedHost(host),url.user==nil,url.password==nil,
              url.port==nil || url.port==443 else {return false}
        return true
    }

    /// No view for this extension exists until its own toolbar row is
    /// pressed. Let WebKit issue a per-tab activeTab grant, never a host grant.
    func showForCurrentPage(_ context: WKWebExtensionContext, from anchor: NSView, page: WKWebView) throws {
        guard context.isLoaded, !context.hasAccessToPrivateData, context.hasPermission(.activeTab),
              context.hasPermission(.scripting), context.currentPermissionMatchPatterns.isEmpty,
              anchor.window?.isVisible == true, page.window === anchor.window, current === page,
              page.configuration.webExtensionController === context.webExtensionController,
              !page.isLoading, let url = page.url, url.scheme == "https",
              let host = url.host, ExtensionPolicy.allowedHost(host), url.user == nil,
              url.password == nil, url.port == nil || url.port == 443 else { throw ExtensionLimit.access }
        let key = ObjectIdentifier(context)
        if windows[key]?.tab.view !== page || windows[key]?.tab.clickedURL != url {
            disconnect(context)
            let window = ExtensionActiveWindow(context, webView:page)
            window.tab.clickedURL = url
            windows[key] = window
            context.didOpenWindow(window)
            context.didFocusWindow(window)
        }
        windows[key]?.commandLease=nil
        do {
            try showAction(context, from:anchor)
            guard let target = tab(for:context), context.hasActiveUserGesture(in:target),
                  context.hasAccess(to:url,in:target) else { throw ExtensionLimit.access }
        } catch {
            disconnect(context)
            throw error
        }
    }

    /// Called only from an explicit browser action (not JS / webpage messages).
    func showAction(_ context: WKWebExtensionContext, from anchor: NSView) throws {
        guard context.isLoaded, anchor.window?.isVisible == true else { throw ExtensionLimit.webKit }
        let tab = tab(for:context)
        guard let action = context.action(for:tab), action.isEnabled else { throw ExtensionLimit.webKit }
        dismiss()
        if !action.presentsPopup {
            guard let tab else { throw ExtensionLimit.access }
            context.performAction(for:tab)
            return
        }
        if let tab { context.userGesturePerformed(in:tab) }
        guard let popover = action.popupPopover else {
            if let tab { context.clearUserGesture(in:tab) }
            throw ExtensionLimit.webKit
        }
        self.anchor = anchor
        presented = popover
        presentedContext = context
        popover.behavior = .transient
        popover.show(relativeTo:anchor.bounds, of:anchor, preferredEdge:.minY)
    }

    func isCurrent(_ page:WKWebView) -> Bool { current === page }

    /// Transfer a confirmed phrase into the genuine Translate popup's visible
    /// text field. No synthetic submit, chrome.* calls or modified package.
    func prefillTranslation(_ context: WKWebExtensionContext, from anchor:NSView,
                            text:String, isCurrent:() -> Bool) async throws {
        guard isCurrent() else { throw ExtensionLibrary.SelectionError.stale }
        try showAction(context,from:anchor)
        guard let popover = presented, let popup = context.action(for:nil)?.popupWebView else {
            throw ExtensionLibrary.SelectionError.unavailable
        }
        let expected = context.baseURL.appendingPathComponent("popup.html")
        for _ in 0..<70 {
            try await Task.sleep(for:.milliseconds(75))
            guard isCurrent(), presented === popover, presentedContext === context, popover.isShown,
                  context.action(for:nil)?.popupWebView === popup else { throw ExtensionLibrary.SelectionError.stale }
            // Optional external fonts can still be loading after the extension
            // initializes its text field; check the real document and controls.
            guard popup.url == expected, popup.window?.isVisible == true else { continue }
            let inserted = try await popup.callAsyncJavaScript("""
                if (location.href !== popupURL || window !== top || document.readyState==='loading') return false;
                const field=document.querySelector('#search-bar input#text-input[type=text]');
                if (!field || !document.querySelector('#search-bar div') || field.disabled || field.readOnly ||
                    !field.getClientRects().length || field.value) return false;
                field.focus();
                field.value=phrase;
                field.setSelectionRange(field.value.length,field.value.length);
                return field.value===phrase;
                """,arguments:["phrase":text,"popupURL":expected.absoluteString],in:nil,contentWorld:.defaultClient)
            if inserted as? Bool == true { return }
        }
        throw ExtensionLibrary.SelectionError.unavailable
    }

    func showOptions(_ context: WKWebExtensionContext, from anchor: NSView) throws {
        guard context.isLoaded, let options = context.optionsPageURL, anchor.window?.isVisible == true,
              let config = context.webViewConfiguration, options.host == context.baseURL.host,
              options.scheme == context.baseURL.scheme else { throw ExtensionLimit.webKit }
        dismiss()
        let size = CGSize(width: min(660,max(320,anchor.window!.frame.width - 90)),
                          height: min(540,max(260,anchor.window!.frame.height - 120)))
        let web = WKWebView(frame: CGRect(origin:.zero,size:size), configuration:config)
        web.navigationDelegate = self
        let content = NSViewController()
        content.view = web
        content.preferredContentSize = size
        let popover = NSPopover()
        popover.contentViewController = content
        popover.behavior = .transient
        presented = popover
        presentedContext = context
        self.anchor = anchor
        web.load(URLRequest(url:options))
        popover.show(relativeTo:anchor.bounds, of:anchor, preferredEdge:.minY)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard presented?.contentViewController?.view === webView,
              let context = presentedContext, context.isLoaded,
              let url = navigationAction.request.url, url.scheme == context.baseURL.scheme,
              url.host == context.baseURL.host else { return .cancel }
        return .allow
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor context: WKWebExtensionContext) async throws {
        guard !basicContexts.contains(context), presentedContext === context, presented?.isShown == true, let anchor else { throw ExtensionLimit.webKit }
        try showOptions(context,from:anchor)
    }

    // No runtime permission escalation. Initial grants come exclusively from
    // the signed manifest and the owner-confirmed native installation sheet.
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.Permission>, Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<URL>, Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns patterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.MatchPattern>, Date?) { ([],nil) }
}
