import AppKit
import Network
import WebKit

/// Unmodified store package; no upstream traffic, extension JS or user pages.
/// The local server serves one synthetic pixel and records the request label.
@main enum StoreDomainFilterTests {
    @MainActor static func main() async {
        do {
            setbuf(stdout,nil)
            guard #available(macOS 15.4, *) else { return }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let id = CommandLine.arguments[4]
            let assetMode = id != "ddkjiahejlhfcafbddmgiahcphecmpfh"
            let domain = assetMode ? "ads.samsung.com" : "ads.twitter.com"
            let basic: [String:Any] = ["id":1,"action":["type":"block"],"condition":["requestDomains":["ads.example.org"]]]
            let list = { (rules:[[String:Any]]) in try StoreDomainFilters.pureList(JSONSerialization.data(withJSONObject:rules)) }
            try require(try list([basic]) == ["ads.example.org"])
            for type in ["allow","allowAllRequests","redirect","modifyHeaders","upgradeScheme"] {
                var foreign = basic
                foreign["id"] = 2
                foreign["action"] = ["type":type]
                try require(try list([basic,foreign]) == nil, "Mixed rules must not be stripped of exceptions")
            }
            for host in ["*.example.org","bad.host/","example","127.0.0.1","chromewebstore.google.com","local.test","ads.*"] {
                var invalid = basic
                invalid["condition"] = ["requestDomains":[host]]
                try require(try list([invalid]) == nil, "Unsafe domain accepted")
            }
            var scoped = basic
            scoped["condition"] = ["requestDomains":["ads.example.org"],"resourceTypes":["image"]]
            try require(try list([scoped]) == nil, "A scoped rule cannot become unconditional")
            print("PASS: untrusted actions, unsafe domains, extra conditions and mixed lists rejected")
            if assetMode {
                var plan = StoreDomainFilters.AssetPlan()
                let always: [String:Any] = ["id":1,"action":["type":"block"],"condition":["urlFilter":"||ads.example.org^"]]
                try plan.addRule(always)
                try plan.addRule(["id":2,"action":["type":"block"],"condition":["urlFilter":"||other.example.org^","resourceTypes":["script"]]])
                try plan.addRule(["id":3,"action":["type":"block"],"condition":["urlFilter":"||example.org^"]])
                try plan.addRule(["id":4,"action":["type":"allow"],"condition":["urlFilter":"||ads.example.org/pixel"]])
                try require(plan.hosts == ["ads.example.org"] && plan.resources.contains("ads.example.org"))
                for action in ["allow","allowAllRequests","redirect","modifyHeaders","unexpected"] {
                    do {
                        try plan.addRule(["id":5,"action":["type":action],"condition":["regexFilter":"unsupported"]])
                        throw TestFailure(description:"Ambiguous exception admitted")
                    } catch ExtensionLimit.filtering {}
                }
                print("PASS: conservative exception import, no scope widening and no ambiguous regex")
            }
            let fixture = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(id + ".crx")
            let bytes = try Data(contentsOf:fixture,options:.alwaysMapped)
            if assetMode {
                do {
                    _ = try StorePackage.archive(bytes,id:id)
                    throw TestFailure(description:"Data-only capacity leaked to executable packages")
                } catch StoreFailure.signature {}
                do {
                    _ = try StorePackage.archive(bytes,id:String(repeating:"a",count:32),dataOnly:true)
                    throw TestFailure(description:"Wrong ID admitted for data import")
                } catch StoreFailure.signature {}
                try require(StorePackage.transferLimit == 88*1024*1024 && StorePackage.maxSize == 64*1024*1024)
                print("PASS: large signed data not accepted as executable or under another package ID")
            }
            let received = URL(fileURLWithPath:CommandLine.arguments[3])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-rules-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let port = NWEndpoint.Port(rawValue: UInt16(CommandLine.arguments[2])!)!
            let store = WKWebsiteDataStore.nonPersistent()
            var route = ProxyConfiguration(httpCONNECTProxy: .hostPort(host:"127.0.0.1", port:port))
            route.allowFailover = false
            store.proxyConfigurations = [route]
            let library = ExtensionLibrary(root:root,dataStore:store)
            defer { library.shutdown() }
            await library.restore()
            @MainActor func page(_ host:ExtensionLibrary?, _ origin:String = "site.aer-test.invalid") async throws -> WKWebView {
                let cfg = WKWebViewConfiguration()
                cfg.websiteDataStore = host == nil ? .nonPersistent() : store
                cfg.websiteDataStore.proxyConfigurations = [route]
                host?.configure(cfg)
                let view = WKWebView(frame:.init(x:0,y:0,width:600,height:360),configuration:cfg)
                let base = URL(string:"http://"+origin+"/")!
                view.loadHTMLString("<body>Fixture</body>", baseURL:base)
                for _ in 0..<60 {
                    try await Task.sleep(for:.milliseconds(50))
                    if !view.isLoading && view.url?.host == base.host { return view }
                }
                throw TestFailure(description:"Could not load the isolated HTTP fixture")
            }
            @MainActor func probe(_ view: WKWebView, _ label:String, _ shouldReach:Bool, _ target:String? = nil, child:Bool = false) async throws {
                let response = try await view.callAsyncJavaScript("""
                    let owner = document;
                    if (child) {
                        const frame = document.createElement("iframe");
                        frame.srcdoc = "<body></body>";
                        await new Promise(resolve => { frame.onload = resolve; document.body.appendChild(frame); });
                        owner = frame.contentDocument;
                    }
                    return await new Promise(resolve => {
                        const img = owner.createElement('img');
                        img.onload = () => resolve('hit');
                        img.onerror = () => resolve('error');
                        img.referrerPolicy = 'no-referrer';
                        img.src = path;
                        owner.body.appendChild(img);
                        setTimeout(()=>resolve('timeout'),4000);
                    })
                    """,arguments:["path":"http://"+(target ?? "probe." + domain)+"/ad.gif?"+label,"child":child],in:nil,contentWorld:.defaultClient)
                try await Task.sleep(for:.milliseconds(80))
                let count = try String(contentsOf:received,encoding:.utf8).split(separator:"\n").filter{ $0 == label }.count
                print(label, "server requests:",count,"WebKit:",response as? String ?? "nil")
                try require(response as? String == (shouldReach ? "hit" : "error") && count == (shouldReach ? 1 : 0),label)
            }
            let regular = try await page(library)
            try await probe(regular,"before",true)
            var offered = false
            let cancelled = try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
                offered = item.sites.isEmpty && item.permissions.isEmpty && !item.hasWorker && !item.hasPopup
                return false
            }
            try require(!cancelled && offered && library.items.isEmpty)
            try await probe(regular,"cancelled",true)
            let accepted = try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
                guard let lists = item.domainFilters, (assetMode || lists.names.contains("pgl")), lists.domains.contains(domain),
                      !item.hasCommands, !item.hasAction, !item.hasOptions else { return false }
                print("Review:",item.name,item.version,"data only",lists.names,lists.availableCount,lists.domains.count)
                return item.sites.isEmpty && item.permissions.isEmpty && !item.hasWorker && !item.hasPopup
            }
            try require(accepted && library.items.first?.enabled == true && library.controller.extensionContexts.isEmpty)
            try require(try Data(contentsOf:root.appendingPathComponent(id+".crx"),options:.alwaysMapped) == bytes)
            try await probe(regular,"enabled",false)
            try await probe(regular,"direct",false,domain)
            try await probe(regular,"suffix",true,domain+".invalid")
            if assetMode {
                // A real, active allowAllRequests rule from both signed fixtures.
                let exception = try await page(library,"jokerly.com/okidak/vastchecker.htm")
                try await probe(exception,"exception",true)
                try await probe(regular,"child",true,child:true)
            }
            try await probe(regular,"normal",true,"assets.aer-test.invalid")
            let ownSite = try await page(library,domain)
            try await probe(ownSite,"firstparty",true,"ads.twitter.com")
            let newTab = try await page(library)
            try await probe(newTab,"newtab",false)
            let isolated = try await page(nil)
            try require(isolated.configuration.webExtensionController == nil)
            try await probe(isolated,"private",true)
            try library.setEnabled(false,id:id)
            try await probe(regular,"disabled",true)
            try await probe(newTab,"otherdisabled",true)
            try library.setEnabled(true,id:id)
            try await probe(regular,"reenabled",false)
            library.shutdown()
            try await probe(regular,"shutdown",true)
            let ledger = root.appendingPathComponent("extensions.json")
            let saved = try Data(contentsOf:ledger)
            var invalid = try JSONSerialization.jsonObject(with:saved) as! [[String:Any]]
            invalid[0]["filterBinding"] = nil
            try JSONSerialization.data(withJSONObject:invalid).write(to:ledger,options:.atomic)
            let unapproved = ExtensionLibrary(root:root,dataStore:store)
            await unapproved.restore()
            try require(unapproved.items.isEmpty && unapproved.restoreFailures == 1 && unapproved.controller.extensionContexts.isEmpty)
            try await probe(try await page(unapproved),"missingconsent",true)
            unapproved.shutdown()
            try saved.write(to:ledger,options:.atomic)
            let reopened = ExtensionLibrary(root:root,dataStore:store)
            defer {reopened.shutdown()}
            let early = try await page(reopened)
            await reopened.restore()
            try require(reopened.restoreFailures == 0 && reopened.items.first?.enabled == true && reopened.controller.extensionContexts.isEmpty)
            try await probe(early,"restored",false)
            try reopened.remove(id:id)
            try await probe(early,"removed",true)
            print("PASS: signed filter data, native matcher, normal/private lifecycle")
        } catch {reportTestFailure(error)}
    }
}
