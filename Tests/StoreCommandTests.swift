import AppKit
import WebKit

/// Synthetic pages only. Neither a real message nor the owner's clipboard
/// is read or sent. Exercise the signed package and our real menu adapter.
@main enum StoreCommandTests {
    @MainActor static func main() async {
        guard #available(macOS 15.4, *) else {return}
        setbuf(stdout,nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let fixtures = URL(fileURLWithPath:CommandLine.arguments[1])
        let cases = [("hmoohbfpbflfcbiffjilnkpkghkemnbf","MultiQuote"),
                     ("jcbmcnpepaddcedmjdcmhbekjhbfnlff","Page Ruler")]
        var failed = false
        for (id,label) in cases {
            do {
                let bytes = try Data(contentsOf:fixtures.appendingPathComponent(id+".crx"))
                try await exercise(id, bytes, quote:label == "MultiQuote")
                print("PASS:",label,"native action, lifetime and isolation")
            } catch {
                failed = true
                print("FAIL:",label,error)
            }
        }
        if failed { exit(1) }
    }

    @available(macOS 15.4, *)
    @MainActor private static func exercise(_ id:String, _ data:Data, quote:Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-cmd-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let store = WKWebsiteDataStore.nonPersistent()
        let library = ExtensionLibrary(root:root,dataStore:store)
        defer {library.shutdown()}
        await library.restore()
        let cancelled = try await library.install(id:id,fetch:{_ in data},isCurrent:{true}) { _ in false }
        try require(!cancelled && library.items.isEmpty && library.controller.extensionContexts.isEmpty)
        let result = try await library.install(id:id,fetch:{_ in data},isCurrent:{true}) { item in
            if quote { return item.permissions == ["storage"] && item.sites == ["https://claude.ai/*"] }
            return item.onDemand && item.sites.isEmpty && item.permissions == ["activeTab","scripting","storage"]
        }
        guard result, let ctx = library.controller.extensionContexts.first else {
            throw TestFailure(description:"Missing reviewed context")
        }
        try require(!ctx.hasAccessToPrivateData && !ctx.hasAccessToAllURLs && !ctx.hasAccessToAllHosts)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        library.configure(config)
        let win = NSWindow(contentRect:.init(x:-5200,y:-5200,width:800,height:470),styleMask:.borderless,backing:.buffered,defer:false)
        let view = WKWebView(frame:.init(x:0,y:0,width:800,height:470),configuration:config)
        win.contentView = view
        win.orderBack(nil)
        defer {win.orderOut(nil)}
        let url = URL(string:quote ? "https://claude.ai/chat/synthetic" : "https://example.org/")!
        @MainActor func document(_ url:URL) async throws {
            library.updateActiveWebView(nil)
            view.loadHTMLString("""
                <!doctype html><meta http-equiv="Content-Security-Policy" content="connect-src 'none'; form-action 'none'; frame-src 'none'; media-src 'none'; img-src data:">
                <body><h1>Ruler</h1>
                <p data-testid="assistant-message" id="sample">Fixture phrase</p>
                <div class="ProseMirror" contenteditable="true"></div></body>
                """,baseURL:url)
            for _ in 0..<38 {
                try await Task.sleep(for:.milliseconds(75))
                if view.url == url && !view.isLoading {break}
            }
            try require(view.url == url && !view.isLoading)
            library.updateActiveWebView(view)
            try await Task.sleep(for:.milliseconds(420))
        }
        try await document(URL(string:"https://chromewebstore.google.com/")!)
        try require(library.menuItems(id:id).isEmpty)
        if quote {
            try await document(URL(string:"http://claude.ai/chat/synthetic")!)
            try require(library.menuItems(id:id).isEmpty && ctx.openTabs.isEmpty)
            let result = try await view.evaluateJavaScript("document.documentElement.classList.contains('cq-hide-native') || document.querySelector('.cq-quote-btn') != null")
            try require(result as? Bool == false)
        }
        try await document(url)
        if quote {
            let menu = library.menuItems(id:id)
            guard menu.count == 1, let item=menu.first, let action=item.action, let target=item.target else {
                throw TestFailure(description:"No native extension command")
            }
            try require(item.keyEquivalent.isEmpty && !item.title.isEmpty)
            _ = try await view.evaluateJavaScript("""
                (()=>{const r=document.createRange();r.selectNodeContents(document.querySelector('#sample'));
                    const s=window.getSelection();s.removeAllRanges();s.addRange(r);return true})()
                """)
            try require(NSApp.sendAction(action,to:target,from:item))
            var value = ""
            for _ in 0..<32 {
                try await Task.sleep(for:.milliseconds(100))
                value = try await view.evaluateJavaScript("document.querySelector('.ProseMirror').innerText") as? String ?? ""
                if value.contains("> Fixture phrase") { break }
            }
            print("Quoted:",value.prefix(72),"errors:",ctx.errors.map{($0 as NSError).code})
            try require(value.contains("> Fixture phrase"),"Command had no effect")
            try await document(URL(string:"https://example.org/")!)
            try require(library.menuItems(id:id).isEmpty)
            _ = NSApp.sendAction(action,to:target,from:item)
            try await Task.sleep(for:.milliseconds(200))
            let check = try await view.evaluateJavaScript("document.querySelector('.ProseMirror').innerText")
            try require(check as? String == "" && ctx.openTabs.isEmpty)
        } else {
            try require(ctx.openTabs.isEmpty && ctx.currentPermissionMatchPatterns.isEmpty)
            try require(ctx.commands.count == 1 && ctx.commands.first?.id == "_execute_action")
            let other = NSError(domain:WKWebExtension.errorDomain,code:WKWebExtension.Error.invalidManifestEntry.rawValue,
                                userInfo:[NSLocalizedDescriptionKey:"Another invalid entry"])
            try require(!ExtensionPolicy.onlyUnboundActionNotice(ctx.webExtension,issues:[other]))
            try require(!ExtensionPolicy.onlyUnboundActionNotice(ctx.webExtension,issues:ctx.errors+[other]))
            try require(ctx.commands.first?.activationKey == nil)
            let before = try await view.evaluateJavaScript("document.documentElement.hasAttribute('rulermode')")
            try require(before as? Bool == false)
            try library.showAction(id:id,from:view,activePage:view)
            guard let tab = library.bridge.tab(for:ctx) else { throw TestFailure(description:"No active tab") }
            try require(ctx.hasAccess(to:url,in:tab) && !ctx.hasAccess(to:url))
            for _ in 0..<38 {
                try await Task.sleep(for:.milliseconds(100))
                if (try? await view.evaluateJavaScript("document.documentElement.hasAttribute('rulermode')")) as? Bool == true {break}
            }
            try await Task.sleep(for:.milliseconds(240))
            _ = try await view.evaluateJavaScript("""
                (()=>{const h=document.querySelector('h1');
                    function fire(type,x,y){h.dispatchEvent(new MouseEvent(type,{bubbles:true,clientX:x,clientY:y,buttons:1,button:0}));}
                    fire('mousedown',15,25);fire('mousemove',165,105);return true})()
                """)
            try await Task.sleep(for:.milliseconds(360))
            let measured = try await view.evaluateJavaScript("""
                Array.from(document.querySelectorAll('[placement]'),e=>e.style.width+' x '+e.style.height).join(', ')
                """) as? String ?? ""
            print("Measured:",measured.prefix(120))
            try require(measured.contains("150px x 80px"),"No measured rectangle")
            library.updateActiveWebView(nil)
            try require(ctx.openTabs.isEmpty && !ctx.hasActiveUserGesture(in:tab))
            try await document(url)
            let off = try await view.evaluateJavaScript("document.documentElement.hasAttribute('rulermode')")
            try require(off as? Bool == false && ctx.openTabs.isEmpty)
        }
        try library.setEnabled(false,id:id)
        try require(library.menuItems(id:id).isEmpty && library.controller.extensionContexts.isEmpty)
        try library.remove(id:id)
        try require(library.items.isEmpty)
    }
}
