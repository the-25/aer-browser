import AppKit
import CryptoKit
import Network
import WebKit

/// Experimental browser adapter. Only linked into --offscreen-worker-fixtures.
/// This is not a grant for installed packages or a change to the PGL importer.
/// Reviewed CRX3 → temporary derived manifest + host modules → original worker.
/// No nativeMessaging, website permission, arbitrary RPC, profile or upstream.
@available(macOS 15.4, *)
@MainActor enum StoreOffscreenWorker {
    static let id = "ddkjiahejlhfcafbddmgiahcphecmpfh"
    static let digest = "d475be0990b1969cc5452d2621fe1261bd4d4bdf4ab2cb87b83afb5f62a9ecb8"
    static let privileges: Set<WKWebExtension.Permission> = [.storage,.alarms,.declarativeNetRequest,.scripting]
    static let path = "js/offscreen/compile-filters.html"

    static func hash(_ bytes: Data) -> String {
        SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    }

    /// The derived tree is NOT store-signed. The untouched source CRX is.
    /// Copy only into a private temporary directory; recheck the derived
    /// manifest, adapter and every original vendor JS/resource after use.
    static func prepare(_ original: URL, _ derived: URL) throws -> [String:Data] {
        let fm = FileManager.default
        let manifest = original.appendingPathComponent("manifest.json")
        guard var m = try JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as? [String:Any],
              m["version"] as? String == "2026.1210.1510",
              m["manifest_version"] as? Int == 3,
              let permissions = m["permissions"] as? [String],
              permissions.contains("offscreen"), !permissions.contains("nativeMessaging"),
              m["background"] as? [String:String] == ["service_worker":"/js/background.js","type":"module"],
              m["content_security_policy"] == nil, m["externally_connectable"] == nil
        else { throw LocalDocuments.Refusal.blocked }
        try fm.copyItem(at:original,to:derived)
        m["background"] = ["type":"module","service_worker":"aer-entry.js"]
        m["content_security_policy"] = ["extension_pages":
            "default-src 'none'; script-src 'self'; worker-src 'self'; object-src 'none'; connect-src 'self'; " +
            "img-src 'self'; frame-src 'none'; media-src 'none'; base-uri 'none'; form-action 'none'"]
        let generated = [
            "aer-host.html":Data("<title>Isolated host</title>".utf8),
            "aer-off.js":Data(adapter.utf8),
            "aer-entry.js":Data("import './aer-off.js';import './js/background.js';".utf8),
            "manifest.json":try JSONSerialization.data(withJSONObject:m,options:[.sortedKeys])
        ]
        for (name,bytes) in generated {
            try bytes.write(to:derived.appendingPathComponent(name),
                            options:name=="manifest.json" ? .atomic : .withoutOverwriting)
        }
        try verify(original,derived,generated)
        return generated
    }

