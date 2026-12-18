import AppKit
import CryptoKit
import Network
import WebKit

/// Development-only isolated documents. Never a grant for installed packages.
/// The optional signed-worker adapter is compiled only under its explicit flag.
@available(macOS 15.4, *)
@MainActor final class LocalDocuments: NSObject, WKNavigationDelegate, WKUIDelegate, WKWebExtensionControllerDelegate {
    enum Refusal: Error { case blocked }
    let root: URL
    let controller: WKWebExtensionController
    let context: WKWebExtensionContext
    let store: WKWebsiteDataStore
    let blocker: ContentBlocker
    private(set) var task: WKWebView?
    private var sender: WKWebView?
    private var allowed = [ObjectIdentifier:URL]()

    private let worker: Bool
    init(root:URL, port:NWEndpoint.Port, permissions:Set<WKWebExtension.Permission>,
         probe:Bool, worker:Bool=false) async throws {
        self.root = root
        self.worker = worker
        var permitted: Set<WKWebExtension.Permission> = [.storage,.alarms]
        #if AER_OFFSCREEN_WORKER
        if worker { permitted = StoreOffscreenWorker.privileges }
        #else
        guard !worker else { throw Refusal.blocked }
        #endif
        let source = try await WKWebExtension(resourceBaseURL:root)
        guard let requested = source.manifest["permissions"] as? [String], requested.contains("offscreen"),
              permissions.isSubset(of:permitted) else { throw Refusal.blocked }
        let config = WKWebExtensionController.Configuration.nonPersistent()
        let data = WKWebsiteDataStore.nonPersistent()
        self.store = data
        var sink = ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        sink.allowFailover = false
        data.proxyConfigurations = [sink]
        let template = WKWebViewConfiguration()
        template.websiteDataStore = data
        template.preferences.javaScriptCanOpenWindowsAutomatically = false
        let filter = ContentBlocker.temporary {
            #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^webkit-extension://"},"action":{"type":"ignore-previous-rules"}}]"#
        }
        blocker = filter
        template.userContentController.add(try await filter.prepare())
        if probe {
            template.userContentController.addUserScript(WKUserScript(source:"globalThis.onlyProbe=true",injectionTime:.atDocumentStart,forMainFrameOnly:true))
        }
        config.defaultWebsiteDataStore = data
        config.webViewConfiguration = template
        controller = WKWebExtensionController(configuration:config)
        context = WKWebExtensionContext(for:source)
        super.init()
        controller.delegate = self
        context.hasAccessToPrivateData = false
        for permission in source.requestedPermissions.union(source.optionalPermissions) {
            context.setPermissionStatus(permissions.contains(permission) ? .grantedExplicitly : .deniedExplicitly,for:permission)
        }
        for pattern in source.allRequestedMatchPatterns { context.setPermissionStatus(.deniedExplicitly,for:pattern) }
        try controller.load(context)
        guard context.currentPermissions == permissions && context.currentPermissionMatchPatterns.isEmpty &&
                !context.hasAccessToPrivateData && !context.hasAccessToAllHosts && !context.hasAccessToAllURLs else {
            disable()
            throw Refusal.blocked
        }
        do { try await context.loadBackgroundContent() }
        catch { disable(); throw error }
    }

    func open(_ path:String, reason:String? = nil) async throws -> WKWebView {
        #if AER_OFFSCREEN_WORKER
        if worker {
            guard (reason == nil && path == "aer-host.html") ||
                  (reason == "WORKERS" && path == StoreOffscreenWorker.path)
            else { throw Refusal.blocked }
        }
        #endif
        guard context.isLoaded, context.baseURL.scheme == "webkit-extension",
              reason.map({ ["DOM_PARSER","WORKERS"].contains($0) && task == nil }) ?? (sender == nil),
              path.hasSuffix(".html"), path.utf8.count < 256, !path.contains("%"), !path.contains("?"), !path.contains("#"),
              let parts = try? StoreArchive.components(path),
              let cfg = context.webViewConfiguration, cfg.webExtensionController === controller,
              cfg.websiteDataStore === store, !store.isPersistent else { throw Refusal.blocked }
        let file = parts.reduce(root) { $0.appendingPathComponent($1) }
        guard file.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              let info=try? file.resourceValues(forKeys:[.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey]),
              info.isSymbolicLink == false, info.isRegularFile == true, let bytes=info.fileSize, (1...1_048_576).contains(bytes)
        else { throw Refusal.blocked }
        let url = context.baseURL.appendingPathComponent(path)
        let page = WKWebView(frame:.init(x:0,y:0,width:200,height:200),configuration:cfg)
        if reason == nil { sender = page } else { task = page }
        allowed[ObjectIdentifier(page)] = url
        page.uiDelegate = self
        page.navigationDelegate = self
        page.load(URLRequest(url:url))
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(100))
            guard context.isLoaded, allowed[ObjectIdentifier(page)] == url else {throw Refusal.blocked}
            if page.window == nil && !page.isLoading && page.url == url { return page }
        }
        disable()
        throw Refusal.blocked
    }

    func closeTask() {
        guard let task else { return }
        allowed[ObjectIdentifier(task)] = nil
        task.stopLoading()
        self.task = nil
    }

    func disable() {
        closeTask()
        sender?.stopLoading()
        sender = nil
        allowed.removeAll()
        if context.isLoaded { try? controller.unload(context) }
    }

    func webView(_ webView:WKWebView, decidePolicyFor request:WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let target = allowed[ObjectIdentifier(webView)], context.isLoaded, request.request.httpMethod == "GET",
              request.targetFrame?.isMainFrame == true, !request.shouldPerformDownload, request.request.url == target
        else { return .cancel }
        return .allow
    }

    func webView(_ webView:WKWebView, decidePolicyFor response:WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard let target = allowed[ObjectIdentifier(webView)], response.response.url == target,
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
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView) { disable() }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.Permission>, Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls:Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<URL>,Date?) { ([],nil) }
    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns patterns:Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async -> (Set<WKWebExtension.MatchPattern>,Date?) { ([],nil) }
}

