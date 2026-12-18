import AppKit
import Network
import WebKit

/// The two consents are distinct: the first connects PGL as inert data,
/// the second permits exactly one audited offline compile. Only test pages
/// supplied by StoreDomainFilterProxy are ever opened.
@main enum StoreImageCompilerTests {
    @MainActor static func main() async {
        do {
            setbuf(stdout,nil)
            guard #available(macOS 15.4, *) else { return }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            try await run()
        } catch { reportTestFailure(error) }
    }

    @available(macOS 15.4, *)
    @MainActor static func run() async throws {
        let fm=FileManager.default
        let id=StoreImageRule.id
        let host="banners.example.org"
        try require(StoreImageRule.normalize("  BANNERS.Example.org ")==host)
        for bad in ["example.org","a.b..org","https://a.b.org","127.0.0.1","a.b.co/image",
                    "a.b.org^$script","*.b.org","x.chromewebstore.google.com","..\\a.b.org",
                    "a.b.org:443","a.b.local","a.b.com?query","foo.пример.рф","a.b.org\nx.org"] {
            try require(StoreImageRule.normalize(bad)==nil,"Unexpected acceptance: "+bad)
        }
        let rule: [String:Any]=["condition":["domainType":"thirdParty","requestDomains":[host],
                                            "resourceTypes":["image"]],"action":["type":"block"],"priority":10]
        let valid=try JSONSerialization.data(withJSONObject:[rule])
        try require(try StoreImageRule.accept(valid,host:host).domain==host)
        for changed in [["action":["type":"redirect"]],["action":["type":"allow"]],
                        ["condition":["requestDomains":[host],"resourceTypes":["image"]]],
                        ["condition":["requestDomains":[host],"resourceTypes":["script"],"domainType":"thirdParty"]],
                        ["condition":["requestDomains":["other.example.org"],"resourceTypes":["image"],"domainType":"thirdParty"]],
                        ["extra":1]] as [[String:Any]] {
            let data=try JSONSerialization.data(withJSONObject:[rule.merging(changed){_,new in new}])
            try require((try? StoreImageRule.accept(data,host:host)) == nil)
        }
        try require((try? StoreImageRule.accept(JSONSerialization.data(withJSONObject:[rule,rule]),host:host)) == nil)
        print("PASS: canonical domains and exact block/image/third-party output only")
        let url=URL(string:"https://chromewebstore.google.com/detail/ublock-origin-lite/"+id)
        try require(StoreSite.extensionID(url)==id)
        guard let portNumber=UInt16(CommandLine.arguments[2]),let port=NWEndpoint.Port(rawValue:portNumber)
        else { throw TestFailure(description:"Invalid fixture port") }
        let received=CommandLine.arguments[3]
        let root=fm.temporaryDirectory.appendingPathComponent("aer-image-rule-"+UUID().uuidString)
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
                              origin:String="site.aer-test.invalid",target:String="banners.example.org") async throws {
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
        try require(try await library.install(id:id,fetch:{_ in bytes},isCurrent:{StoreSite.extensionID(url)==id}) { item in
            item.canCompileImage && item.domainFilters != nil && item.permissions.isEmpty && item.sites.isEmpty
        })
        try require(library.controller.extensionContexts.isEmpty && library.items.first?.blockedImageDomain==nil)
        try await probe(web,"listsOnly",true)
        try require(!(try await library.compileImageRule(id:id,domain:host,confirm:{_ in false})))
        try require(library.compilingImageFor==nil)
        try await probe(web,"declined",true)
        let cancelled=Task { @MainActor in
            try await library.compileImageRule(id:id,domain:host,confirm:{_ in true})
        }
        for _ in 0..<25 {
            try await Task.sleep(for:.milliseconds(40))
            if library.compilingImageFor==id {break}
        }
        try require(library.compilingImageFor==id)
        try library.setEnabled(false,id:id)
        try require(!(try await cancelled.value))
        try require(library.compilingImageFor==nil)
        try library.setEnabled(true,id:id)
        try await probe(web,"cancelled",true)
        print("Starting consented package compiler")
        try require(try await library.compileImageRule(id:id,domain:host,confirm:{$0==host}))
        try require(library.items.first?.blockedImageDomain==host && library.controller.extensionContexts.isEmpty)
        try await probe(web,"existing",false)
        try await probe(web,"listsTogether",false,target:"probe.ads.twitter.com")
        try await probe(page(library),"newtab",false,target:"sub.banners.example.org")
        try await probe(web,"control",true,target:"near.banners.example.org.invalid")
        try await probe(web,"firstParty",true,origin:host)
        try await probe(page(nil),"private",true)
        try library.setEnabled(false,id:id)
        try await probe(web,"off",true)
        try library.setEnabled(true,id:id)
        try await probe(web,"on",false)
        try await probe(web,"listReenabled",false,target:"probe.ads.twitter.com")
        library.shutdown()
        library=ExtensionLibrary(root:root,dataStore:data)
        await library.restore()
        let after=page(library)
        try require(library.compilingImageFor==nil && library.items.first?.blockedImageDomain==host)
        try await probe(after,"restored",false)
        let approved=try Data(contentsOf:root.appendingPathComponent("extensions.json"))
        try library.clearImageRule(id:id)
        try require(library.items.first?.domainFilters != nil && library.items.first?.blockedImageDomain==nil)
        try await probe(after,"ruleRemoved",true)
        try await probe(after,"listSurvives",false,target:"probe.ads.twitter.com")
        library.shutdown()
        try approved.write(to:root.appendingPathComponent("extensions.json"),options:.atomic)
        library=ExtensionLibrary(root:root,dataStore:data)
        await library.restore()
        let removed=page(library)
        try await probe(removed,"approved",false)
        try library.remove(id:id)
        try await probe(removed,"uninstalled",true)
        try require(library.items.isEmpty && !fm.fileExists(atPath:root.appendingPathComponent(id+".crx").path))
        print("PASS: signed store path, independent consent, isolated compiler, normal tabs, explicit removal, no profile code")
    }
}
