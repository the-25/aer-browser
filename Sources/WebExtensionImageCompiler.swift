import AppKit
import CryptoKit
import Network
import WebKit

/// A user-initiated compiler, not an extension installation. The only data
/// crossing into the profile is one validated, reversible third-party image
/// rule. Private tabs and the regular browser controller never see the worker.
@available(macOS 15.4, *)
struct StoreImageRule: Codable, Equatable, Sendable {
    static let id = "ddkjiahejlhfcafbddmgiahcphecmpfh"
    static let digest = "d475be0990b1969cc5452d2621fe1261bd4d4bdf4ab2cb87b83afb5f62a9ecb8"
    static let version = "2026.1210.1510"
    private static let scope = "third-party-image-top-v1:" + digest
    let domain: String
    private let binding: String
    var valid: Bool { binding == Self.scope && Self.normalize(domain) == domain }

    static func normalize(_ text: String) -> String? {
        let input = text.trimmingCharacters(in:.whitespaces)
        guard input.utf8.count <= 160, input.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let domain = input.lowercased()
        let parts = domain.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count >= 3, let tld = parts.last, tld.count >= 2,
              tld.utf8.allSatisfy({ (97...122).contains($0) }),
              StoreDomainFilters.validDomain(domain),
              !["chromewebstore.google.com","chrome.google.com","clients2.google.com",
                "clients2.googleusercontent.com"].contains(where:{domain.hasSuffix("."+$0)})
        else { return nil }
        return domain
    }

    /// No vendor regex, headers, redirects, generic script, exception, other
    /// resource types or extra domains enter the ordinary page configuration.
    static func accept(_ output: Data, host: String) throws -> StoreImageRule {
        guard normalize(host)==host, output.count<=1024,
              let rows = try JSONSerialization.jsonObject(with:output) as? [[String:Any]],
              rows.count==1, let row=rows.first,
              Set(row.keys)==["priority","action","condition"], row["priority"] as? Int == 10,
              row["action"] as? [String:String] == ["type":"block"],
              let c=row["condition"] as? [String:Any],
              Set(c.keys)==["domainType","resourceTypes","requestDomains"],
              c["domainType"] as? String == "thirdParty",
              c["resourceTypes"] as? [String] == ["image"],
              c["requestDomains"] as? [String] == [host] else { throw ExtensionLimit.filtering }
        return StoreImageRule(domain:host,binding:scope)
    }

    @MainActor func blocker() throws -> ContentBlocker {
        guard valid else { throw ExtensionLimit.filtering }
        return ContentBlocker.temporary {
            let trigger: [String:Any] = [
                "url-filter": ContentBlocker.networkFilter(for:domain),
                "resource-type":["image"], "load-type":["third-party"],
                "load-context":["top-frame"], "if-top-url":["^https?://"]
            ]
            let rule: [String:Any] = ["trigger":trigger,"action":["type":"block"]]
            return String(decoding:try JSONSerialization.data(withJSONObject:[rule]),as:UTF8.self)
        }
    }
}

/// Only the exact, independently verified CRX3 is trusted. This disposable
/// working tree is NOT itself store-signed. Original vendor JS is unchanged;
/// the generated manifest points at a separate browser bootstrap and tightens
/// the extension CSP. No nativeMessaging or new manifest permission.
@available(macOS 15.4, *)
private struct StoreCompilerBundle: Sendable {
    let root: URL
    let fingerprints: [String:Data]

