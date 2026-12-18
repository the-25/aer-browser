import AppKit
import Network
import WebKit

@MainActor
final class ReaderProbe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let expected: URL
    let html: String
    var readerFrame: WKFrameInfo?
    var reloads = 0
    init(expected: URL, html: String) { self.expected=expected; self.html=html }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if !message.frameInfo.isMainFrame && message.frameInfo.securityOrigin.protocol == "webkit-extension",
           message.body as? String == "/reader.html" { readerFrame = message.frameInfo }
    }
    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .reload, action.targetFrame?.isMainFrame == true, action.request.url == expected {
            reloads += 1
            decisionHandler(.cancel)
            Task { @MainActor [weak web] in
                web?.loadSimulatedRequest(URLRequest(url:expected),responseHTML:html)
            }
            return
        }
        decisionHandler(.allow)
    }
}

@main enum StoreReaderModeTests {
    @MainActor static func main() {
        let app=NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await run()
            app.terminate(nil)
        }
        app.run()
    }
    @MainActor static func run() async {
        do {
            guard #available(macOS 15.4,*) else { return }
            setbuf(stdout,nil)
            let fixtures=URL(fileURLWithPath:CommandLine.arguments[1])
            var errors=0
            for (name,id) in [("EasyReader","boamfheepdiallipiieadpmnklbhadhc"),("Reader Mode","llimhhconnjiflfimocjggfjdlmlhblm")] {
                do { try await exercise(name,id,Data(contentsOf:fixtures.appendingPathComponent(id+".crx"))) }
                catch { errors += 1; print("NOT VERIFIED",name,String(describing:error)) }
            }
            try require(errors==0,"Reader cohort is not yet verified")
        } catch { reportTestFailure(error) }
    }
    @available(macOS 15.4, *)
    @MainActor static func exercise(_ name:String,_ id:String,_ bytes:Data) async throws {
        let network=NWParameters.tcp
        network.requiredInterfaceType = .loopback
        let sink=try NWListener(using:network,on:.any)
        sink.newConnectionHandler={$0.cancel()}
        sink.start(queue:.main)
        defer{sink.cancel()}
        for _ in 0..<40 { if sink.port != nil {break}; try await Task.sleep(for:.milliseconds(50)) }
        guard let port=sink.port else { throw TestFailure(description:"Missing offline sink") }
        let store=WKWebsiteDataStore.nonPersistent()
        var proxy=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        proxy.allowFailover=false
        store.proxyConfigurations=[proxy]
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lib=ExtensionLibrary(root:root,dataStore:store)
        defer{lib.shutdown();try? FileManager.default.removeItem(at:root)}
        await lib.restore()
        let declined=try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}){_ in false}
        try require(!declined && lib.items.isEmpty && lib.controller.extensionContexts.isEmpty)
        let accepted=try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}) {
            $0.localReaderMode && $0.onDemand && $0.sites.isEmpty && $0.permissions == ["activeTab","scripting","storage"]
        }
        guard accepted,let ctx=lib.controller.extensionContexts.first else{throw TestFailure(description:"Install declined")}
        let url=URL(string:"https://aer-article.invalid/local-story")!
        let other=URL(string:"https://aer-outside.invalid/local-story")!
        let http=URL(string:"http://aer-article.invalid/local-story")!
        let vendor=URL(string:"https://readermode.io/token")!
        try require(!ctx.hasAccess(to:url) && !ctx.hasAccess(to:other) && !ctx.hasAccess(to:vendor) &&
                    !ctx.hasAccessToPrivateData && !ctx.hasAccessToAllHosts &&
                    ctx.currentPermissionMatchPatterns.isEmpty && !ctx.hasPermission(.tabs) &&
                    ctx.commands.allSatisfy{$0.activationKey==nil && $0.modifierFlags.isEmpty})
        let article = (1...8).map { i in
            "<p>Section \(i). Readable article marker 472. The long public fixture describes how coastal weather changes from morning sunshine to a quiet afternoon. The field observer records the position of the clouds and writes a plain account for the rest of the team. These ordinary sentences are synthetic and contain no account or private content. All readers can learn how each measurement was made.</p>"
        }.joined()
        let html = """
          <!doctype html><html lang=en><head><meta charset=utf-8>
          <meta http-equiv="Content-Security-Policy" content="connect-src 'none'; img-src data:; frame-src webkit-extension:; style-src 'unsafe-inline' webkit-extension:;">
          <title>Aer fixture headline</title><meta property="og:title" content="Aer fixture headline"></head><body>
          <nav id=ordinary-navigation><a href="/unrelated">Unrelated navbar 917</a></nav>
          <main><article id=aer-story itemprop="articleBody"><h1>Aer fixture headline</h1>\(article)</article></main>
          <aside><a href="/advertisement">Unrelated sidebar 781</a></aside></body></html>
          """
        let probe=ReaderProbe(expected:url,html:html)
        let cfg=WKWebViewConfiguration()
        cfg.websiteDataStore=store
        cfg.userContentController.add(probe,name:"aerReaderProbe")
        defer { cfg.userContentController.removeScriptMessageHandler(forName:"aerReaderProbe") }
        cfg.userContentController.addUserScript(WKUserScript(source:"if (location.protocol === 'webkit-extension:') addEventListener('DOMContentLoaded',()=>window.webkit.messageHandlers.aerReaderProbe.postMessage(location.pathname),{once:true})",injectionTime:.atDocumentStart,forMainFrameOnly:false))
        lib.configure(cfg)
        let w=NSWindow(contentRect:.init(x:35,y:70,width:825,height:590),styleMask:.borderless,backing:.buffered,defer:false)
        w.isReleasedWhenClosed=false;w.alphaValue=0.06;w.ignoresMouseEvents=true
        let page=WKWebView(frame:w.frame,configuration:cfg)
        page.navigationDelegate=probe; w.contentView=page; w.orderBack(nil)
        defer { w.orderOut(nil) }
        @MainActor func navigate(_ target:URL) async throws {
            lib.updateActiveWebView(nil)
            page.loadSimulatedRequest(URLRequest(url:target),responseHTML:html)
            for _ in 0..<40 {
                try await Task.sleep(for:.milliseconds(80))
                if page.url==target && !page.isLoading {break}
            }
            try require(page.url==target && !page.isLoading)
            lib.updateActiveWebView(page)
        }
        try await navigate(url)
        try require(lib.bridge.tab(for:ctx)==nil,"Page was exposed before the toolbar click")
        print("INSTALL ready",name,ctx.errors.map{$0.localizedDescription})
        try lib.showAction(id:id,from:page,activePage:page)
        guard let clickedTab=lib.bridge.tab(for:ctx) else {throw TestFailure(description:"No active tab after the native action")}
        try require(!ctx.hasAccess(to:other,in:clickedTab) && !ctx.hasAccess(to:vendor,in:clickedTab) &&
                    !ctx.hasAccessToAllHosts && !ctx.hasAccessToPrivateData && ctx.currentPermissionMatchPatterns.isEmpty)
        if name=="EasyReader" {
            var shown=false
            for _ in 0..<32 {
                let activated=(try? await page.evaluateJavaScript("""
                  (()=>{const n=document.querySelector('#aer-story');
                        n?.dispatchEvent(new MouseEvent('mouseover',{bubbles:true,composed:true}));
                        return n?.classList.contains('aj-highlight')===true;})()
                  """) as? Bool)==true
                if activated {
                    _ = try await page.evaluateJavaScript("document.querySelector('#aer-story').click();true")
                    break
                }
                try await Task.sleep(for:.milliseconds(150))
            }
            for _ in 0..<40 {
                if (try? await page.evaluateJavaScript("""
                   (()=>{const r=document.querySelector('#readerDiv');
                     return !!r?.getClientRects().length && r.querySelector('h1')?.textContent==='Aer fixture headline' &&
                        r.innerText.includes('Readable article marker 472') && !r.innerText.includes('Unrelated navbar 917') &&
                        getComputedStyle(r).display!=='none' && document.documentElement.classList.contains('easyreader-open');})()
                  """) as? Bool)==true { shown=true;break }
                try await Task.sleep(for:.milliseconds(100))
            }
            print("EasyReader selection",shown,"issues",ctx.errors.map{$0.localizedDescription})
            try require(shown,"EasyReader did not render the chosen article")
            let closed=try await page.evaluateJavaScript("""
                  (()=>{const b=document.querySelector('#aj-easy-reader-overlay');if(!b||!b.getClientRects().length)return false;b.click();return true;})()
                  """) as? Bool
            try require(closed==true,"Original EasyReader close overlay missing")
            for _ in 0..<40 {
                if (try? await page.evaluateJavaScript("""
                     !document.querySelector('#readerDiv') && !document.documentElement.classList.contains('easyreader-open') &&
                     Boolean(document.querySelector('#ordinary-navigation')) && Boolean(document.querySelector('#aer-story'))
                     """) as? Bool)==true {break}
                try await Task.sleep(for:.milliseconds(100))
            }
            try require(try await page.evaluateJavaScript("!document.querySelector('#readerDiv') && !document.documentElement.classList.contains('easyreader-open') && Boolean(document.querySelector('#ordinary-navigation'))") as? Bool==true,
                       "EasyReader did not return to the original page")
        } else {
            var shown=false
            for _ in 0..<62 {
                if let frame=probe.readerFrame,
                   (try? await page.callAsyncJavaScript("""
                     const root=document.querySelector('#article');const title=document.querySelector('#article-title');
                     const body=document.querySelector('#article-body');
                     return !!root && !root.hidden && title?.textContent.includes('Aer fixture headline') &&
                       body?.textContent.includes('Readable article marker 472') && !body?.textContent.includes('Unrelated navbar 917');
                     """,arguments:[:],in:frame,contentWorld:.page) as? Bool)==true {shown=true;break}
                try await Task.sleep(for:.milliseconds(100))
            }
            print("READ mode",try await page.evaluateJavaScript("JSON.stringify({hosts:[...document.body.children].map(x=>x.id).filter(Boolean), inert:document.body.inert})") ?? "", "reader frame",probe.readerFrame != nil)
            try require(shown,"Native click did not produce Reader Mode's original article")
            guard let frame=probe.readerFrame else { throw TestFailure(description:"Reader frame disappeared") }
            let closed=try await page.callAsyncJavaScript("""
              const button=document.querySelector('#btn-close'); if(!button||!button.getClientRects().length)return false;
              button.click();return true;
              """,arguments:[:],in:frame,contentWorld:.page) as? Bool
            try require(closed==true,"Original Reader Mode close button unavailable")
            for _ in 0..<50 {
                if (try? await page.evaluateJavaScript("!document.body.inert && Boolean(document.querySelector('#ordinary-navigation'))") as? Bool)==true {break}
                try await Task.sleep(for:.milliseconds(100))
            }
            try require(try await page.evaluateJavaScript("!document.body.inert && Boolean(document.querySelector('#ordinary-navigation'))") as? Bool==true,"Reader Mode did not return to the original page")
        }
        try await navigate(other)
        try require(lib.bridge.tab(for:ctx)==nil && ctx.currentPermissionMatchPatterns.isEmpty && !ctx.hasAccess(to:other))
        try await navigate(http)
        do { try lib.showAction(id:id,from:page,activePage:page); throw TestFailure(description:"HTTP was allowed") }
        catch ExtensionLimit.access {}
        try await navigate(vendor)
        do { try lib.showAction(id:id,from:page,activePage:page); throw TestFailure(description:"Vendor sign-in tab was allowed") }
        catch ExtensionLimit.access {}
        let foreignConfiguration=WKWebViewConfiguration()
        foreignConfiguration.websiteDataStore = .nonPersistent()
        let foreignPage=WKWebView(frame:.zero,configuration:foreignConfiguration)
        lib.updateActiveWebView(foreignPage)
        do {try lib.showAction(id:id,from:page,activePage:foreignPage);throw TestFailure(description:"Unrelated WebKit store was allowed")}
        catch ExtensionLimit.access {}
        try lib.setEnabled(false,id:id);try lib.remove(id:id)
        try require(lib.items.isEmpty && lib.controller.extensionContexts.isEmpty)
        print("CORE VERIFIED",name)
    }
}
