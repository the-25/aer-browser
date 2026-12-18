import AppKit
import WebKit

/// Optional official package fixtures only. No personal profile, live site,
/// credentials, account, browser tabs or click simulation against a website.
@main enum StoreOnDemandTests {
    @MainActor static func main() async {
        do {
            guard #available(macOS 15.4, *) else { return }
            setbuf(stdout,nil)
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let fixtures = URL(fileURLWithPath:CommandLine.arguments[1])
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("aer-click-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:base) }
            let store = WKWebsiteDataStore.nonPersistent()
            let library = ExtensionLibrary(root:base,dataStore:store)
            defer {library.shutdown()}
            await library.restore()
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = store
            library.configure(cfg)
            let win = NSWindow(contentRect:.init(x:-5800,y:-5800,width:740,height:460),styleMask:.borderless,backing:.buffered,defer:false)
            let view = WKWebView(frame:.init(x:0,y:0,width:740,height:460),configuration:cfg)
            win.contentView = view
            win.orderBack(nil)
            defer { win.orderOut(nil) }
            let allowed = URL(string:"https://example.org/")!
            let blocked = URL(string:"https://chromewebstore.google.com/")!
            @MainActor func sample(_ url:URL) async throws {
                library.updateActiveWebView(nil)
                view.loadHTMLString("""
                    <html><head><meta http-equiv="Content-Security-Policy" content="connect-src 'none'; img-src data:; media-src 'none'"></head>
                    <body><h1 style="font-family:Georgia;font-size:36px">Typography</h1></body></html>
                    """,baseURL:url)
                for _ in 0..<40 {
                    try await Task.sleep(for:.milliseconds(100))
                    if !view.isLoading && view.url == url {break}
                }
                try require(!view.isLoading && view.url == url)
                library.updateActiveWebView(view)
            }

            let blocker = "ddkjiahejlhfcafbddmgiahcphecmpfh"
            let blockerData = try Data(contentsOf:fixtures.appendingPathComponent(blocker+".crx"))
            var dataOnly = false
            let accepted = try await library.install(id:blocker,fetch:{_ in blockerData},isCurrent:{true}) { item in
                dataOnly = item.domainFilters?.names.contains("pgl") == true && item.sites.isEmpty &&
                    item.permissions.isEmpty && !item.hasWorker && !item.hasPopup && !item.hasCommands
                return false
            }
            try require(dataOnly && !accepted && library.items.isEmpty && library.controller.extensionContexts.isEmpty,
                        "uBO must offer only separate domain-list consent, not code execution")
            print("PASS: declined domain data import, uBO Lite not loaded")
            let control = "libfohinhikkelmnjdjafgpfchcckfnl"
            let controlData = try Data(contentsOf:fixtures.appendingPathComponent(control+".crx"))
            let controlOK = try await library.install(id:control,fetch:{_ in controlData},isCurrent:{true}) {
                $0.sites == ["https://github.com/*"] && $0.permissions == ["storage"]
            }
            try require(controlOK)
            try await sample(URL(string:"https://github.com/")!)
            for _ in 0..<35 {
                try await Task.sleep(for:.milliseconds(100))
                if (try? await view.evaluateJavaScript("document.documentElement.classList.contains('github-wide-enabled')")) as? Bool == true {break}
            }
            let applied = try await view.evaluateJavaScript("document.documentElement.classList.contains('github-wide-enabled')")
            try require(applied as? Bool == true,"GitHub Wide did not affect the synthetic github.com document")
            for denied in [allowed, URL(string:"http://github.com/")!, URL(string:"https://sub.github.com/")!] {
                try await sample(denied)
                try await Task.sleep(for:.milliseconds(280))
                let unrelated = try await view.evaluateJavaScript("document.documentElement.classList.contains('github-wide-enabled')")
                try require(unrelated as? Bool == false,"Named-site rules reached a different site or protocol")
            }
            try library.remove(id:control)
            print("PASS: GitHub Wide injection only on named site")
            // The unmodified action-only declaration is accepted without a hotkey.
            // StoreCommandTests also verifies the measured rectangle itself.
            let active = [
                ("jabopobgcpjmedljpbcaablpmlmfcogm","WhatFont","!!document.getElementById('what-font-ext-container')"),
                ("jcbmcnpepaddcedmjdcmhbekjhbfnlff","Page Ruler","document.documentElement.hasAttribute('rulermode')")
            ]
            for (id,label,indicator) in active {
                let package = try Data(contentsOf:fixtures.appendingPathComponent(id+".crx"))
                print("Checking",label)
                let cancelled = try await library.install(id:id,fetch:{_ in package},isCurrent:{true}) {_ in false}
                try require(!cancelled && library.items.isEmpty && library.controller.extensionContexts.isEmpty)
                let added = try await library.install(id:id,fetch:{_ in package},isCurrent:{true}) {
                    $0.sites.isEmpty && $0.permissions == ["activeTab","scripting","storage"]
                }
                guard added, let ctx = library.controller.extensionContexts.first else {throw TestFailure(description:"Not installed: "+label)}
                try await sample(blocked)
                do {
                    try library.showAction(id:id,from:view,activePage:view)
                    throw TestFailure(description:"Chrome store target exposed")
                } catch ExtensionLimit.access {}
                try await sample(allowed)
                try require(ctx.openTabs.isEmpty && !ctx.hasAccess(to:allowed) && !ctx.hasAccessToPrivateData && ctx.currentPermissionMatchPatterns.isEmpty)
                let original = try await view.evaluateJavaScript(indicator)
                try require(original as? Bool == false,"Injected before click")
                try library.showAction(id:id,from:view,activePage:view)
                guard let tab = library.bridge.tab(for:ctx) else {throw TestFailure(description:"No scoped target")}
                print(label,"gesture",ctx.hasActiveUserGesture(in:tab),"page",ctx.hasAccess(to:allowed,in:tab))
                try require(ctx.hasActiveUserGesture(in:tab) && ctx.hasAccess(to:allowed,in:tab) && !ctx.hasAccess(to:allowed))
                var injected = false
                for _ in 0..<35 {
                    try await Task.sleep(for:.milliseconds(110))
                    injected = (try? await view.evaluateJavaScript(indicator)) as? Bool == true
                    if injected {break}
                }
                print(label,"active",injected,"errors",ctx.errors.map {($0 as NSError).code})
                try require(injected,"No active UI for "+label)
                try await Task.sleep(for:.milliseconds(350))
                _ = try await view.evaluateJavaScript("""
                    (()=>{const h=document.querySelector('h1');for (const type of ['mousemove','click'])
                        h.dispatchEvent(new MouseEvent(type,{bubbles:true,clientX:25,clientY:22}));return true})()
                    """)
                try await Task.sleep(for:.milliseconds(400))
                if CommandLine.arguments.count == 3 {
                    let image = try await view.takeSnapshot(configuration:nil)
                    guard let tiff=image.tiffRepresentation,
                          let png=NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:]) else {
                        throw TestFailure(description:"Could not capture the synthetic document")
                    }
                    try png.write(to:URL(fileURLWithPath:CommandLine.arguments[2]),options:.withoutOverwriting)
                }
                library.updateActiveWebView(nil)
                try require(ctx.openTabs.isEmpty && !ctx.hasActiveUserGesture(in:tab))
                try await sample(allowed)
                let after = try await view.evaluateJavaScript(indicator)
                try require(after as? Bool == false && ctx.openTabs.isEmpty)
                try library.remove(id:id)
                print("PASS:",label,"no auto-injection, real click action, navigation revocation")
            }
        } catch {reportTestFailure(error)}
    }
}