    static func prepare(_ bytes: Data) throws -> Self {
        guard SHA256.hash(data:bytes).map({String(format:"%02x",$0)}).joined()==StoreImageRule.digest
        else { throw StoreFailure.signature }
        let url = try StoreArchive.unpack(StorePackage.archive(bytes,id:StoreImageRule.id))
        var keep=false
        defer { if !keep { try? FileManager.default.removeItem(at:url) } }
        let manifest = url.appendingPathComponent("manifest.json")
        guard var m = try JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as? [String:Any],
              m["version"] as? String == StoreImageRule.version,
              m["manifest_version"] as? Int == 3,
              let permissions = m["permissions"] as? [String],
              permissions.contains("offscreen"), !permissions.contains("nativeMessaging"),
              m["background"] as? [String:String] == ["service_worker":"/js/background.js","type":"module"],
              m["content_security_policy"] == nil, m["externally_connectable"] == nil
        else { throw ExtensionLimit.filtering }
        var expected=try hashes(url)
        m["background"] = ["type":"module","service_worker":"aer-entry.js"]
        m["content_security_policy"] = ["extension_pages":
            "default-src 'none'; script-src 'self'; worker-src 'self'; object-src 'none'; connect-src 'self'; " +
            "img-src 'self'; frame-src 'none'; media-src 'none'; base-uri 'none'; form-action 'none'"]
        let generated = [
            "aer-host.html":Data("<title>Isolated host</title>".utf8),
            "aer-off.js":Data(StoreWorkerScripts.adapter.utf8),
            "aer-entry.js":Data("import './aer-off.js';import './js/background.js';".utf8),
            "manifest.json":try JSONSerialization.data(withJSONObject:m,options:[.sortedKeys])
        ]
        for (name,bytes) in generated {
            try bytes.write(to:url.appendingPathComponent(name),
                            options:name=="manifest.json" ? .atomic : .withoutOverwriting)
            expected[name]=Data(SHA256.hash(data:bytes))
        }
        guard try hashes(url)==expected else { throw StoreFailure.signature }
        keep=true
        return Self(root:url,fingerprints:expected)
    }

    static func hashes(_ root: URL) throws -> [String:Data] {
        var hashes=[String:Data]()
        for path in try FileManager.default.subpathsOfDirectory(atPath:root.path) {
            let file=root.appendingPathComponent(path)
            let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey,.fileSizeKey])
            guard info.isSymbolicLink==false else { throw StoreFailure.signature }
            if info.isDirectory==true { continue }
            guard info.isRegularFile==true, let n=info.fileSize, n<=48*1024*1024 else { throw StoreFailure.archive }
            hashes[path]=Data(SHA256.hash(data:try Data(contentsOf:file,options:.mappedIfSafe)))
        }
        return hashes
    }
}

/// A one-shot worker session. No browser tabs, shared stores, offered
/// permissions, live page content, system process, microphone or uploads.
@available(macOS 15.4, *)
@MainActor final class StoreImageCompiler: NSObject, WKNavigationDelegate, WKUIDelegate, WKWebExtensionControllerDelegate {
    private static let privileges: Set<WKWebExtension.Permission> = [.storage,.alarms,.declarativeNetRequest,.scripting]
    private var receiver: WKWebView?
    private var document: WKWebView?
    private var targets = [ObjectIdentifier:URL]()
    private var context: WKWebExtensionContext?
    private var controller: WKWebExtensionController?
    private var blocker: ContentBlocker?
    private var sink: NWListener?
    private var stopped=false
    private var started=false

    func stop() {
        guard !stopped else { return }
        stopped=true
        targets.removeAll()
        document?.stopLoading()
        document=nil
        receiver?.stopLoading()
        receiver=nil
        if let context, context.isLoaded { try? controller?.unload(context) }
        context=nil
        controller=nil
        sink?.cancel()
        sink=nil
        blocker=nil
    }

    private func active() throws {
        guard !stopped, !Task.isCancelled else { throw CancellationError() }
    }

    private func verify(_ ctx: WKWebExtensionContext) throws {
        try active()
        guard context === ctx, ctx.isLoaded, ctx.openTabs.isEmpty, !ctx.hasAccessToPrivateData,
              !ctx.hasAccessToAllURLs, !ctx.hasAccessToAllHosts, ctx.currentPermissionMatchPatterns.isEmpty,
              ctx.currentPermissions==Self.privileges, ctx.errors.isEmpty,
              controller?.extensionContexts.count==1 else { throw ExtensionLimit.filtering }
    }