@main enum StoreOffscreenTests {
    @MainActor static func main() async {
        do {
            setbuf(stdout,nil)
            guard #available(macOS 15.4,*) else { return }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            #if AER_OFFSCREEN_WORKER
            guard CommandLine.arguments.count==5,
                  CommandLine.arguments[4]==StoreOffscreenWorker.id,
                  let number=UInt16(CommandLine.arguments[2]), let port=NWEndpoint.Port(rawValue:number)
            else { throw LocalDocuments.Refusal.blocked }
            try await StoreOffscreenWorker.run(port:port,received:CommandLine.arguments[3])
            #else
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
            let pipe = try NWListener(using:params)
            pipe.newConnectionHandler = { $0.cancel() }
            pipe.start(queue:.main)
            defer { pipe.cancel() }
            for _ in 0..<25 {
                if pipe.port != nil { break }
                try await Task.sleep(for:.milliseconds(60))
            }
            guard let port = pipe.port else { throw TestFailure(description:"Missing loopback-only sink") }
            try await checkWorker(port)
            try await checkCompiler(port)
            #endif
        } catch { reportTestFailure(error) }
    }

    @available(macOS 15.4, *)
    @MainActor static func checkWorker(_ port:NWEndpoint.Port) async throws {
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent("aer-hidden-api-"+UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:folder) }
        let files = [
            "manifest.json": #"{"name":"aer. local API probe","version":"1.0","manifest_version":3,"permissions":["offscreen"],"background":{"service_worker":"worker.js"},"action":{"default_popup":"caller.html"}}"#,
            "caller.html":"<title>Caller</title><p>ok</p>",
            "task.html":"<title>Task</title><script src='task.js'></script>",
            "worker.js": """
            browser.runtime.onMessage.addListener((m,s,reply)=>{
              if(m.target==='worker'){
                reply({marker:globalThis.onlyProbe??false,method:typeof chrome.offscreen?.createDocument,
                  contexts:typeof chrome.runtime.getContexts, native:typeof chrome.runtime.sendNativeMessage, dom:typeof document,
                  handler:typeof globalThis.webkit?.messageHandlers?.aerTest});
              }
              return false;
            });
            """,
            "task.js": """
            browser.runtime.onMessage.addListener((m,s,reply)=>{
              if(m.target==='task'){
                const doc = new DOMParser().parseFromString(m.input, 'text/html');
                reply({value:doc.body.textContent, noOpener:!window.opener, hasDOM:typeof document});
              }
              return false;
            });
            """
        ]
        // A fixture-only signature, not a CRX and never a store trust anchor.
        let key=P256.Signing.PrivateKey()
        for (name,value) in files {
            let path=folder.appendingPathComponent(name)
            let signature=try key.signature(for:Data(value.utf8))
            try Data(value.utf8).write(to:path)
            try require(key.publicKey.isValidSignature(signature,for:try Data(contentsOf:path)))
        }
        let session = try await LocalDocuments(root:folder,port:port,permissions:[],probe:true)
        defer { session.disable() }
        let sender = try await session.open("caller.html")
        let marker = try await sender.evaluateJavaScript("globalThis.onlyProbe === true")
        try require(marker as? Bool == true)
        @MainActor func query(_ target:String) async throws -> String {
            let response = try await sender.callAsyncJavaScript("""
                const result=await Promise.race([
                    browser.runtime.sendMessage({target,input:'<b>hello</b>'}),
                    new Promise(resolve=>setTimeout(()=>resolve('timeout'),2200))
                ]);
                return JSON.stringify(result)??'none'
                """,arguments:["target":target],in:nil,contentWorld:.page)
            return response as? String ?? "none"
        }
        print("Worker public API probe:",try await query("worker"))
        @MainActor func denied(_ path:String, _ reason:String) async throws {
            do {
                _ = try await session.open(path,reason:reason)
                throw TestFailure(description:"Unexpected offscreen acceptance")
            } catch LocalDocuments.Refusal.blocked {}
        }
        for reason in ["AUDIO_PLAYBACK","USER_MEDIA","DISPLAY_MEDIA","CLIPBOARD","IFRAME_SCRIPTING","INVALID"] {
            try await denied("task.html",reason)
        }
        for path in ["../task.html","/task.html","unknown.html","https://example.org/task.html","worker.js"] {
            try await denied(path,"DOM_PARSER")
        }
        _ = try await session.open("task.html",reason:"DOM_PARSER")
        try await denied("task.html","DOM_PARSER")
        let result = try await query("task")
        try require(result.contains(#""value":"hello""#) && result.contains(#""noOpener":true"#))
        weak var previous = session.task
        session.closeTask()
        try await Task.sleep(for:.milliseconds(250))
        try require(previous == nil)
        try require(try await query("task") == "none")
        _ = try await session.open("task.html",reason:"DOM_PARSER")
        session.disable()
        try require(!session.context.isLoaded && session.task == nil)
        try await denied("task.html","DOM_PARSER")
        print("PASS: no window, one document, native message DOM parse, permission and path limits, close, disable")
    }

    @available(macOS 15.4, *)
    @MainActor static func checkCompiler(_ port:NWEndpoint.Port) async throws {
        let id = "ddkjiahejlhfcafbddmgiahcphecmpfh"
        let file = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id + ".crx")
        let bytes = try Data(contentsOf:file,options:.alwaysMapped)
        let expected = "d475be0990b1969cc5452d2621fe1261bd4d4bdf4ab2cb87b83afb5f62a9ecb8"
        try require(SHA256.hash(data:bytes).map{ String(format:"%02x",$0) }.joined()==expected, "Use the reviewed, original 2026.1210.1510 fixture")
        let folder = try StoreArchive.unpack(StorePackage.archive(bytes,id:id))
        defer { try? FileManager.default.removeItem(at:folder) }
        let session = try await LocalDocuments(root:folder,port:port,permissions:[.storage,.alarms],probe:false)
        defer { session.disable() }
        let sender = try await session.open("web_accessible_resources/noop.html")
        let path = "js/offscreen/compile-filters.html"
        // Test-only responder on a blank bundled page. The original worker
        // cannot create this page by itself in current WebKit. It neither
        // registers this handler nor receives a real chrome.offscreen grant.
        let ready = try await sender.callAsyncJavaScript("""
            const origin = browser.runtime.getURL(path);
            window.steps=[];
            browser.runtime.onMessage.addListener((m,s,reply)=>{
                if(s.url!==origin || s.id!==browser.runtime.id || !m.what?.startsWith('compileFilters:')) return false;
                steps.push(m.what);
                switch(m.what){
                    case 'compileFilters:getResourceTypes':
                        reply(['image','script','stylesheet','font','main_frame','sub_frame','xmlhttprequest','media','other']); break;
                    case 'compileFilters:getUserList': reply('||ads.aer-fixture.invalid^$image'); break;
                    case 'compileFilters:getEnabledImportedLists': reply([]); break;
                    case 'compileFilters:result':
                        const rules=m.sandbox?.dnrRules;
                        window.proven = Array.isArray(rules) && rules.length===1 && rules[0]?.action?.type==='block'
                            && rules[0]?.condition?.requestDomains?.join()==='ads.aer-fixture.invalid'
                            && rules[0]?.condition?.resourceTypes?.join()==='image';
                }
                return false;
            });
            return true;
            """,arguments:["path":path],in:nil,contentWorld:.page)
        try require(ready as? Bool == true)
        _ = try await session.open(path,reason:"WORKERS")
        weak var live = session.task
        var proved = false
        for _ in 0..<50 {
            try await Task.sleep(for:.milliseconds(100))
            if (try await sender.evaluateJavaScript("window.proven===true && steps.length===4")) as? Bool == true {
                proved=true; break
            }
        }
        try require(proved,"No image-only DNR rule returned from the signed compiler")
        print("PASS: real signed uBO Lite compiler returned one image-only block rule via runtime.sendMessage")
        session.disable()
        try await Task.sleep(for:.milliseconds(300))
        try require(live==nil && !session.context.isLoaded && session.controller.extensionContexts.isEmpty)
        print("PASS: disabled context unloaded, hidden document deallocated")
    }
}
