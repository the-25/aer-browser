import AppKit
import Network
import WebKit
import CryptoKit
import CoreImage

/// No real website, credential, mic/camera, clipboard or screenshot. The proxy accepts
/// and immediately closes loopback connections; no request is resolved or forwarded.
@main enum StoreUtilityTests {
    enum F:Error {case notReady,invalid,failed}
    @MainActor static func main() async {
        guard #available(macOS 15.4,*) else{return}
        _=NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        setbuf(stdout,nil)
        let base=URL(fileURLWithPath:CommandLine.arguments[1])
        let ids = [
            "jfiihjeimjpkpoaekpdpllpaeichkiod", // Page Marker
            "bjogjfinolnhfhkbipphpdlldadpnmhc", // SEO META in 1 CLICK
            "kfgepjmmgamniaefbjlbacahkjjnjoaa", // Gmail reverse conversation
            "afpbjjgbdimpioenaedcjgkaigggcdpp"  // QR Code Generator
        ]
        for id in ids {
            do { try await run(id,base);print("PASS",id) }
            catch { reportTestFailure(error) }
        }
    }

    // Hash pins protect the fixture runner. Product policy is capability based.
    @available(macOS 15.4,*)
    @MainActor static func run(_ id:String,_ base:URL)async throws{
        let pins=[
            "jfiihjeimjpkpoaekpdpllpaeichkiod":"79c20f76b150a71577f71a7ac3b46f475519fd77b821f1149f405cf2d40f6433",
            "bjogjfinolnhfhkbipphpdlldadpnmhc":"61f4a59ece7a8b9018eda4f026874cf1a83bef78452401132785ed6d6c5b3e8c",
            "kfgepjmmgamniaefbjlbacahkjjnjoaa":"05125227e7073196c2a6c5c119be0c66209a9ff41d2f2d9769065d449e4f92ec",
            "afpbjjgbdimpioenaedcjgkaigggcdpp":"5264c3abbdbf2d713b910bf578feaea1cc4cdd87939355f8c7e5ff31ae98ddf5"
        ]
        guard let pin=pins[id] else {throw F.invalid}
        let bytes=try Data(contentsOf:base.appendingPathComponent(id+".crx"))
        try require(SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()==pin)
        let p=NWParameters.tcp
        p.requiredInterfaceType = .loopback
        let sink=try NWListener(using:p,on:.any)
        sink.newConnectionHandler={ connection in connection.cancel() }
        sink.start(queue:.main)
        defer{sink.cancel()}
        for _ in 0..<45{try await Task.sleep(for:.milliseconds(40));if sink.port != nil{break}}
        guard let port=sink.port else{throw F.notReady}
        let store=WKWebsiteDataStore.nonPersistent()
        var proxy=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        proxy.allowFailover=false
        store.proxyConfigurations=[proxy]
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aer-campaign-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let lib=ExtensionLibrary(root:root,dataStore:store)
        defer{lib.shutdown()}
        await lib.restore()
        let cfg=WKWebViewConfiguration()
        cfg.websiteDataStore=store
        cfg.preferences.javaScriptCanOpenWindowsAutomatically=false
        lib.configure(cfg)
        let win=NSWindow(contentRect:.init(x:-18000,y:-18000,width:760,height:530),styleMask:.borderless,backing:.buffered,defer:false)
        win.isReleasedWhenClosed=false
        win.alphaValue=0
        win.ignoresMouseEvents=true
        let page=WKWebView(frame:.init(x:0,y:0,width:760,height:530),configuration:cfg)
        win.contentView=page
        win.orderBack(nil)
        defer {win.orderOut(nil)}
        let anchor=NSView(frame:.init(x:570,y:470,width:30,height:30))
        page.addSubview(anchor)
        let gmail=id.hasPrefix("kfge"),qr=id.hasPrefix("afpb")
        let sample=gmail ? "https://mail.google.com/" : qr ? "https://example.org/ignored?demo=1#local" : "https://example.org/"
        @MainActor func loadPage(_ url:String)async throws{
            lib.updateActiveWebView(nil)
            page.loadHTMLString("""
            <!doctype html><html lang="en"><head>
            <meta http-equiv="Content-Security-Policy" content="connect-src 'none'; media-src 'none'; img-src data: webkit-extension:; object-src 'none'">
            <title>Jade Signal 572</title><meta name="description" content="The blue studio 435">
            <link rel="canonical" href="https://example.org/">
            </head><body><h1>Typography</h1>
            <div class="aHU"><div role="list"><div role="listitem" id="early">Early</div><div role="listitem" id="late">Late</div></div></div>
            </body></html>
            """,baseURL:URL(string:url))
            for _ in 0..<70{
                try await Task.sleep(for:.milliseconds(60))
                if !page.isLoading && page.url?.absoluteString==url{break}
            }
            try require(!page.isLoading && page.url?.absoluteString==url)
            lib.updateActiveWebView(page)
        }
        @MainActor func text(_ browser:WKWebView,_ js:String)async throws->String{
            try await browser.evaluateJavaScript(js) as? String ?? "-"
        }
        let reversed="document.getElementById('early').getBoundingClientRect().y>document.getElementById('late').getBoundingClientRect().y?'reversed':'natural'"
        let mark="document.querySelector('#pageMarker_canvas')?'shown':'absent'"
        let blank=gmail ? "natural" : "absent"
        let check=gmail ? reversed:mark
        print("TEST",id)
        try await loadPage(sample)
        try require(try await text(page,check)==blank)
        let cancel=try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}){_ in false}
        try require(!cancel && lib.items.isEmpty && lib.controller.extensionContexts.isEmpty)
        let added=try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}){item in
            print("grant",item.permissions,item.sites)
            if gmail{return item.sites==["https://mail.google.com/*"] && item.permissions.isEmpty}
            if qr { return item.sites.isEmpty && item.originPopup && item.siteNameOnly && item.optionalDenied &&
                item.permissions == ["activeTab","contextMenus","storage"] && !item.onDemand && !item.hasOptions }
            return item.sites.isEmpty && item.onDemand
        }
        guard added,let ctx=lib.controller.extensionContexts.first else{throw F.failed}
        try require(!ctx.hasAccessToPrivateData && !ctx.hasAccessToAllHosts && !ctx.hasAccessToAllURLs && ctx.errors.isEmpty)
        let other=WKWebViewConfiguration()
        other.websiteDataStore = .nonPersistent()
        lib.configure(other)
        try require(other.webExtensionController==nil)
        if !gmail {
            try await loadPage("https://chromewebstore.google.com/")
            do{try lib.showAction(id:id,from:anchor,activePage:page);throw F.invalid}catch ExtensionLimit.access{}
        }
        try await loadPage(sample)
        if gmail {
            for _ in 0..<25 {if try await text(page,reversed)=="reversed"{break};try await Task.sleep(for:.milliseconds(100))}
            print("Messages display order",try await text(page,reversed));try require(try await text(page,reversed)=="reversed")
            try await loadPage("https://example.org/")
            try require(try await text(page,reversed)=="natural")
        } else {
            try require(try await text(page,mark)=="absent" && ctx.openTabs.isEmpty && ctx.currentPermissionMatchPatterns.isEmpty)
            try lib.showAction(id:id,from:anchor,activePage:page)
            if id.hasPrefix("jfiih"){
                for _ in 0..<50 {if try await text(page,mark)=="shown"{break};try await Task.sleep(for:.milliseconds(80))}
                try require(try await text(page,mark)=="shown")
                let brush=try await text(page,"""
                (()=>{const canvas=document.querySelector('.upper-canvas'); if(!canvas)return 'missing';
                document.querySelector('#pageMarker_pen')?.click();
                const at=(el,action,x,y,buttons)=>el.dispatchEvent(new MouseEvent(action,{bubbles:true,cancelable:true,clientX:x,clientY:y,buttons,button:0,view:window}));
                at(canvas,'mousedown',95,235,1); for(let i=1;i<=12;i++)at(canvas,'mousemove',95+i*12,235+i*4,1);
                at(canvas,'mouseup',239,283,0);return 'stroke';
                })()
                """)
                print("Brush",brush)
                try await Task.sleep(for:.milliseconds(220))
                let history=try await text(page,"""
                (()=>{const undo=document.getElementById('pageMarker_undo'),redo=document.getElementById('pageMarker_redo');
                  if(undo.style.opacity!=='1'){return 'nothing to undo'}
                  undo.click();if(redo.style.opacity!=='1'){return 'nothing to redo'}
                  redo.click();return undo.style.opacity==='1'?'round trip':'unknown'
                })()
                """)
                print("Stroke history", history)
                try require(history=="round trip")
                try await Task.sleep(for:.milliseconds(180))
                let painted=try await text(page,"""
                (()=>{const p=document.querySelector('canvas.lower-canvas');if(!p)return 'missing';
                const ratio=p.width/p.getBoundingClientRect().width,ctx=p.getContext('2d');
                let colored=0;for(let x=102;x<225;x+=5){const y=235+(x-95)/3;
                const [r,g,b,a]=ctx.getImageData(Math.round(x*ratio),Math.round(y*ratio),1,1).data;
                if(a>180&&r>200&&g<60&&b<60)colored++;}
                return ''+colored})()
                """)
                print("Red ink samples of 25",painted)
                try require((Int(painted) ?? 0)>18)
            }else{
                guard let tab=ctx.openTabs.first?.base as? any WKWebExtensionTab,
                      let popup=ctx.action(for:tab)?.popupWebView else{throw F.notReady}
                if qr {
                    try require(tab.webView?(for:ctx)==nil && tab.url?(for:ctx)?.absoluteString=="https://example.org/")
                    try require(!ctx.hasPermission(.scripting) && ctx.currentPermissionMatchPatterns.isEmpty)
                    var img=""
                    for _ in 0..<42{
                        try await Task.sleep(for:.milliseconds(120))
                        img=(try? await text(popup,"document.querySelector('img[alt=\\\"QR Code\\\"]')?.src ?? ''")) ?? ""
                        if img.hasPrefix("data:image/"){break}
                    }
                    print("QR image",img.prefix(34), "length",img.count)
                    @MainActor func decodeSymbol() async throws -> [String] {
                        let content=try await popup.callAsyncJavaScript("""
                        const img=document.querySelector('img[alt="QR Code"]');
                        if(!img||!img.src.startsWith('data:image/'))return '';
                        await img.decode();
                        const canvas=document.createElement('canvas');
                        canvas.width=canvas.height=720;
                        const ctx=canvas.getContext('2d');
                        ctx.fillStyle='white';ctx.fillRect(0,0,720,720);
                        ctx.imageSmoothingEnabled=false;ctx.drawImage(img,60,60,600,600);
                        return canvas.toDataURL('image/png').split(',')[1];
                        """, arguments:[:],in:nil,contentWorld:.defaultClient)
                        guard let b64=content as? String,b64.count<1_500_000,let data=Data(base64Encoded:b64),
                              let ci=CIImage(data:data),let detector=CIDetector(ofType:CIDetectorTypeQRCode,context:nil,
                                 options:[CIDetectorAccuracy:CIDetectorAccuracyHigh]) else {throw F.notReady}
                        let decoded=detector.features(in:ci).compactMap{($0 as? CIQRCodeFeature)?.messageString}
                        return decoded
                    }
                    try require(try await decodeSymbol()==["https://example.org/"])
                    print("Verified original QR payload: HTTPS origin only, no path/query/fragment")
                    let phrase="aer. sample 842"
                    let typed=try await popup.callAsyncJavaScript("""
                    const t=document.querySelector('textarea#qrcode-href');
                    if(!t || t.disabled || t.value!=='https://example.org/')return false;
                    t.focus();t.value=phrase;t.dispatchEvent(new Event('input',{bubbles:true}));return true;
                    """,arguments:["phrase":phrase],in:nil,contentWorld:.defaultClient)
                    try require(typed as? Bool==true)
                    var changed=false
                    for _ in 0..<38 {
                        try await Task.sleep(for:.milliseconds(110))
                        let updated=try await text(popup,"document.querySelector('img[alt=\\\"QR Code\\\"]')?.src ?? ''")
                        if updated.hasPrefix("data:image/") && updated != img { changed=true; break }
                    }
                    try require(changed && !ctx.hasPermission(.scripting) && ctx.currentPermissionMatchPatterns.isEmpty)
                    try require(try await decodeSymbol()==[phrase])
                    print("Verified manual QR payload: exact typed synthetic phrase")
                }else{
                    var result=""
                    for _ in 0..<55 {
                        try await Task.sleep(for:.milliseconds(90))
                        result=(try? await text(popup,"document.body?.innerText ?? ''")) ?? ""
                        if result.contains("Jade Signal 572") && result.contains("The blue studio 435"){break}
                    }
                    print("SEO popup title and description",result.contains("Jade Signal 572"),result.contains("The blue studio 435"))
                    try require(result.contains("Jade Signal 572") && result.contains("The blue studio 435"))
                }
            }
            try await loadPage("https://example.net/")
            try require(ctx.openTabs.isEmpty && !ctx.hasAccess(to:URL(string:sample)!))
        }
        try lib.setEnabled(false,id:id)
        try await loadPage(sample)
        try require(!ctx.isLoaded && lib.controller.extensionContexts.isEmpty)
        try require(try await text(page,check)==blank)
        try lib.remove(id:id)
        try require(lib.items.isEmpty)
        print("PASS scope: decline, unrelated/Store guard, disable and remove",id.prefix(6))
    }
}