    static func verify(_ original: URL, _ derived: URL, _ generated: [String:Data]) throws {
        let fm = FileManager.default
        let paths = try Set(fm.subpathsOfDirectory(atPath:original.path))
        try require(try Set(fm.subpathsOfDirectory(atPath:derived.path)) == paths.union(generated.keys))
        for path in paths.union(generated.keys) {
            let file = derived.appendingPathComponent(path)
            let info = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.isDirectoryKey])
            try require(info.isSymbolicLink == false)
            if info.isDirectory == true { continue }
            try require(info.isRegularFile == true)
            if let expected = generated[path] {
                try require(try Data(contentsOf:file) == expected)
            } else {
                try require(fm.contentsEqual(atPath:original.appendingPathComponent(path).path,andPath:file.path))
            }
        }
    }

    static func run(port: NWEndpoint.Port, received: String) async throws {
        let fm=FileManager.default
        let file=URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id+".crx")
        guard let n=try file.resourceValues(forKeys:[.fileSizeKey]).fileSize, n>0, n<=StorePackage.maxSize
        else { throw LocalDocuments.Refusal.blocked }
        let bytes=try Data(contentsOf:file)
        try require(hash(bytes)==digest,"Reviewed signed uBO Lite 2026.1210.1510 required")
        let original=try StoreArchive.unpack(StorePackage.archive(bytes,id:id))
        defer { try? fm.removeItem(at:original) }
        let derived=fm.temporaryDirectory.appendingPathComponent("aer-worker-"+UUID().uuidString)
        defer { try? fm.removeItem(at:derived) }
        let generated=try prepare(original,derived)
        let session=try await LocalDocuments(root:derived,port:port,permissions:privileges,probe:false,worker:true)
        defer { session.disable() }
        let sender=try await session.open("aer-host.html")
        try require(sender.window==nil && session.context.openTabs.isEmpty)
        for (testPath,reason) in [(path,"USER_MEDIA"),(path,"DOM_PARSER"),("dashboard.html","WORKERS"),
                                  ("js/background.js","WORKERS"),("../example.html","WORKERS")] {
            do {
                _ = try await session.open(testPath,reason:reason)
                throw TestFailure(description:"Unapproved task opened")
            } catch LocalDocuments.Refusal.blocked {}
        }
        try require(session.task==nil)
        print("PASS: confirmed both CRX3 proofs, pinned payload and original JS; no tabs, site or private grants")

        let ready=try await sender.callAsyncJavaScript(relay,arguments:["ticket":UUID().uuidString,"filter":"||ads.aer-fixture.invalid^$image"],in:nil,contentWorld:.page)
        try require(ready as? Bool == true,"Unable to bind the verified MV3 worker")
        print("PASS: isolated relay bound to MV3 worker, no native messaging")
        let config=WKWebViewConfiguration()
        config.websiteDataStore=session.store
        config.webExtensionController=session.controller
        let page=WKWebView(frame:.init(x:0,y:0,width:120,height:60),configuration:config)
        try require(page.window==nil && !page.configuration.websiteDataStore.isPersistent)
        let before=try await probe(page,received,"before")
        try require(before == 1)
        var opens=0, closes=0, complete=false
        weak var document: WKWebView?
        let deadline=ContinuousClock.now + .seconds(70)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for:.milliseconds(100))
            guard session.context.isLoaded, session.context.currentPermissions==privileges,
                  session.context.currentPermissionMatchPatterns.isEmpty, !session.context.hasAccessToPrivateData,
                  !session.context.hasAccessToAllURLs, !session.context.hasAccessToAllHosts,
                  session.context.openTabs.isEmpty, sender.url==session.context.baseURL.appendingPathComponent("aer-host.html")
            else { throw LocalDocuments.Refusal.blocked }
            let step=try await sender.evaluateJavaScript("aerStep()") as? Int
            switch step {
            case 0: continue
            case 1:
                try require(opens==0 && closes==0 && session.task==nil)
                document=try await session.open(path,reason:"WORKERS")
                opens+=1
                print("Worker requested creation of its signed compiler")
            case 2:
                try require(opens==1 && closes==0 && document != nil)
                session.closeTask()
                closes+=1
                print("Worker requested close")
            case 4: complete=true
            default: throw LocalDocuments.Refusal.blocked
            }
            if complete { break }
            try require(try await sender.evaluateJavaScript("aerAck()") as? Bool == true)
        }
        try require(complete && opens==1 && closes==1 && session.task==nil && document==nil,
                    "No complete create → response → close sequence")
        try require(try await sender.evaluateJavaScript("aerComplete()") as? Bool == true)
        try require(session.context.errors.isEmpty,"WebKit reported an error")
        let confirmed=try await sender.callAsyncJavaScript("""
            const key='sandboxFilters.dnrRules';
            const saved=(await browser.storage.local.get(key))[key];
            const matches=r=>r?.action?.type==='block' &&
                r.condition?.resourceTypes?.length===1 && r.condition.resourceTypes[0]==='image' &&
                r.condition?.requestDomains?.length===1 && r.condition.requestDomains[0]==='ads.aer-fixture.invalid';
            const actual=(await browser.declarativeNetRequest.getDynamicRules()).filter(matches);
            return saved?.length===1 && matches(saved[0]) && actual.length===1 && actual[0].id>0;
            """,arguments:[:],in:nil,contentWorld:.page)
        try require(confirmed as? Bool == true,"Stored compiler output and native dynamic rule differ")
        print("PASS: original worker completed all four compiler messages, closed and saved one native image rule")
        try require(try await probe(page,received,"during")==0,
                    "A saved rule is not enough: the test image must be blocked by native DNR")
        try require(try await probe(page,received,"control",control:true)==1)
        let privateConfig=WKWebViewConfiguration()
        privateConfig.websiteDataStore = .nonPersistent()
        privateConfig.websiteDataStore.proxyConfigurations = session.store.proxyConfigurations
        let separate=WKWebView(frame:.init(x:0,y:0,width:120,height:60),configuration:privateConfig)
        try require(separate.configuration.websiteDataStore !== session.store &&
                    !separate.configuration.websiteDataStore.isPersistent &&
                    separate.configuration.webExtensionController == nil)
        try require(try await probe(separate,received,"private")==1)
        session.disable()
        try require(!session.context.isLoaded && session.controller.extensionContexts.isEmpty)
        do {
            _ = try await session.open(path,reason:"WORKERS")
            throw TestFailure(description:"Task survived disable")
        } catch LocalDocuments.Refusal.blocked {}
        try require(try await probe(page,received,"disabled")==1)
        print("PASS: native DNR blocked only the test image; control, separate private store and disabled requests arrived")
        try verify(original,derived,generated)
        try require(hash(try Data(contentsOf:file))==digest)
        try fm.removeItem(at:derived)
        try require(!fm.fileExists(atPath:derived.path))
        print("PASS: context unloaded, derived copy removed, original package unchanged")
    }

    /// No alternate filtering layer. Only the real extension controller is
    /// connected to this nonpersistent test target; the local HTTP server
    /// can't forward, never resolves names, and serves only test pixels.
    static func probe(_ page:WKWebView,_ file:String,_ label:String,control:Bool=false) async throws -> Int {
        page.loadHTMLString("<body>Offline test</body>",baseURL:URL(string:"http://site.aer-test.invalid/"))
        for _ in 0..<50 {
            try await Task.sleep(for:.milliseconds(50))
            if !page.isLoading && page.url?.host=="site.aer-test.invalid" { break }
        }
        try require(!page.isLoading && page.url?.host=="site.aer-test.invalid")
        let host=control ? "assets.aer-fixture.invalid" : "ads.aer-fixture.invalid"
        let value=try await page.callAsyncJavaScript("""
            return await new Promise(resolve=>{
                const img=new Image();
                img.onload=()=>resolve('hit'); img.onerror=()=>resolve('error');
                img.referrerPolicy='no-referrer'; img.src=path; document.body.append(img);
                setTimeout(()=>resolve('timeout'),3000);
            })
            """,arguments:["path":"http://"+host+"/ad.gif?"+label],in:nil,contentWorld:.defaultClient)
        try await Task.sleep(for:.milliseconds(80))
        let count=try String(contentsOfFile:file,encoding:.utf8).split(separator:"\n").filter { $0==label }.count
        try require((count==1 && value as? String=="hit") || (count==0 && value as? String=="error"),label)
        print(label,"server requests:",count)
        return count
    }

    static let adapter = StoreWorkerScripts.adapter
    static let relay = StoreWorkerScripts.relay
}