    func compile(_ bytes: Data, host: String) async throws -> StoreImageRule {
        try active()
        guard !started, StoreImageRule.normalize(host)==host else { throw ExtensionLimit.filtering }
        started=true
        let timeout=Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(90)); self?.stop() } catch {}
        }
        defer { timeout.cancel(); stop() }
        let bundle=try await Task.detached { try StoreCompilerBundle.prepare(bytes) }.value
        defer { stop(); try? FileManager.default.removeItem(at:bundle.root) }
        try active()
        let ctx=try await start(bundle)
        try verify(ctx)
        let hostPage=try await open(ctx,task:false)
        let ready=try await hostPage.callAsyncJavaScript(StoreWorkerScripts.relay,
            arguments:["ticket":UUID().uuidString,"filter":"||"+host+"^$image,third-party"],in:nil,contentWorld:.page)
        guard ready as? Bool == true else { throw ExtensionLimit.filtering }
        var phase=1
        while true {
            try await Task.sleep(for:.milliseconds(100))
            try verify(ctx)
            guard hostPage.url==ctx.baseURL.appendingPathComponent("aer-host.html"),
                  let step=try await hostPage.evaluateJavaScript("aerStep()") as? Int
            else { throw ExtensionLimit.filtering }
            if step==0 { continue }
            if step==4 && phase==3 { break }
            guard step==phase else { throw ExtensionLimit.filtering }
            if step==1 && document==nil {
                _=try await open(ctx,task:true)
            } else if step==2, let current=document {
                targets.removeValue(forKey:ObjectIdentifier(current))
                current.stopLoading()
                document=nil
            } else { throw ExtensionLimit.filtering }
            try verify(ctx)
            guard try await hostPage.evaluateJavaScript("aerAck()") as? Bool==true
            else { throw ExtensionLimit.filtering }
            phase+=1
        }
        try verify(ctx)
        // Wait for uBO's own settings reply, not just the compiler response:
        // native WebKit DNR registration can finish appreciably later.
        let value=try await hostPage.callAsyncJavaScript("""
            if (!aerComplete()) return null;
            const key='sandboxFilters.dnrRules';
            const rows=(await browser.storage.local.get(key))[key];
            if (!Array.isArray(rows) || rows.length!==1) return null;
            const actual=(await browser.declarativeNetRequest.getDynamicRules()).filter(r=>
                r.condition?.requestDomains?.includes(host));
            if (actual.length!==1 || actual[0].id<=0 || actual[0].action?.type!=='block' ||
                Object.keys(actual[0].action).length!==1) return null;
            const c=actual[0].condition;
            if (Object.keys(c).length!==3 || c.domainType!=='thirdParty' ||
                c.requestDomains.length!==1 || c.resourceTypes?.length!==1 || c.resourceTypes[0]!=='image') return null;
            const json=JSON.stringify(rows);
            return json.length<=1024 ? json : null;
            """,arguments:["host":host],in:nil,contentWorld:.page)
        try verify(ctx)
        guard let json=value as? String, document==nil else { throw ExtensionLimit.filtering }
        let rule=try StoreImageRule.accept(Data(json.utf8),host:host)
        let unchanged=try await Task.detached { try StoreCompilerBundle.hashes(bundle.root)==bundle.fingerprints }.value
        try verify(ctx)
        guard unchanged else { throw StoreFailure.signature }
        return rule
    }

    private func start(_ bundle: StoreCompilerBundle) async throws -> WKWebExtensionContext {
        let source=try await WKWebExtension(resourceBaseURL:bundle.root)
        try active()
        guard source.errors.isEmpty, Self.privileges.isSubset(of:source.requestedPermissions)
        else { throw ExtensionLimit.filtering }
        let parameters=NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        let listener=try NWListener(using:parameters)
        listener.newConnectionHandler={ $0.cancel() }
        sink=listener
        listener.start(queue:.main)
        for _ in 0..<40 {
            try active()
            if listener.port != nil { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        guard let port=listener.port else { throw ExtensionLimit.filtering }
        let store=WKWebsiteDataStore.nonPersistent()
        var proxy=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        proxy.allowFailover=false
        store.proxyConfigurations=[proxy]
        let template=WKWebViewConfiguration()
        template.websiteDataStore=store
        template.preferences.javaScriptCanOpenWindowsAutomatically=false
        let filter=ContentBlocker.temporary {
            #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^webkit-extension://"},"action":{"type":"ignore-previous-rules"}}]"#
        }
        blocker=filter
        template.userContentController.add(try await filter.prepare())
        try active()
        let config=WKWebExtensionController.Configuration.nonPersistent()
        config.defaultWebsiteDataStore=store
        config.webViewConfiguration=template
        let isolate=WKWebExtensionController(configuration:config)
        let ctx=WKWebExtensionContext(for:source)
        controller=isolate
        context=ctx
        isolate.delegate=self
        ctx.hasAccessToPrivateData=false
        for permission in source.requestedPermissions.union(source.optionalPermissions) {
            ctx.setPermissionStatus(Self.privileges.contains(permission) ? .grantedExplicitly : .deniedExplicitly,for:permission)
        }
        for pattern in source.allRequestedMatchPatterns { ctx.setPermissionStatus(.deniedExplicitly,for:pattern) }
        try isolate.load(ctx)
        try verify(ctx)
        try await ctx.loadBackgroundContent()
        return ctx
    }

    private func open(_ ctx: WKWebExtensionContext, task: Bool) async throws -> WKWebView {
        try verify(ctx)
        guard (task ? document==nil && receiver != nil : receiver==nil), ctx.baseURL.scheme=="webkit-extension",
              let cfg=ctx.webViewConfiguration, cfg.webExtensionController===controller,
              !cfg.websiteDataStore.isPersistent, cfg.websiteDataStore === controller?.configuration.defaultWebsiteDataStore
        else { throw ExtensionLimit.filtering }
        let url=ctx.baseURL.appendingPathComponent(task ? "js/offscreen/compile-filters.html" : "aer-host.html")
        let view=WKWebView(frame:.init(x:0,y:0,width:1,height:1),configuration:cfg)
        if task { document=view } else { receiver=view }
        targets[ObjectIdentifier(view)]=url
        view.navigationDelegate=self
        view.uiDelegate=self
        view.load(URLRequest(url:url))
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(100))
            try verify(ctx)
            if view.window==nil && view.url==url && !view.isLoading { return view }
        }
        throw ExtensionLimit.filtering
    }

    func webView(_ webView:WKWebView, decidePolicyFor request:WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let target = targets[ObjectIdentifier(webView)], context?.isLoaded == true, request.request.httpMethod == "GET",
              request.targetFrame?.isMainFrame == true, !request.shouldPerformDownload, request.request.url == target
        else { return .cancel }
        return .allow
    }

    func webView(_ webView:WKWebView, decidePolicyFor response:WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard let target = targets[ObjectIdentifier(webView)], response.response.url == target,
              response.isForMainFrame, response.canShowMIMEType, response.response.mimeType == "text/html"
        else { return .cancel }
        return .allow
    }

    func webView(_ webView:WKWebView, createWebViewWith configuration:WKWebViewConfiguration,
                 for navigationAction:WKNavigationAction, windowFeatures:WKWindowFeatures) -> WKWebView? { nil }
    func webView(_ webView:WKWebView, runOpenPanelWith parameters:WKOpenPanelParameters,
                 initiatedByFrame frame:WKFrameInfo, completionHandler:@escaping ([URL]?) -> Void) { completionHandler(nil) }
    func webView(_ webView:WKWebView, requestMediaCapturePermissionFor origin:WKSecurityOrigin,
                 initiatedByFrame frame:WKFrameInfo, type:WKMediaCaptureType,
                 decisionHandler:@escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView) { stop() }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.Permission>, Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls:Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<URL>,Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns patterns:Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.MatchPattern>,Date?) { ([],nil) }
}

