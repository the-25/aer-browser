import AppKit
import Network
import WebKit

/// Verified package only. HTTP image requests terminate at the local fixture,
/// including the EasyList host; nothing here visits an advertising network.
@main enum StoreBasicTests {
    @MainActor static func main() async {
        do {
            setbuf(stdout,nil)
            guard #available(macOS 27.2, *) else { return }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            try await run()
        } catch { reportTestFailure(error) }
    }

    @available(macOS 15.4, *)
    @MainActor static func run() async throws {
        let fm=FileManager.default
        let id=StoreImageRule.id
        let url=URL(string:"https://chromewebstore.google.com/detail/ublock-origin-lite/"+id)
        try require(StoreSite.extensionID(url)==id)
        guard let portNumber=UInt16(CommandLine.arguments[2]),let port=NWEndpoint.Port(rawValue:portNumber)
        else { throw TestFailure(description:"Invalid fixture port") }
        let received=CommandLine.arguments[3]
        let root=fm.temporaryDirectory.appendingPathComponent("aer-basic-"+UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let fixture=URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id+".crx")
        var route=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        route.allowFailover=false
        let data=WKWebsiteDataStore.nonPersistent()
        data.proxyConfigurations=[route]
        var library=ExtensionLibrary(root:root,dataStore:data)
        defer { library.shutdown() }
        await library.restore()
        @MainActor func page(_ library:ExtensionLibrary?) -> WKWebView {
            let cfg=WKWebViewConfiguration()
            cfg.websiteDataStore=library == nil ? .nonPersistent() : data
            cfg.websiteDataStore.proxyConfigurations=[route]
            library?.configure(cfg)
            return WKWebView(frame:.init(x:0,y:0,width:300,height:100),configuration:cfg)
        }
        @MainActor func probe(_ page:WKWebView,_ label:String,_ hit:Bool,
                              origin:String="site.aer-test.invalid",target:String="ads.sportradar.com") async throws {
            page.loadHTMLString("<body>Local</body>",baseURL:URL(string:"http://"+origin+"/"))
            for _ in 0..<50 {
                try await Task.sleep(for:.milliseconds(50))
                if !page.isLoading && page.url?.host==origin { break }
            }
            try require(!page.isLoading && page.url?.host==origin)
            let value=try await page.callAsyncJavaScript("""
                return await new Promise(resolve=>{
                    const img=new Image();
                    img.onload=()=>resolve('hit'); img.onerror=()=>resolve('error');
                    img.referrerPolicy='no-referrer'; img.src=path; document.body.append(img);
                    setTimeout(()=>resolve('timeout'),3000);
                })
                """,arguments:["path":"http://"+target+"/ad.gif?"+label],in:nil,contentWorld:.defaultClient)
            try await Task.sleep(for:.milliseconds(80))
            let count=try String(contentsOfFile:received,encoding:.utf8).split(separator:"\n").filter { $0==label }.count
            print(label,"server requests:",count)
            try require(count == (hit ? 1 : 0) && value as? String == (hit ? "hit" : "error"),label)
        }
        let web=page(library)
        let bytes: Data
        if ProcessInfo.processInfo.environment["AER_VERIFY_STORE_DOWNLOAD"]=="1" {
            bytes=try await StoreTransfer.download(id:id)
            print("Real official package:",bytes.count)
        } else { bytes=try Data(contentsOf:fixture) }
        let isCurrent={StoreSite.extensionID(url)==id}
        try await probe(web,"before",true)
        var prompted=false
        try require(!(try await library.install(id:id,fetch:{_ in bytes},offerBasic:true,isCurrent:isCurrent) { item in
            prompted=item.hasPopup && item.hasWorker && item.domainFilters==nil &&
                item.permissions.contains("declarativeNetRequest") && item.sites.isEmpty
            return false
        }))
        try require(prompted,"Expected a consent for signed Basic with its popup, not a data-only import")
        try require(library.controller.extensionContexts.isEmpty && library.items.isEmpty)
        try await probe(web,"decline",true)
        try require(try await library.install(id:id,fetch:{_ in bytes},offerBasic:true,isCurrent:isCurrent) {
            $0.basicFiltering && $0.hasPopup && !$0.onDemand && $0.domainFilters==nil && $0.sites.isEmpty
        })
        try require(try Data(contentsOf:root.appendingPathComponent(id+".crx"))==bytes)
        @MainActor func checkedContext() throws -> WKWebExtensionContext {
            guard let ctx=library.controller.extensionContexts.first else { throw TestFailure(description:"no context") }
            try require(ctx.isLoaded && !ctx.hasAccessToPrivateData && !ctx.hasAccessToAllHosts && !ctx.hasAccessToAllURLs)
            try require(ctx.currentPermissionMatchPatterns.isEmpty && ctx.currentPermissions ==
                        [.storage,.alarms,.activeTab,.declarativeNetRequest,.scripting])
            try require(ctx.errors.isEmpty,ctx.errors.description)
            return ctx
        }
        let ctx=try checkedContext()
        let window=NSWindow(contentRect:NSRect(x:-18000,y:-18000,width:650,height:600),
                            styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        window.contentView=web
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let anchor=NSView(frame:NSRect(x:480,y:540,width:30,height:30))
        web.addSubview(anchor)
        let origin="https://example.org/"
        web.loadHTMLString("<body>Offline page</body>",baseURL:URL(string:origin+"demo?query=local#fragment"))
        for _ in 0..<70 {
            try await Task.sleep(for:.milliseconds(60))
            if !web.isLoading && web.url?.host=="example.org" { break }
        }
        try require(web.url?.host=="example.org" && !web.isLoading && window.isVisible)
        library.updateActiveWebView(web)
        try require(ctx.openTabs.isEmpty)
        print("Testing original popup")
        try library.showAction(id:id,from:anchor,activePage:web)
        guard let tab=ctx.openTabs.first?.base as? any WKWebExtensionTab,
              let popup=ctx.action(for:tab)?.popupWebView else {throw TestFailure(description:"no popup")}
        try require(tab.webView?(for:ctx)==nil && tab.url?(for:ctx)?.absoluteString==origin)
        var ready=false
        for n in 0..<120 {
            try await Task.sleep(for:.milliseconds(500))
            if popup.url != ctx.baseURL.appendingPathComponent("popup.html") { continue }
            let observed=try await popup.evaluateJavaScript("""
                [document.querySelector('.filteringModeSlider')?.dataset.level || '',
                 document.querySelector('#hostname')?.textContent?.trim() || '',
                 document.querySelector('#filteringModeText')?.textContent?.trim() || '']
                """) as? [String] ?? []
            if n % 12 == 0 {print("Popup:",observed)}
            if observed.count==3 && observed[0]=="1" && observed[1]=="example.org" && !observed[2].isEmpty {
                ready=true
                print("Actual signed popup:",observed)
                break
            }
        }
        try require(ready,"The extension must show Basic for the selected site")
        try require(try await popup.callAsyncJavaScript("""
            const enabled=await browser.declarativeNetRequest.getEnabledRulesets();
            const tabs=await browser.tabs.query({active:true,currentWindow:true});
            const grants=await browser.permissions.getAll();
            return tabs.length===1 && tabs[0].url===origin && !grants.origins.length &&
                ['easylist','easyprivacy','ublock-filters'].every(x=>enabled.includes(x));
            """,arguments:["origin":origin],in:nil,contentWorld:.page) as? Bool == true)
        try require(!ctx.hasAccess(to:URL(string:origin)!) && ctx.currentPermissionMatchPatterns.isEmpty)
        library.updateActiveWebView(nil)
        try require(ctx.openTabs.isEmpty)
        try await probe(web,"enabled",false)
        try await probe(web,"control",true,target:"assets.aer-fixture.invalid")
        let isolated=page(nil)
        try require(isolated.configuration.webExtensionController == nil)
        try await probe(isolated,"private",true)
        try library.setEnabled(false,id:id)
        try require(!ctx.isLoaded)
        try await probe(web,"disabled",true)
        try library.setEnabled(true,id:id)
        _=try checkedContext()
        try await Task.sleep(for:.seconds(7))
        try await probe(web,"reenabled",false)
        library.shutdown()
        library=ExtensionLibrary(root:root,dataStore:data)
        await library.restore()
        try require(library.restoreFailures==0 && library.items.first?.basicFiltering==true)
        _=try checkedContext()
        let again=page(library)
        try await Task.sleep(for:.seconds(7))
        try await probe(again,"restored",false)
        try library.remove(id:id)
        try require(library.controller.extensionContexts.isEmpty && library.items.isEmpty)
        try await probe(again,"removed",true)
        try require(try await library.install(id:id,fetch:{_ in bytes},offerBasic:true,isCurrent:isCurrent,listsOnly:{true}){
            $0.basicFiltering || ($0.domainFilters != nil && $0.permissions.isEmpty)
        })
        try require(library.controller.extensionContexts.isEmpty && library.items.first?.domainFilters != nil)
        library.shutdown()
        library=ExtensionLibrary(root:root,dataStore:data)
        await library.restore()
        try require(library.restoreFailures==0 && library.controller.extensionContexts.isEmpty &&
                    library.items.first?.domainFilters != nil && library.items.first?.basicFiltering==false)
        print("PASS: consent, original Basic popup and packaged EasyList, private, toggle, restore, remove, data-only")
    }
}
