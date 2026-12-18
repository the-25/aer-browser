import AppKit
import Network
import WebKit

/// The original Store controls run in isolated profiles with outbound traffic
/// sent to a loopback sink. Fixtures emulate only the HTML queried by the extension.
@main enum StoreAcceptedBatchTests {
    @MainActor static func main() async {
        setbuf(stdout,nil)
        guard #available(macOS 15.4, *) else {return}
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let current = [
            ("khncfooichmfjbepaaaebmommgaepoid","Unhook"),
            ("bnomihfieiccainjcjblhegjgglakjdd","Improve"),
            ("paponcgjfojgemddooebbgniglhkajkj","Ambient")
        ]
        var failures = 0
        for (id,name) in current where CommandLine.arguments.count < 3 || CommandLine.arguments.dropFirst(2).contains(name) {
            do {
                try await exercise(id,name)
                print("PASS",name)
            } catch {
                print("FAIL",name,String(describing:error).prefix(260))
                failures += 1
            }
        }
        if failures > 0 { exit(1) }
    }

    @available(macOS 15.4, *)
    @MainActor private static func exercise(_ id:String,_ name:String) async throws {
        print("Checking",name)
        let fixtures = URL(fileURLWithPath:CommandLine.arguments[1])
        let data = try Data(contentsOf:fixtures.appendingPathComponent(id+".crx"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aer-public-test-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let params=NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let sink=try NWListener(using:params,on:.any)
        sink.newConnectionHandler={$0.cancel()}
        sink.start(queue:.main)
        defer{sink.cancel()}
        for _ in 0..<40 {if sink.port != nil{break};try await Task.sleep(for:.milliseconds(50))}
        guard let port=sink.port else {throw TestFailure(description:"Offline sink unavailable")}
        let store = WKWebsiteDataStore.nonPersistent()
        var route=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        route.allowFailover=false
        store.proxyConfigurations=[route]
        let lib = ExtensionLibrary(root:dir,dataStore:store)
        defer { lib.shutdown() }
        await lib.restore()
        let regular = "https://www.youtube.com/*"
        let declined=try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}){_ in false}
        try require(!declined && lib.items.isEmpty && lib.controller.extensionContexts.isEmpty)
        let approved = try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}) { item in
            switch name {
            case "Unhook": return item.sites == ["https://m.youtube.com/*",regular] && item.permissions == ["storage","webRequest"]
            case "Improve": return item.sites == [regular] && item.permissions == ["contextMenus","storage"] && item.optionalDenied
            case "Ambient": return item.sites == [regular] && item.permissions == ["storage"]
            default: return false
            }
        }
        guard approved, let ctx=lib.controller.extensionContexts.first else {throw TestFailure(description:"Expected reviewed install")}
        try require(!ctx.hasAccessToPrivateData && !ctx.hasAccessToAllHosts && !ctx.hasAccessToAllURLs)
        for blocked in ["https://example.org/","https://accounts.google.com/","https://returnyoutubedislikeapi.com/","https://chromewebstore.google.com/"] {
            try require(!ctx.hasAccess(to:URL(string:blocked)!))
        }
        print("INSTALL OK",name,lib.items.first?.permissions ?? [],lib.items.first?.sites ?? [])
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        lib.configure(cfg)
        let view = WKWebView(frame:.init(x:0,y:0,width:760,height:480),configuration:cfg)
        let other = WKWebViewConfiguration()
        other.websiteDataStore = .nonPersistent()
        other.websiteDataStore.proxyConfigurations=[route]
        let privateView = WKWebView(frame:view.frame,configuration:other)
        try require(privateView.configuration.webExtensionController == nil)
        let base = URL(string:name == "Ambient" ? "https://www.youtube.com/live_chat" : "https://www.youtube.com/")!
        @MainActor func page(_ web:WKWebView,_ url:URL) async throws {
            lib.updateActiveWebView(nil)
            let fixture = """
              <!DOCTYPE html><html><head><meta http-equiv="Content-Security-Policy" content="connect-src 'none'; img-src data:; media-src 'none'; frame-src 'none'"></head>
              <title>Public fixture</title><script>window.Polymer={}</script><body><ytd-app><ytd-browse page-subtype="home"><div class="ytd-rich-grid-renderer" id="feed">Local feed</div></ytd-browse>
              <ytd-comments><ytd-item-section-renderer id="sections"><div id="header">Local comments</div></ytd-item-section-renderer></ytd-comments></ytd-app>
              <yt-live-chat-app></yt-live-chat-app></body></html>
              """
            if name == "Unhook" { web.loadSimulatedRequest(URLRequest(url:url),responseHTML:fixture) }
            else { web.loadHTMLString(fixture,baseURL:url) }
            for _ in 0..<36 {
                try await Task.sleep(for:.milliseconds(90))
                if !web.isLoading && web.url == url {break}
            }
            try require(web.url == url && !web.isLoading)
            if web === view {lib.updateActiveWebView(web)}
            try await Task.sleep(for:.milliseconds(350))
        }
        @MainActor func state(_ web:WKWebView) async throws -> String {
            let js = """
                [document.documentElement.getAttribute('hide_feed'),getComputedStyle(document.querySelector('#feed')).display,
                 document.documentElement.getAttribute('it-comments'), getComputedStyle(document.querySelector('#header')).display,
                 document.querySelector('yt-live-chat-app').hasAttribute('dark')].join('|')
                """
            return try await web.evaluateJavaScript(js) as? String ?? "error"
        }
        @MainActor func reflect(_ web:WKWebView) async throws {
            _ = try await web.evaluateJavaScript("document.documentElement.setAttribute('dark','');true")
            try await Task.sleep(for:.milliseconds(280))
        }
        try await Task.sleep(for:.milliseconds(700))
        try await page(view,base)
        guard let action=ctx.action(for:lib.bridge.tab(for:ctx)),let popup=action.popupWebView else {
            throw TestFailure(description:"Missing native action")
        }
        let win=NSWindow(contentRect:.init(x:-5400,y:-5400,width:450,height:350),styleMask:.borderless,backing:.buffered,defer:false)
        win.contentView=popup
        win.orderBack(nil)
        defer {win.orderOut(nil)}
        let readiness = name == "Unhook"
            ? "document.readyState==='complete' && document.documentElement.getAttribute('yt_on')==='true' && document.getElementById('yt_on')?.checked===true"
            : "document.readyState==='complete'"
        var ready = false
        for _ in 0..<80 {
            try await Task.sleep(for:.milliseconds(100))
            ready = (try? await popup.evaluateJavaScript(readiness) as? Bool) == true
            if ready { break }
        }
        try require(ready, "Original popup did not finish initializing")
        try await Task.sleep(for:.milliseconds(380))
        print("ready",popup.url?.lastPathComponent ?? "-",try await state(view),"worker errors",ctx.errors.map{($0 as NSError).code})
        if name == "Unhook" {
            // Use an actual popup control. Unhook observes YouTube's public
            // page event and strips the notification count from the title.
            _ = try await popup.evaluateJavaScript("""
                if (!document.getElementById('hide_notifs').checked) document.getElementById('hide_notifs').click();
                true
                """)
            for _ in 0..<25 {
                try await Task.sleep(for:.milliseconds(100))
                if try await view.evaluateJavaScript("document.documentElement.getAttribute('hide_notifs')") as? String == "true" { break }
            }
            _ = try await view.evaluateJavaScript("document.title='(28) Public fixture'; window.dispatchEvent(new Event('yt-page-data-updated')); true")
            try await Task.sleep(for:.milliseconds(300))
            let title = try await view.evaluateJavaScript("document.title")
            try require(title as? String == "Public fixture", "Notification counter was not removed")
            print("PASS: notification count removed")
            // Use the signed extension's real setting. Check both the content
            // script state and CSS visibility; a changed attribute alone is not useful.
            @MainActor func feed(_ hidden:Bool) async throws {
                let button="document.getElementById('hide_feed')"
                let expected=hidden ? "true|none|" : "false|block|"
                let actualBefore=try await state(view)
                if actualBefore.hasPrefix(expected) { return }
                for _ in 0..<2 {
                    _ = try await popup.evaluateJavaScript(button+".click(); true")
                    for _ in 0..<20 {
                        if try await state(view).hasPrefix(expected) { return }
                        try await Task.sleep(for:.milliseconds(85))
                    }
                }
                let actual=try await state(view)
                throw TestFailure(description:"Hide Home Feed expected "+expected+" got "+actual)
            }
            try require((try await state(view)).hasPrefix("true|none|"),"The enabled Home Feed setting did not hide the feed")
            try await feed(false)
            try await feed(true)
            _ = try await view.evaluateJavaScript("document.querySelector('#feed').outerHTML='<div class=\"ytd-rich-grid-renderer\" id=\"feed\">Updated synthetic feed</div>';window.dispatchEvent(new Event('yt-navigate-finish'));true")
            try require((try await state(view)).hasPrefix("true|none|"),"Home feed returned after same-document replacement")
            try await page(view,base)
            try require((try await state(view)).hasPrefix("true|none|"),"Home feed returned after reload")
            try await feed(false)
            print("CORE VERIFIED Unhook: home feed visible, hidden, still hidden after same-document update and reload, restored")
        } else if name == "Improve" {
            let denied = try await popup.callAsyncJavaScript("""
                let result=false;
                try { result = await browser.permissions.request({origins:['https://returnyoutubedislikeapi.com/*']}); } catch {}
                return [!!result, typeof chrome.downloads, await browser.permissions.contains({origins:['https://returnyoutubedislikeapi.com/*']})];
                """,arguments:[:],in:nil,contentWorld:.page)
            print("optional grant",denied as Any)
            try require((denied as? [Any])?.first as? Bool == false && (denied as? [Any])?.last as? Bool == false)
            try require((denied as? [Any])?[1] as? String == "undefined")
            try require(!ctx.hasAccess(to:URL(string:"https://returnyoutubedislikeapi.com/")!))
            let clickedAppearance = try await popup.evaluateJavaScript("""
              (()=>{const button=document.querySelector('.satus-button--appearance');if(!button||!button.getClientRects().length)return false;button.click();return true})()
              """) as? Bool
            try require(clickedAppearance == true, "Original Appearance category could not be opened")
            for _ in 0..<24 {
                let opened = try await popup.evaluateJavaScript("""
                  (()=>{const b=[...document.querySelectorAll('.satus-button--comments')].find(x=>x.getClientRects().length);if(!b)return false;b.click();return true})()
                  """) as? Bool
                if opened == true { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let selector = """
                [...document.querySelectorAll('select')].find(s=>s.getClientRects().length && ['normal','collapsed','hidden'].every(v=>[...s.options].some(o=>o.value===v)))
                """
            var clicked = false
            for _ in 0..<24 {
                clicked = (try? await popup.evaluateJavaScript("""
                   (()=>{const s=\(selector);if(!s)return false;s.value='hidden';s.dispatchEvent(new Event('change',{bubbles:true}));return true})()
                   """) as? Bool) == true
                if clicked { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            if !clicked {
                print("PANEL",try await popup.evaluateJavaScript("JSON.stringify({buttons:[...document.querySelectorAll('button')].map(b=>[b.className,b.innerText]).slice(-35),selects:[...document.querySelectorAll('select')].map(s=>[...s.options].map(o=>o.value))})") ?? "")
            }
            try require(clicked, "Original Comments control did not render")
            for _ in 0..<24 {
                if try await state(view).contains("hidden|none") { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let after=try await state(view)
            print("Original Appearance → Comments → Hidden",after,"WK errors",ctx.errors.map{ $0.localizedDescription })
            try require(after.contains("hidden|none"),"Original selector did not hide comments")
            let route=try await view.evaluateJavaScript("""
              (()=>{window.aerFixtureMark=1;const e=document.querySelector('ytd-comments');e.outerHTML='<ytd-comments><ytd-item-section-renderer id="sections"><div id="header">Next video comments</div></ytd-item-section-renderer></ytd-comments>';
              try{history.replaceState({},'', '/watch?v=aer-fixture-next');}catch{}window.dispatchEvent(new Event('yt-navigate-finish'));return window.aerFixtureMark===1 && document.querySelector('#header').textContent==='Next video comments';})()
              """) as? Bool
            let afterNavigation=try await state(view)
            try require(route==true && afterNavigation.contains("hidden|none"),"State did not survive replacing player comments without a reload")
            let restore=try await popup.evaluateJavaScript("""
              (()=>{const s=\(selector);if(!s)return false;s.value='normal';s.dispatchEvent(new Event('change',{bubbles:true}));return true})()
              """) as? Bool
            try require(restore==true)
            for _ in 0..<24 {
                if try await state(view).contains("normal|block") { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            try require((try await state(view)).contains("normal|block"))
            print("CORE VERIFIED Improve YouTube: comments hidden through the original menu, survive a same-document update and can be restored")
        } else {
            try await reflect(view)
            let after = try await state(view)
            print("BEHAVIOR chat style",after,"CORE moving ambient light not verified by this synthetic fixture")
            try require(after.hasSuffix("|true"),"No scoped live-chat theme change")
        }
        try await page(privateView,base)
        try await reflect(privateView)
        let hidden = try await state(privateView)
        try require(hidden == "|block||block|false","Private injection: "+hidden)
        try await page(view,URL(string:base.absoluteString.replacingOccurrences(of:"https://",with:"http://"))!)
        try await reflect(view)
        let insecure = try await state(view)
        try require(insecure == "|block||block|false","HTTP injection: "+insecure)
        print("PASS: no HTTP access")
        try await page(view,URL(string:"https://example.org/")!)
        try await reflect(view)
        let outside = try await state(view)
        try require(outside == "|block||block|false","Unrelated site injection: "+outside)
        try lib.setEnabled(false,id:id)
        try await page(view,base)
        try await reflect(view)
        let off = try await state(view)
        try require(off == "|block||block|false" && lib.controller.extensionContexts.isEmpty,"Injection while disabled")
        try lib.remove(id:id)
        try require(lib.items.isEmpty)
        print("PASS: no private, unrelated or disabled injection; removed")
    }
}
