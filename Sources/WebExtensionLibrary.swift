import AppKit
import Combine
import CryptoKit
import WebKit

@available(macOS 15.4, *)
@MainActor final class ExtensionLibrary: ObservableObject {
    struct Item: Identifiable {
        let id: String
        let name: String
        let version: String
        let icon: NSImage?
        var sites: [String]
        let permissions: [String]
        var enabled: Bool
        var hasPopup = false
        var hasAction = false
        var hasOptions = false
        var hasWorker = false
        var hasCommands = false
        var toolbarOnly = false
        var localSubtitleMode = false
        var localReaderMode = false
        var localStyleMode = false
        var optionalDenied = false
        var domainFilters: StoreDomainFilters?
        var basicFiltering = false
        var canCompileImage = false
        var blockedImageDomain: String?
        var panelPath: String?
        var panelService: StorePanelService?
        var ownedPopupPanel:Bool {
            id==StoreActionPanel.id && version==StoreActionPanel.version &&
            panelPath==StoreActionPanel.manifestPath && permissions==StoreActionPanel.permissions
        }
        var canReceiveSelection: Bool {
            // This adapter recognizes one verified publisher and popup shape.
            // It grants no privileges and never expands the installer policy.
            id == "aapbdbdomjkkjkaonfhkkikfgjllcleb" && enabled && toolbarOnly &&
                hasPopup && sites.isEmpty && permissions == ["contextMenus","storage"]
        }
        var originPopup: Bool {
            hasPopup && !basicFiltering && !toolbarOnly && sites.isEmpty &&
                permissions.contains("activeTab") && !permissions.contains("scripting")
        }
        var siteNameOnly: Bool { basicFiltering || originPopup }
        var onDemand: Bool {
            !basicFiltering && !toolbarOnly && sites.isEmpty && permissions.contains("activeTab") && permissions.contains("scripting")
        }
    }

    private struct Receipt: Codable {
        let id: String
        let sha256: String
        var enabled: Bool
        var storageID: UUID?
        var toolbarOnly: Bool?
        var approvedPermissions: [String]?
        var approvedSites: [String]?
        var filterBinding: String?
        var basicBinding: String?
        var imageRule: StoreImageRule?
        var panelPath: String?
        var approvedPanelService: StorePanelService?
    }

    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SUBTITLE_EXTENSION_TESTING
    /// Only audited CRX bytes are eligible; a Store update must be reviewed again.
    private static let localSubtitlePackages = [
        "kkkbiiikppgjdiebcabomlbidfodipjg": "6c3eb0dd3529f0b8d2c6269c547ba5b0dfeacc3d3a1f15f502b7957a51205474",
        "igldokfoepjianhkgoojiljbbfadcmed": "e138aa79d73bd116aa043739f8ace4043832cae2f2a92d38b1824d1e83ed5ccf"
    ]
    private static func toleratesEmptySubtitleDeclaration(_ id: String, _ issues: [Error]) -> Bool {
        guard id == "igldokfoepjianhkgoojiljbbfadcmed", issues.count == 1 else { return false }
        let issue = issues[0] as NSError
        return issue.domain == WKWebExtension.errorDomain &&
            issue.code == WKWebExtension.Error.invalidManifestEntry.rawValue &&
            issue.localizedDescription.contains("`content_scripts`")
    }
    #endif

    // This allowance is for unchanged signed bytes only. There is no
    // all-sites, optional-origin, private-window or subdomain permission.
    static func stylePattern(forHost input: String) -> String? {
        let host = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ExtensionPolicy.allowedHost(host),
              !host.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        return "https://" + host + "/*"
    }

    private static func isStylePattern(_ value: String) -> Bool {
        guard value.hasPrefix("https://"), value.hasSuffix("/*") else { return false }
        return stylePattern(forHost: String(value.dropFirst(8).dropLast(2))) == value
    }

    private static let basicBinding = "ubol-native-basic-v1:" + StoreImageRule.digest
    private static let basicPermissions = ["activeTab","alarms","declarativeNetRequest","scripting","storage"]

    private struct Instance {
        var item: Item
        let folder: URL
        let webExtension: WKWebExtension?
        var context: WKWebExtensionContext?
        var storageID = UUID()
        var blocker: ContentBlocker?
        var imageBlocker: ContentBlocker?
        var panelRules: ContentBlocker?
        var panelController: WKWebExtensionController?
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var working = false
    @Published private(set) var compilingImageFor: String?
    private var compiler: StoreImageCompiler?
    @Published private(set) var activePanel: StoreSidePanel?
    var panelPresenceChanged: ((Bool) -> Void)?
    private var popupPanel:StoreActionPanel?
    private var popupPanelID:String?
    var ownedPanelPopup:WKWebView? { popupPanel?.popup }
    private(set) var restoreFailures = 0
    private var instances: [String: Instance] = [:]
    private var receipts: [Receipt] = []
    private var closed = false
    private var restored = false
    private var sharingSelection = false
    private let root: URL
    private let dataStore: WKWebsiteDataStore
    private let pages = NSHashTable<WKUserContentController>.weakObjects()
    private var attachedFilters: [String:WKContentRuleList] = [:]
    private var ledger: URL { root.appendingPathComponent("extensions.json") }
    private func package(_ id: String) -> URL { root.appendingPathComponent(id + ".crx") }
    let controller: WKWebExtensionController
    let bridge = ExtensionBrowserBridge()
    var onPresenceChanged: ((Bool) -> Void)?

