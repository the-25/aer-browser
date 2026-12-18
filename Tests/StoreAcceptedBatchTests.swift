import AppKit
import WebKit

/// Opt-in signed public packages; store popups may make network requests.
/// All page content is local HTML and all web stores are nonpersistent.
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
        let store = WKWebsiteDataStore.nonPersistent()
        let lib = ExtensionLibrary(root:dir,dataStore:store)
        defer { lib.shutdown() }
        await lib.restore()
        let regular = "https://www.youtube.com/*"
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
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        lib.configure(cfg)
        let view = WKWebView(frame:.init(x:0,y:0,width:760,height:480),configuration:cfg)
        let other = WKWebViewConfiguration()
        other.websiteDataStore = .nonPersistent()
        let privateView = WKWebView(frame:view.frame,configuration:other)
        try require(privateView.configuration.webExtensionController == nil)
        let base = URL(string:name == "Ambient" ? "https://www.youtube.com/live_chat" : "https://www.youtube.com/")!
        @MainActor func page(_ web:WKWebView,_ url:URL) async throws {
            lib.updateActiveWebView(nil)
            web.loadHTMLString("""
              <!DOCTYPE html><html><head><meta http-equiv="Content-Security-Policy" content="connect-src 'none'; img-src data:; media-src 'none'; frame-src 'none'"></head>
              <title>Public fixture</title><script>window.Polymer={}</script><body><ytd-app><ytd-browse page-subtype="home"><div class="ytd-rich-grid-renderer" id="feed">Local feed</div></ytd-browse>
              <ytd-comments><ytd-item-section-renderer id="sections"><div id="header">Local comments</div></ytd-item-section-renderer></ytd-comments></ytd-app>
              <yt-live-chat-app></yt-live-chat-app></body></html>
              """,baseURL:url)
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
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(100))
            if (try? await popup.evaluateJavaScript("document.readyState")) as? String == "complete" {break}
        }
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
            print("PASS: notification count removed; home feed style is separate:",try await state(view))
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
            _ = try await popup.callAsyncJavaScript("await chrome.storage.local.set({comments:'hidden'}); return true",arguments:[:],in:nil,contentWorld:.page)
            try await Task.sleep(for:.milliseconds(560))
            let after = try await state(view)
            print("comments",after)
            try require(after.contains("hidden|none"),"Stored preference did not affect comments")
        } else {
            try await reflect(view)
            let after = try await state(view)
            print("chat style",after)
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