@available(macOS 15.4, *)
enum StoreWorkerScripts {
    /// A separate module is imported *before* the original entry point.
    /// No permission, API call or response is fabricated. The enum is the
    /// finite resource vocabulary in WebKit's public DNR translator, supplied
    /// as constants only when the installed engine already exposes DNR.
    static let adapter = """
    const rt = browser.runtime, origin = rt.getURL('').replace(/\\/$/, '');
    if (typeof document !== 'undefined' || self.location.href !== rt.getURL('aer-entry.js') ||
        chrome.offscreen !== undefined) throw new Error('Invalid worker context');
    const dnr = browser.declarativeNetRequest;
    if (typeof dnr?.getDynamicRules !== 'function') throw new Error('No native DNR');
    if (dnr.ResourceType === undefined) {
        const types = 'font image main_frame media other ping script stylesheet sub_frame websocket xmlhttprequest'.split(' ');
        Object.defineProperty(dnr, 'ResourceType', {
            value:Object.freeze(Object.fromEntries(types.map(x => [x.toUpperCase(), x])))
        });
    }
    let ticket = null, pending = false, phase = 0;
    rt.onMessage.addListener((m,s,reply) => {
        if (m?.what !== 'aer:init' || ticket !== null || s.id !== rt.id || s.tab ||
            s.url !== rt.getURL('aer-host.html') || s.origin !== origin ||
            typeof m.ticket !== 'string' || m.ticket.length !== 36) return false;
        ticket = m.ticket;
        rt.sendMessage({what:'aer:worker',ticket,op:'ready'})
          .then(r=>reply(r?.ok===true),()=>reply(false));
        return true;
    });
    async function request(op) {
        if (!ticket || pending || (op==='open' ? phase!==0 : phase!==1)) throw new Error('Out of order');
        pending = true;
        try {
            const reply = await rt.sendMessage({what:'aer:worker',ticket,op});
            if (reply?.ok !== true) throw new Error('Document unavailable');
            phase++;
        } finally { pending = false; }
    }
    const api = Object.freeze({
        async createDocument(details) {
            const {url,reasons,justification} = details ?? {};
            if (url !== '/js/offscreen/compile-filters.html' || !Array.isArray(reasons) ||
                reasons.length !== 1 || reasons[0] !== 'WORKERS' ||
                typeof justification !== 'string' || !justification.trim() || justification.length > 256)
                throw new Error('Unapproved task');
            await request('open');
        },
        async closeDocument() { await request('close'); }
    });
    Object.defineProperty(chrome, 'offscreen', {value:api});
    """