    init(root: URL, dataStore: WKWebsiteDataStore) {
        self.root = root
        self.dataStore = dataStore
        // A unique configuration per on-disk profile. Each installation also
        // receives an independent WebKit storage identity, including after removal.
        let digest = Array(SHA256.hash(data: Data(root.standardizedFileURL.path.utf8)))
        let profile = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        let configuration: WKWebExtensionController.Configuration = dataStore.isPersistent
            ? .init(identifier:profile) : .nonPersistent()
        let template = WKWebViewConfiguration()
        template.websiteDataStore = dataStore
        configuration.webViewConfiguration = template
        configuration.defaultWebsiteDataStore = dataStore
        controller = WKWebExtensionController(configuration: configuration)
        controller.delegate = bridge
    }

    func updateActiveWebView(_ view: WKWebView?) {
        if !closed { bridge.update(view, controller:controller) }
    }

    func prepareStyleNavigation(_ view: WKWebView?) {
        guard !closed else { return }
        guard let view, view.configuration.websiteDataStore === dataStore,
              view.configuration.webExtensionController === controller,
              pages.contains(view.configuration.userContentController) else {
            bridge.updateStyleNavigation(nil)
            return
        }
        bridge.updateStyleNavigation(view)
    }

    func showAction(id: String, from anchor: NSView, options: Bool = false, activePage: WKWebView? = nil) throws {
        if let instance = instances[id], instance.item.ownedPopupPanel {
            guard !closed,!working,!options,instance.item.enabled,
                  activePage == nil || activePage?.configuration.websiteDataStore === dataStore,
                  let list=instance.panelRules?.preparedList, let source=instance.webExtension else {throw ExtensionLimit.panel}
            let toggleOff = popupPanelID == id
            closePanel()
            guard !toggleOff else {return}
            let session=try StoreActionPanel(source:source,storageID:instance.storageID,persistent:dataStore.isPersistent,rules:list)
            popupPanel=session;popupPanelID=id
            session.onOpen = { [weak self,weak session] in
                guard let self,let session,self.popupPanel===session,self.instances[id]?.item.enabled==true,
                      !self.closed,self.activePanel==nil else {throw ExtensionLimit.panel}
                self.activePanel=try StoreSidePanel(item:instance.item,source:source,storageID:instance.storageID,
                                                    controller:session.controller,rules:list)
                self.panelPresenceChanged?(true)
            }
            session.onDismiss = { [weak self,weak session] in
                if let self,let session,self.popupPanel===session {self.closePanel()}
            }
            do {try session.show(from:anchor)}
            catch {closePanel();throw error}
            return
        }
        if let instance = instances[id], instance.item.panelPath != nil {
            guard !closed, !working, !options, instance.item.enabled,
                  anchor.window?.isVisible == true, let panelController = instance.panelController,
                  let rules = instance.panelRules?.preparedList, let source = instance.webExtension else { throw ExtensionLimit.panel }
            let toggleOff = activePanel?.id == id
            closePanel()
            guard !toggleOff else { return }
            activePanel = try StoreSidePanel(item:instance.item,source:source,
                                            storageID:instance.storageID,controller:panelController,rules:rules)
            panelPresenceChanged?(true)
            return
        }
        guard !closed, let context = instances[id]?.context else { throw ExtensionLimit.webKit }
        if instances[id]?.item.siteNameOnly == true {
            guard !options, !working, let page=activePage, page.configuration.websiteDataStore === dataStore,
                  pages.contains(page.configuration.userContentController) else { throw ExtensionLimit.access }
            try bridge.showSiteAction(context,from:anchor,page:page)
        } else if options { try bridge.showOptions(context, from:anchor) }
        else if instances[id]?.item.onDemand == true {
            guard let activePage else { throw ExtensionLimit.access }
            if instances[id]?.item.localReaderMode == true, let host = activePage.url?.host?.lowercased(),
               host == "readermode.io" || host.hasSuffix(".readermode.io") { throw ExtensionLimit.access }
            try bridge.showForCurrentPage(context, from:anchor, page:activePage)
        } else {
            if instances[id]?.item.localStyleMode == true {
                guard let page = activePage, page.window === anchor.window, !page.isLoading,
                      let url = page.url, url.scheme == "https", context.hasAccess(to:url),
                      bridge.tab(for:context)?.webView?(for:context) === page else { throw ExtensionLimit.access }
            }
            try bridge.showAction(context, from:anchor)
        }
    }

    /// Read at the explicit browser command only, never on selectionchange.
    /// A detached range, field, editor, frame or hidden selection is not eligible.
    private func visibleSelection(_ page: WKWebView, url: URL) async throws -> String {
        let text = try await page.callAsyncJavaScript("""
            if (window !== top || location.href !== documentURL || document.designMode === 'on') return '';
            const blocked = 'input,textarea,select,option,button,[contenteditable],[role=textbox],[role=combobox],[role=searchbox],iframe,frame,object,embed,[hidden],[inert],[aria-hidden=true]';
            const active = document.activeElement;
            if (active?.closest(blocked) || active?.isContentEditable) return '';
            const s = window.getSelection();
            if (!s || s.isCollapsed || s.rangeCount !== 1) return '';
            const r = s.getRangeAt(0);
            const node = r.commonAncestorContainer;
            const parent = node.nodeType===Node.ELEMENT_NODE ? node : node.parentElement;
            if (!parent || parent.getRootNode() !== document || parent.isContentEditable || parent.closest(blocked)) return '';
            if (node===parent && parent.querySelector(blocked)) return '';
            for (let e=parent; e; e=e.parentElement) {
              const style=getComputedStyle(e);
              if(style.visibility!=='visible' || style.display==='none' || Number(style.opacity)===0 ||
                 style.webkitTextSecurity && style.webkitTextSecurity!=='none') return '';
            }
            if (![...r.getClientRects()].some(q=>q.width>0 && q.height>0 && q.bottom>0 && q.right>0 &&
                  q.left<innerWidth && q.top<innerHeight)) return '';
            const value = s.toString().trim();
            return value.length>0 && value.length<=400 ? value : '';
            """,arguments:["documentURL":url.absoluteString],in:nil,contentWorld:.defaultClient)
        guard let value = text as? String else { throw SelectionError.noText }
        let phrase = value.split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ")
        guard !phrase.isEmpty, phrase.utf16.count <= 400,
              !phrase.unicodeScalars.contains(where:{
                  $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
              }) else { throw SelectionError.noText }
        return phrase
    }

