import AppKit
import WebKit

@main enum StoreWebRequestScopeTests {
    @MainActor static func main() async {
        do {
            setbuf(stdout,nil)
            guard #available(macOS 15.4, *) else {return}
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-observer-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:root) }
            try #"{"manifest_version":3,"name":"Scope probe","description":"Disposable site scope check","version":"1.0","action":{"default_popup":"panel.html"},"permissions":["webRequest","storage"],"host_permissions":["https://example.org/*"]}"#.write(to:root.appendingPathComponent("manifest.json"),atomically:true,encoding:.utf8)
            try "<html><body>Scope</body></html>".write(to:root.appendingPathComponent("panel.html"),atomically:true,encoding:.utf8)
            let store = WKWebsiteDataStore.nonPersistent()
            let library = ExtensionLibrary(root:root.appendingPathComponent("isolated"),dataStore:store)
            defer { library.shutdown() }
            let ext = try await WKWebExtension(resourceBaseURL:root)
            let ctx = WKWebExtensionContext(for:ext)
            ctx.uniqueIdentifier = UUID().uuidString.lowercased()
            ctx.hasAccessToPrivateData = false
            for p in ext.requestedPermissions {ctx.setPermissionStatus(.grantedExplicitly,for:p)}
            for p in ext.allRequestedMatchPatterns {ctx.setPermissionStatus(.grantedExplicitly,for:p)}
            try library.controller.load(ctx)
            defer { try? library.controller.unload(ctx) }
            try require(!ctx.hasAccessToPrivateData && !ctx.hasAccessToAllHosts && ctx.currentPermissions == [.webRequest,.storage])
            guard let popup = ctx.action(for:nil)?.popupWebView else { throw TestFailure(description:"No scoped test popup") }
            let win = NSWindow(contentRect:.init(x:-5200,y:-5200,width:500,height:300),styleMask:.borderless,backing:.buffered,defer:false)
            win.contentView=popup
            win.orderBack(nil)
            defer { win.orderOut(nil) }
            try await Task.sleep(for:.milliseconds(500))
            _ = try await popup.evaluateJavaScript("""
                window.entries=[];
                browser.webRequest.onBeforeRequest.addListener(info=>{
                    const url = new URL(info.url);
                    if(url.pathname==='/favicon.ico') window.entries.push([url.hostname,url.search,info.type,!!info.requestBody,!!info.requestHeaders]);
                },{urls:['<all_urls>']});true
                """)
            try require(ctx.hasAccess(to:URL(string:"https://example.org/")!) && !ctx.hasAccess(to:URL(string:"https://example.com/")!))
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore=store
            library.configure(cfg)
            let view = WKWebView(frame:.init(x:0,y:0,width:650,height:360),configuration:cfg)
            let plain = WKWebViewConfiguration()
            plain.websiteDataStore = .nonPersistent()
            let privateView = WKWebView(frame:view.frame,configuration:plain)
            try require(privateView.configuration.webExtensionController == nil)
            @MainActor func observe(_ label:String,_ page:WKWebView,_ origin:String,_ target:String) async throws {
                library.updateActiveWebView(nil)
                let site = URL(string:"https://"+origin+"/")!
                page.loadHTMLString("<body>Public example</body>",baseURL:site)
                for _ in 0..<20 {
                    try await Task.sleep(for:.milliseconds(100))
                    if page.url == site && !page.isLoading {break}
                }
                if page === view {library.updateActiveWebView(page)}
                _ = try await page.evaluateJavaScript("""
                    (()=>{const img=new Image();img.referrerPolicy='no-referrer';img.src='https://\(target)/favicon.ico?\(label)';document.body.appendChild(img);return true})()
                    """)
                try await Task.sleep(for:.milliseconds(700))
                let data = try await popup.evaluateJavaScript("JSON.stringify(window.entries)")
                guard let data = data as? String,
                      let entries = try JSONSerialization.jsonObject(with:Data(data.utf8)) as? [[Any]],
                      entries.count == 1, entries.first?.first as? String == "example.org",
                      entries.first?[1] as? String == "?own" else {
                    throw TestFailure(description:"Cross-origin, revoked or private request exposed, or missing own request: "+label)
                }
                print("PASS: WebKit webRequest boundary:",label)
            }
            try await observe("own",view,"example.org","example.org")
            try await observe("other",view,"example.org","example.com")
            try await observe("outside",view,"example.com","example.org")
            try await observe("private",privateView,"example.org","example.org")
            for p in ext.allRequestedMatchPatterns {ctx.setPermissionStatus(.deniedExplicitly,for:p)}
            try await observe("revoked",view,"example.org","example.org")
        } catch {reportTestFailure(error)}
    }
}