    /// Browser-owned static page, not a content script or native host.
    /// Authenticate the solitary worker before any other document exists.
    /// WebKit reports the origin (not the worker path) for a service worker.
    /// Bind its WebKit-assigned document ID, runtime ID, origin AND one-run
    /// challenge. Neither the page nor the worker can request arbitrary native
    /// calls, paths or parameters: there is exactly one open/close sequence.
    static let relay = """
    const rt = browser.runtime, origin = location.origin;
    if (location.href !== rt.getURL('aer-host.html')) return false;
    let docID = null, phase = 0, pending = null, count = 0, compiled = false;
    const steps = ['getResourceTypes','getUserList','getEnabledImportedLists','result'];
    const seen = new Set();
    rt.onMessage.addListener((m,s,reply)=>{
        if (s.tab || s.id !== rt.id || s.origin !== origin) return false;
        if (s.url === rt.getURL('js/offscreen/compile-filters.html') && s.documentId !== docID) {
            if (typeof m.what === 'string' && m.what.startsWith('compileFilters:')) {
                const op = m.what.slice('compileFilters:'.length);
                if (steps.includes(op)) seen.add(op);
            }
            return false;
        }
        if (m?.what !== 'aer:worker' || ++count>3 || s.url !== origin ||
            typeof s.documentId !== 'string' || !s.documentId.length || s.documentId.length>64 ||
            m.ticket !== ticket || pending || Object.keys(m).length!==3) return false;
        if (phase===0 && m.op==='ready') {
            docID = s.documentId; phase=1; reply({ok:true}); return false;
        }
        if (docID !== s.documentId || phase>2 || m.op !== (phase===1?'open':'close')) return false;
        pending = reply;
        return true;
    });
    const ok = await rt.sendMessage({what:'aer:init',ticket});
    if (!ok || phase!==1) return false;
    Object.defineProperty(window,'aerStep',{value:()=>pending ? phase : (compiled ? 4 : 0)});
    Object.defineProperty(window,'aerAck',{value:()=>{
        if (!pending) return false;
        const answer = pending; pending = null; phase++;
        answer({ok:true});
        return true;
    }});
    Object.defineProperty(window,'aerComplete',{value:()=>phase===3 && compiled && seen.size===4 && count===3});
    // This is the extension's own settings protocol, not a direct offscreen call.
    rt.sendMessage({what:'setSandboxFilters',text:filter})
      .then(()=>{compiled=true},()=>{compiled=false});
    return true;
    """
}