    enum SelectionError: Error { case noText, stale, unavailable }

    /// No tab, host, clipboard or scripting permission is added to the extension.
    /// Preview the exact normalized text; revalidate it before sharing just that
    /// string. An ordinary click on the popup never enters this code path.
    func shareSelection(id:String, from anchor:NSView, page:WKWebView,
                        isCurrent:() -> Bool, confirm:(String) async -> Bool) async throws -> Bool {
        guard !sharingSelection, let window = page.window, let instance = instances[id],
              instance.item.canReceiveSelection, let context = instance.context,
              (instance.webExtension?.manifest["action"] as? [String:Any])?["default_popup"] as? String == "popup.html",
              let url = page.url, url.scheme == "https", let host = url.host, ExtensionPolicy.allowedHost(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { throw SelectionError.stale }
        sharingSelection = true
        defer { sharingSelection = false }
        @MainActor func valid() -> Bool {
            !closed && !working && !Task.isCancelled && isCurrent() &&
            instances[id]?.context === context && instances[id]?.item.enabled == true &&
            context.isLoaded && !context.hasAccessToPrivateData && !context.hasAccessToAllURLs &&
            !context.hasAccessToAllHosts && context.currentPermissionMatchPatterns.isEmpty &&
            context.currentPermissions == [.storage,.contextMenus] && context.openTabs.isEmpty &&
            page.configuration.websiteDataStore === dataStore && page.configuration.webExtensionController === controller &&
            pages.contains(page.configuration.userContentController) && bridge.isCurrent(page) &&
            !page.isLoading && page.url == url && page.window === window && anchor.window === window &&
            window.isVisible && window.attachedSheet == nil
        }
        guard valid() else { throw SelectionError.stale }
        let text = try await visibleSelection(page,url:url)
        guard valid() else { throw SelectionError.stale }
        guard await confirm(text) else { return false }
        guard valid(), try await visibleSelection(page,url:url) == text, valid() else { throw SelectionError.stale }
        try await bridge.prefillTranslation(context,from:anchor,text:text,isCurrent:valid)
        return true
    }

    func closePanel() {
        let popup=popupPanel
        popupPanel=nil; popupPanelID=nil
        if let panel=activePanel {
            panel.stop()
            activePanel=nil
            panelPresenceChanged?(false)
        }
        popup?.stop()
    }

    func menuItems(id: String) -> [NSMenuItem] {
        guard !closed, let instance=instances[id],let context=instance.context else {return []}
        if instance.item.onDemand && instance.item.hasCommands {return bridge.onDemandCommandItems(context)}
        guard let tab=bridge.tab(for:context) else {return []}
        let native = (context.action(for:tab)?.menuItems ?? []) + context.menuItems(for:tab)
        return native + bridge.commandItems(context)
    }

    func configure(_ configuration: WKWebViewConfiguration) {
        guard !closed else { return }
        // Private windows do not call this method. Never share compiled
        // filters with an unrelated website store or an extension popup.
        guard configuration.websiteDataStore === dataStore else { return }
        configuration.webExtensionController = controller
        let page = configuration.userContentController
        guard !pages.contains(page) else { return }
        pages.add(page)
        for list in attachedFilters.values { page.add(list) }
    }

    private func updateFilters(_ current: [String:WKContentRuleList]) {
        for (id,list) in attachedFilters where current[id] !== list {
            for page in pages.allObjects { page.remove(list) }
        }
        for (id,list) in current where attachedFilters[id] !== list {
            for page in pages.allObjects { page.add(list) }
        }
        attachedFilters = current
    }

    private func publish() {
        items = receipts.compactMap { instances[$0.id]?.item }
        var lists: [String:WKContentRuleList] = [:]
        for item in items where item.enabled {
            lists[item.id] = instances[item.id]?.blocker?.preparedList
            lists[item.id+".image"] = instances[item.id]?.imageBlocker?.preparedList
        }
        updateFilters(lists)
        onPresenceChanged?(!items.isEmpty)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func read(_ file: URL, limit: Int) throws -> Data {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= limit else { throw StoreFailure.storage }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount:limit + 1), bytes.count == size else { throw StoreFailure.storage }
        return bytes
    }

    private func persist(_ updated: [Receipt]) throws {
        try JSONEncoder().encode(updated).write(to: ledger, options: .atomic)
        receipts = updated
    }

    private static func stage(_ bytes: Data, id: String, offerBasic:Bool=false) async throws -> Instance {
        enum Source: Sendable { case filters(StoreDomainFilters.Import), extensionDirectory(URL) }
        let source = try await Task.detached(priority:.userInitiated) { () throws -> Source in
            let archive = try StorePackage.archive(bytes,id:id,dataOnly:true)
            if let data = try StoreDomainFilters.readAssets(archive) { return .filters(data) }
            // A selected-data receipt can never enable executable contents.
            guard bytes.count <= StorePackage.maxSize else { throw StoreFailure.runtimeSize }
            return .extensionDirectory(try StoreArchive.unpack(archive))
        }.value
        let folder: URL
        switch source {
        case let .extensionDirectory(path): folder = path
        case let .filters(imported):
            try Task.checkCancellation()
            let item = Item(id:id,name:imported.name,version:imported.version,icon:nil,sites:[],
                            permissions:[],enabled:false,domainFilters:imported.filters)
            // A lifecycle-owned empty directory, never an executable unpack.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aer-data-" + UUID().uuidString)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            return Instance(item:item,folder:directory,webExtension:nil,blocker:imported.filters.makeBlocker())
        }
        do {
            try Task.checkCancellation()
            _ = try read(folder.appendingPathComponent("manifest.json"), limit: 256 * 1024)
            let ext: WKWebExtension
            do { ext = try await WKWebExtension(resourceBaseURL: folder) }
            catch { throw ExtensionLimit.webKit }
            let manifest = ext.manifest
            guard let name = ext.displayName, !name.isEmpty, name.count <= 100,
                  !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0) }),
                  let version = manifest["version"] as? String, version.count <= 32, !version.isEmpty,
                  version.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) else { throw StoreFailure.unsupported }
            let size = CGSize(width: 32, height: 32)
            let icon = ext.icon(for: size) ?? ext.actionIcon(for: size)
            // Only the audited, unchanged CRX has this plan. DNR (not
            // DNRWithHostAccess) and no site grant: WebKit is responsible for
            // its native request matching. No injected bridge or custom lists.
            if #available(macOS 27.2, *), offerBasic, id==StoreImageRule.id,
               version==StoreImageRule.version, digest(bytes)==StoreImageRule.digest {
                guard ext.hasBackgroundContent,
                      (manifest["action"] as? [String:Any])?["default_popup"] as? String == "popup.html",
                      Set(basicPermissions).isSubset(of:Set(ext.requestedPermissions.map(\.rawValue))),
                      (manifest["host_permissions"] as? [String]) == ["<all_urls>"],
                      manifest["content_scripts"] == nil, manifest["externally_connectable"] == nil
                else { throw ExtensionLimit.filtering }
                let item=Item(id:id,name:name,version:version,icon:icon,sites:[],permissions:basicPermissions,
                              enabled:false,hasPopup:true,hasWorker:true,basicFiltering:true)
                return Instance(item:item,folder:folder,webExtension:ext)
            }
            if id==StoreActionPanel.id,version==StoreActionPanel.version,digest(bytes)==StoreActionPanel.digest {
                guard ext.errors.isEmpty,ext.hasBackgroundContent,!ext.hasInjectedContent,!ext.hasOptionsPage,
                      ext.requestedPermissions==StoreActionPanel.nativePermissions,ext.allRequestedMatchPatterns.isEmpty,
                      ext.optionalPermissions.isEmpty,
                      (manifest["action"] as? [String:Any])?["default_popup"] as? String=="popup.html",
                      (manifest["side_panel"] as? [String:Any])?["default_path"] as? String==StoreActionPanel.manifestPath else {
                    throw ExtensionLimit.panel
                }
                let item=Item(id:id,name:name,version:version,icon:icon,sites:[],permissions:StoreActionPanel.permissions,
                              enabled:false,hasPopup:true,hasAction:true,hasWorker:true,optionalDenied:true,
                              panelPath:StoreActionPanel.manifestPath)
                return Instance(item:item,folder:folder,webExtension:ext,panelRules:StoreSidePanel.isolationRules(service:nil))
            }
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SUBTITLE_EXTENSION_TESTING
            // Reuse activeTab instead of granting the broad declared host
            // pattern. Only the native toolbar action may select a regular
            // HTTPS document, and navigation revokes the clicked tab lease.
            if Self.localSubtitlePackages[id] == digest(bytes) {
                guard (manifest["content_scripts"] == nil ||
                       (manifest["content_scripts"] as? [[String: Any]])?.isEmpty == true),
                      !ext.hasInjectedContent, !ext.hasOptionsPage, !ext.hasPersistentBackgroundContent,
                      ext.optionalPermissions.isEmpty, ext.optionalPermissionMatchPatterns.isEmpty,
                      ext.requestedPermissions == [.activeTab, .storage, .scripting],
                      manifest["commands"] == nil, manifest["externally_connectable"] == nil,
                      (manifest["action"] as? [String: Any])?["default_popup"] as? String == "popup.html",
                      ext.errors.isEmpty || Self.toleratesEmptySubtitleDeclaration(id, ext.errors)
                else { throw ExtensionLimit.access }
                let item = Item(id: id, name: name, version: version, icon: icon, sites: [],
                                permissions: ["activeTab", "scripting", "storage"], enabled: false,
                                hasPopup: true, hasWorker: ext.hasBackgroundContent, localSubtitleMode: true)
                return Instance(item: item, folder: folder, webExtension: ext)
            }
            #endif
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_READER_EXTENSION_TESTING
            // Both reviewed reader actions work using activeTab. The
            // requested automatic sites and optional origins remain ungranted.
            let readerPackages = [
                "llimhhconnjiflfimocjggfjdlmlhblm": "176fb2eeb1aad487d643061f103f564dfe7793ec9761d794b2d50a2e9a387c0e",
                "boamfheepdiallipiieadpmnklbhadhc": "22d3f88e14247ac7aaf18964cdb14a2837e38b6807ca32b3e399ede256812ea6"
            ]
            if readerPackages[id] == digest(bytes) {
                guard ext.errors.isEmpty, ext.hasBackgroundContent, !ext.hasPersistentBackgroundContent,
                      ext.requestedPermissions == [.activeTab, .scripting, .storage],
                      ext.optionalPermissions.isEmpty, manifest["externally_connectable"] == nil,
                      let action = manifest["action"] as? [String: Any], action["default_popup"] == nil
                else { throw ExtensionLimit.access }
                let item = Item(id: id, name: name, version: version, icon: icon, sites: [],
                                permissions: ["activeTab", "scripting", "storage"], enabled: false,
                                hasAction: true, hasWorker: true, localReaderMode: true,
                                optionalDenied: !ext.optionalPermissionMatchPatterns.isEmpty)
                return Instance(item: item, folder: folder, webExtension: ext)
            }
            #endif
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_STYLE_EXTENSION_TESTING
            if id == "eimadpbcbfnmbkopoojfekhnkhdbieeh", version == "4.9.135",
               digest(bytes) == "0b7857ae92fd3aeab4292bb755aa0f108de6b68bc12f18d0c87fe757cdd40a9d" {
                guard ext.errors.isEmpty, ext.hasInjectedContent, ext.hasBackgroundContent, !ext.hasPersistentBackgroundContent,
                      ext.requestedPermissions == [.alarms,.scripting,.storage], ext.optionalPermissionMatchPatterns.isEmpty,
                      ext.optionalPermissions.isSubset(of:[.contextMenus]),
                      (manifest["action"] as? [String:Any])?["default_popup"] as? String == "ui/popup/index.html"
                else { throw ExtensionLimit.access }
                let item = Item(id:id,name:name,version:version,icon:icon,sites:[],
                                permissions:["alarms","scripting","storage"],enabled:false,
                                hasPopup:true,hasAction:true,hasWorker:true,localStyleMode:true,optionalDenied:true)
                return Instance(item:item,folder:folder,webExtension:ext)
            }
            #endif
            let plan: ExtensionPolicy.AccessPlan
            do { plan = try ExtensionPolicy.review(ext,verifiedID:id) }
            catch ExtensionLimit.filtering {
                // A separately disclosed import of signed data. The extension
                // itself stays uninstalled. Any optional isolated compile requires
                // separate native user consent and a new verification of the CRX.
                let filters = try await Task.detached(priority:.userInitiated) {
                    try StoreDomainFilters.parse(folder)
                }.value
                let eligible = id==StoreImageRule.id && version==StoreImageRule.version &&
                    digest(bytes)==StoreImageRule.digest
                let item = Item(id:id,name:name,version:version,icon:icon,sites:[],permissions:[],
                                enabled:false,domainFilters:filters,canCompileImage:eligible)
                return Instance(item:item,folder:folder,webExtension:ext,blocker:filters.makeBlocker())
            }
            if manifest["side_panel"] != nil {
                let path = try StoreSidePanel.resource(manifest,in:folder)
                let item = Item(id:id,name:name,version:version,icon:icon,sites:[],permissions:plan.permissions,
                                enabled:false,hasAction:true,hasWorker:ext.hasBackgroundContent,optionalDenied:plan.optionalDenied,
                                panelPath:path,panelService:plan.panelService)
                return Instance(item:item,folder:folder,webExtension:ext,panelRules:StoreSidePanel.isolationRules(service:plan.panelService))
            }
            let item = Item(id:id, name:name, version:version, icon:icon, sites:plan.sites,
                            permissions:plan.permissions, enabled:false,
                            hasPopup: (manifest["action"] as? [String:Any])?["default_popup"] is String,
                            hasAction: manifest["action"] != nil && ext.hasBackgroundContent,
                            hasOptions: ext.hasOptionsPage, hasWorker: ext.hasBackgroundContent,
                            hasCommands:(manifest["commands"] as? [String:Any])?.keys.contains(where:{ $0 != "_execute_action" }) == true,
                            toolbarOnly:plan.toolbarOnly,optionalDenied:plan.optionalDenied)
            var approved=item
            if approved.originPopup { approved.hasOptions=false }
            var feedRule: ContentBlocker?
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_YOUTUBE_EXTENSION_TESTING
            // WebKit runs this pinned Unhook package's content script but does
            // not apply its declared stylesheet. Restore just its Home Feed
            // switch with a native, desktop-YouTube-only cosmetic rule; the
            // extension's original setting still controls the HTML marker.
            if id == "khncfooichmfjbepaaaebmommgaepoid", version == "1.6.9",
               digest(bytes) == "8622b2698dff08baae26a8c3638f524e66dfc12562e728694819fa1ef2e28023",
               plan.sites == ["https://m.youtube.com/*", "https://www.youtube.com/*"] {
                feedRule = ContentBlocker.temporary {
                    let selector = "html[hide_feed=true] ytd-browse[page-subtype=home] .ytd-rich-grid-renderer, html[hide_feed=true] ytd-browse[role=main]:not([page-subtype]):not(:has(#header #page-header-container)):has(ytd-feed-filter-chip-bar-renderer) .ytd-rich-grid-renderer"
                    let rule = [["trigger": ["url-filter": "^https://www[.]youtube[.]com/"],
                                 "action": ["type": "css-display-none", "selector": selector]]]
                    return String(decoding: try JSONSerialization.data(withJSONObject: rule), as: UTF8.self)
                }
            }
            #endif
            return Instance(item:approved, folder:folder, webExtension:ext, blocker:feedRule)
        } catch {
            try? FileManager.default.removeItem(at:folder)
            throw error
        }
    }

    private func load(_ instance: inout Instance) throws {
        if instance.item.panelPath != nil {
            guard let list = instance.panelRules?.preparedList else { throw ExtensionLimit.panel }
            if instance.panelController == nil && !instance.item.ownedPopupPanel {
                instance.panelController = StoreSidePanel.controller(storageID:instance.storageID,persistent:dataStore.isPersistent,rules:list)
            }
            instance.item.enabled = true
            return
        }
        if instance.item.domainFilters != nil {
            guard instance.blocker?.preparedList != nil else { throw ExtensionLimit.filtering }
            instance.item.enabled = true
            return
        }
        guard let executable = instance.webExtension else { throw StoreFailure.unsupported }
        let context = WKWebExtensionContext(for: executable)
        context.uniqueIdentifier = instance.storageID.uuidString.lowercased()
        context.hasAccessToPrivateData = false
        for permission in executable.requestedPermissions {
            let allowed = instance.item.permissions.contains(permission.rawValue)
            context.setPermissionStatus(allowed ? .grantedExplicitly : .deniedExplicitly, for:permission)
        }
        for pattern in executable.allRequestedMatchPatterns {
            if instance.item.toolbarOnly || instance.item.localStyleMode { context.setPermissionStatus(.deniedExplicitly, for:pattern) }
            else if instance.item.sites.contains(pattern.string) { context.setPermissionStatus(.grantedExplicitly, for:pattern) }
        }
        if instance.item.localStyleMode {
            guard instance.item.sites.count == 1, let pattern = instance.item.sites.first, Self.isStylePattern(pattern) else {
                throw ExtensionLimit.access
            }
            context.setPermissionStatus(.grantedExplicitly, for:try WKWebExtension.MatchPattern(string:pattern))
        }
        for permission in executable.optionalPermissions {
            context.setPermissionStatus(.deniedExplicitly, for:permission)
        }
        // Do not pre-answer optional origins using deniedExplicitly:
        // WebKit can report a successful request even with no access. Leave
        // origins ungranted and let the delegate deny every runtime request.
        guard context.currentPermissionMatchPatterns.isDisjoint(with:executable.optionalPermissionMatchPatterns)
        else { throw ExtensionLimit.optional }
        try controller.load(context)
        let hostlessAction = ExtensionPolicy.hostlessUnboundAction(executable)
        let unboundAction = (instance.item.onDemand || hostlessAction) && context.commands.count == 1 &&
            context.commands.first?.id == "_execute_action" && context.commands.first?.activationKey == nil &&
            ExtensionPolicy.onlyUnboundActionNotice(executable,issues:context.errors)
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SUBTITLE_EXTENSION_TESTING
        let knownEmptyDeclaration = instance.item.localSubtitleMode &&
            Self.toleratesEmptySubtitleDeclaration(instance.item.id, context.errors)
        #else
        let knownEmptyDeclaration = false
        #endif
        guard context.isLoaded, (context.errors.isEmpty || unboundAction || knownEmptyDeclaration), !context.hasAccessToPrivateData,
              !context.hasAccessToAllURLs, !context.hasAccessToAllHosts,
              Set(context.currentPermissions.map(\.rawValue)) == Set(instance.item.permissions),
              Set(context.currentPermissionMatchPatterns.map(\.string)) == Set(instance.item.sites) else {
            try controller.unload(context)
            throw StoreFailure.unsupported
        }
        if instance.item.localReaderMode || instance.item.localStyleMode {
            for command in context.commands {
                command.activationKey = nil
                command.modifierFlags = []
            }
        }
        instance.context = context
        if instance.item.siteNameOnly { bridge.registerSiteAction(context) }
        else if instance.item.localStyleMode { bridge.registerStyleNavigation(context) }
        else { bridge.sync(context) }
        instance.item.enabled = true
        if (instance.item.toolbarOnly || instance.item.basicFiltering || instance.item.localStyleMode || hostlessAction) && instance.item.hasWorker {
            Task { @MainActor [weak context] in
                guard let context, context.isLoaded else { return }
                try? await context.loadBackgroundContent()
            }
        }
    }

    func restore() async {
        guard !closed, !restored else { return }
        restored = true
        working = true
        defer { working = false; publish() }
        guard FileManager.default.fileExists(atPath: ledger.path) else { return }
        do {
            let info = try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw StoreFailure.storage }
            let saved = try JSONDecoder().decode([Receipt].self, from: Self.read(ledger, limit: 64 * 1024))
            guard saved.count <= 16, Set(saved.map(\.id)).count == saved.count, saved.allSatisfy({StoreSite.validID($0.id)}) else { throw StoreFailure.storage }
            receipts = saved
            for receipt in saved {
                if closed { return }
                do {
                    let signed = try Self.read(package(receipt.id), limit:StorePackage.transferLimit)
                    guard Self.digest(signed) == receipt.sha256 else { throw StoreFailure.signature }
                    let basic = receipt.basicBinding == Self.basicBinding
                    if basic {
                        guard receipt.id == StoreImageRule.id, receipt.sha256 == StoreImageRule.digest,
                              receipt.storageID != nil, receipt.approvedSites == [], receipt.imageRule == nil,
                              receipt.approvedPermissions == Self.basicPermissions, receipt.toolbarOnly == false
                        else { throw StoreFailure.storage }
                    }
                    var instance = try await Self.stage(signed,id:receipt.id,offerBasic:basic)
                    if closed { try? FileManager.default.removeItem(at:instance.folder); return }
                    // A future API change must never turn popup-only consent into site access.
                    if instance.item.localStyleMode {
                        guard let sites = receipt.approvedSites, sites.count == 1, sites.allSatisfy(Self.isStylePattern),
                              receipt.approvedPermissions == instance.item.permissions else {
                            try? FileManager.default.removeItem(at:instance.folder)
                            throw StoreFailure.storage
                        }
                        instance.item.sites = sites
                    }
                    let sitesMatch = receipt.approvedSites.map { $0 == instance.item.sites } ?? true
                    let rightsMatch = receipt.approvedPermissions.map { $0 == instance.item.permissions }
                        ?? (!instance.item.permissions.contains("webRequest") && !instance.item.optionalDenied)
                    guard sitesMatch, rightsMatch, (receipt.toolbarOnly ?? false) == instance.item.toolbarOnly,
                          receipt.filterBinding == instance.item.domainFilters?.binding,
                          receipt.basicBinding == (instance.item.basicFiltering ? Self.basicBinding : nil),
                          receipt.panelPath == instance.item.panelPath,
                          receipt.approvedPanelService == instance.item.panelService else {
                        try? FileManager.default.removeItem(at:instance.folder)
                        throw StoreFailure.storage
                    }
                    // Old receipts were approved only for static content scripts.
                    if let binding = receipt.storageID { instance.storageID = binding }
                    else if !instance.item.permissions.isEmpty || instance.item.hasPopup ||
                            instance.item.hasOptions || instance.item.hasWorker {
                        try? FileManager.default.removeItem(at: instance.folder)
                        throw StoreFailure.storage
                    }
                    if let blocker = instance.blocker ?? instance.panelRules {
                        do { _ = try await blocker.prepare() }
                        catch {
                            try? FileManager.default.removeItem(at:instance.folder)
                            throw ExtensionLimit.filtering
                        }
                        if closed { try? FileManager.default.removeItem(at:instance.folder); return }
                    }
                    if let rule=receipt.imageRule {
                        do {
                            guard instance.item.canCompileImage, rule.valid, receipt.sha256==StoreImageRule.digest,
                                  receipt.storageID != nil, receipt.approvedPermissions==[], receipt.approvedSites==[]
                            else { throw ExtensionLimit.filtering }
                            let blocker=try rule.blocker()
                            _ = try await blocker.prepare()
                            if closed { try? FileManager.default.removeItem(at:instance.folder); return }
                            instance.item.blockedImageDomain=rule.domain
                            instance.imageBlocker=blocker
                        } catch {
                            // A malformed/unsupported optional rule cannot expand the
                            // data-only grant or prevent removing the original list.
                            restoreFailures+=1
                        }
                    }
                    if receipt.enabled {
                        do { try load(&instance) } catch { restoreFailures += 1 }
                    }
                    instances[receipt.id] = instance
                } catch { restoreFailures += 1 }
            }
        } catch { restoreFailures += 1; closed = true }
    }

    /// The confirmation boundary is native. Never source acceptance from a website.
    func install(id: String, fetch: (String) async throws -> Data = StoreTransfer.download(id:),
                 offerBasic:Bool=false, isCurrent: () -> Bool, listsOnly:() -> Bool={false},
                 styleHost:() -> String?={nil},
                 confirm: (Item) async -> Bool) async throws -> Bool {
        guard restored, !closed, !working, StoreSite.validID(id), instances[id] == nil,
              receipts.count < 16, !receipts.contains(where: { $0.id == id }), isCurrent() else { throw StoreFailure.wrongSite }
        working = true
        defer { working = false }
        let bytes = try await fetch(id)
        guard !closed, !Task.isCancelled, isCurrent() else { return false }
        var instance = try await Self.stage(bytes,id:id,offerBasic:offerBasic)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at:instance.folder) } }
        guard !closed, !Task.isCancelled, isCurrent(), await confirm(instance.item),
              !closed, !Task.isCancelled, isCurrent() else { return false }
        if instance.item.localStyleMode {
            guard let host=styleHost(), let pattern=Self.stylePattern(forHost:host) else { throw ExtensionLimit.styleHost }
            instance.item.sites = [pattern]
        }
        if instance.item.basicFiltering && listsOnly() {
            // The alternative is a separate import and confirmation of the
            // same verified bytes. No worker is loaded for that decision.
            try FileManager.default.removeItem(at:instance.folder)
            instance = try await Self.stage(bytes,id:id)
            guard instance.item.domainFilters != nil, !closed, !Task.isCancelled, isCurrent(),
                  await confirm(instance.item), !closed, !Task.isCancelled, isCurrent() else { return false }
        }
        if let blocker = instance.blocker ?? instance.panelRules {
            do { _ = try await blocker.prepare() }
            catch { throw instance.panelRules == nil ? ExtensionLimit.filtering : ExtensionLimit.webKit }
            guard !closed, !Task.isCancelled, isCurrent() else { return false }
        }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes:[.posixPermissions:0o700])
        guard try root.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else { throw StoreFailure.storage }
        try bytes.write(to: package(id), options:.atomic)
        do {
            try load(&instance)
            try persist(receipts + [Receipt(id:id, sha256:Self.digest(bytes), enabled:true,
                storageID:instance.storageID, toolbarOnly:instance.item.toolbarOnly,
                approvedPermissions:instance.item.permissions, approvedSites:instance.item.sites,
                filterBinding:instance.item.domainFilters?.binding,
                basicBinding:instance.item.basicFiltering ? Self.basicBinding : nil,panelPath:instance.item.panelPath,
                approvedPanelService:instance.item.panelService)])
        } catch {
            if let context = instance.context { bridge.unregisterStyleNavigation(context); bridge.disconnect(context); try? controller.unload(context) }
            try? fm.removeItem(at:package(id))
            throw error
        }
        keep = true
        instances[id] = instance
        publish()
        return true
    }

    /// Only this explicit native command is allowed to run the isolated
    /// compiler. Loading a saved rule never executes any extension code.
    func compileImageRule(id: String, domain: String, confirm: (String) async -> Bool) async throws -> Bool {
        guard !closed, !working, compiler==nil, let host=StoreImageRule.normalize(domain),
              let candidate=instances[id], candidate.item.canCompileImage, candidate.item.enabled,
              candidate.item.blockedImageDomain != host, !Task.isCancelled else { throw ExtensionLimit.filtering }
        let receiptID=candidate.storageID
        guard await confirm(host), !closed, !working, !Task.isCancelled, compiler==nil,
              instances[id]?.storageID==receiptID, instances[id]?.item.enabled==true,
              instances[id]?.item.blockedImageDomain==candidate.item.blockedImageDomain else { return false }
        let job=StoreImageCompiler()
        compiler=job
        compilingImageFor=id
        defer { if compiler===job { cancelImageCompilation() } }
        let file=package(id)
        func active() -> Bool {
            !closed && !Task.isCancelled && compiler===job && instances[id]?.storageID==receiptID &&
            instances[id]?.item.enabled==true
        }
        do {
            let bytes=try await Task.detached {
                try Self.read(file,limit:StorePackage.maxSize)
            }.value
            guard active() else { return false }
            let rule=try await job.compile(bytes,host:host)
            guard active() else { return false }
            let blocker=try rule.blocker()
            _ = try await blocker.prepare()
            guard active(), var instance=instances[id],
                  let index=receipts.firstIndex(where:{ $0.id==id && $0.storageID==receiptID &&
                      $0.sha256==StoreImageRule.digest && $0.enabled }) else { return false }
            var updated=receipts
            updated[index].imageRule=rule
            try persist(updated)
            instance.item.blockedImageDomain=host
            instance.imageBlocker=blocker
            instances[id]=instance
            publish()
            return true
        } catch {
            if !active() { return false }
            throw error
        }
    }

    func cancelImageCompilation() {
        compiler?.stop()
        compiler=nil
        compilingImageFor=nil
    }

    func clearImageRule(id:String) throws {
        guard !closed, !working, var instance=instances[id], instance.item.canCompileImage,
              let index=receipts.firstIndex(where:{ $0.id==id }) else { throw StoreFailure.storage }
        if compilingImageFor==id { cancelImageCompilation() }
        var updated=receipts
        updated[index].imageRule=nil
        try persist(updated)
        instance.item.blockedImageDomain=nil
        instance.imageBlocker=nil
        instances[id]=instance
        publish()
    }

    func setEnabled(_ enabled: Bool, id: String) throws {
        guard !closed, !working, var instance = instances[id], let index = receipts.firstIndex(where:{$0.id == id}) else { throw StoreFailure.storage }
        guard enabled != instance.item.enabled else { return }
        if !enabled && compilingImageFor==id { cancelImageCompilation() }
        var updated = receipts
        updated[index].enabled = enabled
        if enabled {
            try load(&instance)
            do { try persist(updated) }
            catch { if let context = instance.context { bridge.unregisterStyleNavigation(context); bridge.disconnect(context); try? controller.unload(context) }; throw error }
        } else if instance.item.domainFilters != nil || instance.item.panelPath != nil {
            try persist(updated)
            if activePanel?.id == id || popupPanelID == id { closePanel() }
            if let panelController = instance.panelController {
                for context in panelController.extensionContexts { try panelController.unload(context) }
                if instance.item.panelService != nil { instance.panelController = nil }
            }
            instance.item.enabled = false
        } else {
            guard let context = instance.context else { throw StoreFailure.storage }
            try persist(updated)
            bridge.unregisterStyleNavigation(context)
            bridge.disconnect(context)
            try controller.unload(context)
            instance.context = nil
            instance.item.enabled = false
        }
        instances[id] = instance
        publish()
    }

    func remove(id: String) throws {
        guard !closed, !working, let instance = instances[id] else { throw StoreFailure.storage }
        if instance.item.enabled { try setEnabled(false, id:id) }
        try persist(receipts.filter { $0.id != id })
        instances[id] = nil
        publish()
        let storageID = instance.item.panelService?.publisherID ?? instance.storageID.uuidString.lowercased()
        let dataController: WKWebExtensionController
        if let rules = instance.panelRules?.preparedList {
            dataController = instance.panelController ??
                StoreSidePanel.controller(storageID:instance.storageID,persistent:dataStore.isPersistent,rules:rules)
        } else { dataController = controller }
        Task { @MainActor [controller = dataController] in
            let types = WKWebExtensionController.allExtensionDataTypes
            let records = await controller.dataRecords(ofTypes:types).filter { $0.uniqueIdentifier == storageID }
            if !records.isEmpty { await controller.removeData(ofTypes:types, from:records) }
        }
        try FileManager.default.removeItem(at:instance.folder)
        try FileManager.default.removeItem(at:package(id))
    }

    func shutdown() {
        closed = true
        bridge.updateStyleNavigation(nil)
        cancelImageCompilation()
        onPresenceChanged = nil
        closePanel()
        panelPresenceChanged = nil
        updateFilters([:])
        pages.removeAllObjects()
        for instance in instances.values {
            if let panelController = instance.panelController {
                for context in panelController.extensionContexts { try? panelController.unload(context) }
            }
            if let context = instance.context { bridge.unregisterStyleNavigation(context); bridge.disconnect(context); try? controller.unload(context) }
            try? FileManager.default.removeItem(at:instance.folder)
        }
        instances.removeAll()
        items.removeAll()
    }
}
