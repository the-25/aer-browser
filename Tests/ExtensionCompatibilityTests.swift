import AppKit
import WebKit

@main enum ExtensionCompatibilityTests {
    @MainActor static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        do {
            guard #available(macOS 15.4, *) else { print("SKIP: macOS 15.4 required"); return }
            guard CommandLine.arguments.count == 2 || CommandLine.arguments.count == 3 else {
                throw TestFailure(description:"Supply the folder with the approved public store fixtures.")
            }
            if CommandLine.arguments.count == 3 {
                guard let id = UUID(uuidString:CommandLine.arguments[2]) else { throw TestFailure(description:"Invalid scratch UUID") }
                try await exercise(profileID:id)
                return
            }
            // Release all WebKit processes before cleaning up this fixture's
            // brand-new data store. Never touch an existing owner's profile.
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let bootstrap = WKWebView(frame:.zero,configuration:config)
            defer { bootstrap.stopLoading() }
            let id = UUID()
            let previous = await WKWebsiteDataStore.allDataStoreIdentifiers
            try require(!previous.contains(id))
            let job = Process()
            job.executableURL = Bundle.main.executableURL
            job.arguments = [CommandLine.arguments[1], id.uuidString]
            try job.run()
            while job.isRunning { try await Task.sleep(for:.milliseconds(120)) }
            if await WKWebsiteDataStore.allDataStoreIdentifiers.contains(id) {
                try await WKWebsiteDataStore.remove(forIdentifier:id)
            }
            let after = await WKWebsiteDataStore.allDataStoreIdentifiers
            try require(!after.contains(id) && job.terminationStatus == 0)
            print("PASS: isolated WebKit store removed")
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func exercise(profileID:UUID) async throws {
        do {
            guard #available(macOS 15.4, *) else { return }
            let source = URL(fileURLWithPath:CommandLine.arguments[1], isDirectory:true)
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("aer-compatibility-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:base) }
            let website = WKWebsiteDataStore(forIdentifier:profileID)
            let library = ExtensionLibrary(root:base,dataStore:website)
            defer { library.shutdown() }
            await library.restore()
            let wide = "libfohinhikkelmnjdjafgpfchcckfnl"
            let package = try Data(contentsOf:source.appendingPathComponent(wide+".crx"))
            var reviewed = false
            let cancelled = try await library.install(id:wide,fetch:{_ in package},isCurrent:{true}) { item in
                reviewed = item.sites == ["https://github.com/*"] && item.permissions == ["storage"]
                return false
            }
            try require(!cancelled && reviewed && library.items.isEmpty && library.controller.extensionContexts.isEmpty,
                        "A storage + popup extension should reach native permission review before any code runs")
            let installed = try await library.install(id:wide,fetch:{_ in package},isCurrent:{true}) { _ in true }
            try require(installed && library.items.count == 1)
            guard let context = library.controller.extensionContexts.first else { throw TestFailure(description:"Expected one active context") }
            try require(context.currentPermissions.map(\.rawValue) == ["storage"] && context.hasAccess(to:URL(string:"https://github.com/")!) &&
                    !context.hasAccess(to:URL(string:"https://example.org/")!) && !context.hasAccessToPrivateData)
            print("PASS: GitHub Wide real package, storage, host grant and cancellation")
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = website
            library.configure(cfg)
            let frame = NSRect(x:-5200,y:-5400,width:950,height:690)
            let window = NSWindow(contentRect:frame, styleMask:.borderless, backing:.buffered, defer:false)
            window.isReleasedWhenClosed = false
            let web = WKWebView(frame:CGRect(origin:.zero,size:frame.size),configuration:cfg)
            window.contentView = web
            window.orderBack(nil)
            defer { web.stopLoading(); window.orderOut(nil) }
            let github = URL(string:"https://github.com/")!
            web.loadHTMLString("<html><head></head><body><main style='max-width:800px'>Sample</main></body></html>",baseURL:github)
            for _ in 0..<35 {
                try await Task.sleep(for:.milliseconds(100))
                if !web.isLoading, web.url == github { break }
            }
            library.updateActiveWebView(web)
            guard let tab = library.bridge.tab(for:context), let action = context.action(for:tab),
                  action.presentsPopup else { throw TestFailure(description:"No scoped browser action") }
            print("Active tab count",context.openTabs.count,context.openWindows.count)
            try library.showAction(id:wide,from:web)
            guard let popup = action.popupWebView else { throw TestFailure(description:"No extension popup") }
            var ready = false
            for _ in 0..<45 {
                try await Task.sleep(for:.milliseconds(110))
                if (try? await popup.evaluateJavaScript("document.getElementById('toggle')?.checked")) as? Bool == true { ready = true;break }
            }
            let details = try? await popup.evaluateJavaScript("[typeof chrome,typeof browser,typeof globalThis.chrome?.storage,typeof globalThis.chrome?.tabs,document.getElementById('hint')?.textContent]")
            print("Popup status",ready,details ?? "-")
            try require(ready, "The real extension popup must read its stored default")
            _ = try await popup.evaluateJavaScript("document.getElementById('toggle').click()")
            try await Task.sleep(for:.milliseconds(380))
            let storage = try? await popup.callAsyncJavaScript("return (await chrome.storage.sync.get(null)).githubWideEnabled", arguments:[:], in:nil, contentWorld:.page)
            let tabs = try? await popup.callAsyncJavaScript("return (await chrome.tabs.query({active:true,currentWindow:true})).length", arguments:[:], in:nil, contentWorld:.page)
            let applied = try? await web.evaluateJavaScript("document.documentElement.classList.contains('github-wide-enabled')")
            print("Saved:",storage ?? "-", "active:",tabs ?? "-", "class after off:",applied ?? "-")
            try require(storage as? Bool == false && tabs as? Int == 1 && applied as? Bool == false)
            _ = try await popup.evaluateJavaScript("document.getElementById('toggle').click()")
            try await Task.sleep(for:.milliseconds(350))
            let effective = try await web.evaluateJavaScript("document.documentElement.classList.contains('github-wide-enabled')")
            try require(effective as? Bool == true,"Popup message did not reach content script")
            print("PASS: native popup, sync storage API, scoped tabs.query and sendMessage to synthetic document")
            library.updateActiveWebView(nil)
            try require(context.openTabs.isEmpty && library.bridge.tab(for:context)==nil)
            // A synthetic extension in this isolated WebKit controller exercises
            // activeTab and scripting without granting any public package
            // permission to touch a real account, network site or user tab.
            let own = base.appendingPathComponent("test-scripting")
            try FileManager.default.createDirectory(at:own,withIntermediateDirectories:true)
            try #"{"manifest_version":3,"name":"Local test","description":"Isolated synthetic tab exercise","version":"1.0","action":{"default_popup":"popup.html"},"permissions":["activeTab","scripting"],"host_permissions":["https://github.com/*"]}"#.write(to:own.appendingPathComponent("manifest.json"),atomically:true,encoding:.utf8)
            try "<!doctype html><body>Test</body>".write(to:own.appendingPathComponent("popup.html"),atomically:true,encoding:.utf8)
            let sample = try await WKWebExtension(resourceBaseURL:own)
            let capabilities = try ExtensionPolicy.check(sample)
            try require(capabilities == ["activeTab","scripting"])
            let example = WKWebExtensionContext(for:sample)
            example.hasAccessToPrivateData = false
            for p in sample.requestedPermissions {example.setPermissionStatus(.grantedExplicitly,for:p)}
            for p in sample.allRequestedMatchPatterns {example.setPermissionStatus(.grantedExplicitly,for:p)}
            try library.controller.load(example)
            library.updateActiveWebView(web)
            guard let target = library.bridge.tab(for:example) else {throw TestFailure(description:"No scoped action target")}
            try require(!example.hasActiveUserGesture(in:target))
            try library.bridge.showAction(example,from:web)
            guard let scriptPopup=example.action(for:target)?.popupWebView else {throw TestFailure(description:"No test popup")}
            try await Task.sleep(for:.milliseconds(350))
            let result = try await scriptPopup.callAsyncJavaScript("""
                const [tab] = await browser.tabs.query({active:true,currentWindow:true});
                const [entry] = await browser.scripting.executeScript({target:{tabId:tab.id},func:()=>document.querySelector('main').textContent});
                return entry.result;
                """,arguments:[:],in:nil,contentWorld:.page)
            try require(result as? String == "Sample" && !example.hasAccess(to: URL(string:"https://example.org/")!))
            library.updateActiveWebView(nil)
            try require(!example.hasActiveUserGesture(in:target) && example.openTabs.isEmpty)
            try library.controller.unload(example)
            print("PASS: local synthetic scripting, scoped gesture and tab revocation")
            // All signed fixtures run in one disposable profile without any
            // account or personal pages. The helper never follows website links.
            let candidates = [
                ("inoocdpeofplhbjpdkcacaenaionganf", ["storage"]),
                ("iechckkdnjmdnpbdohhnmojofcbfnemc", ["contextMenus","storage"]),
                ("ojbhpfpfmcjengfkpipogphebmghofgh", ["storage"])
            ]
            for (id, permissions) in candidates {
                let bytes = try Data(contentsOf:source.appendingPathComponent(id+".crx"))
                let before = library.controller.extensionContexts
                let approved = try await library.install(id:id,fetch:{ _ in bytes },isCurrent:{true}) { item in
                    let allowed = Set(["https://github.com/*","https://gist.github.com/*"])
                    return item.permissions == permissions && item.hasWorker && !item.sites.isEmpty && Set(item.sites).isSubset(of:allowed)
                }
                guard approved,let installed = library.controller.extensionContexts.subtracting(before).first else {
                    throw TestFailure(description:"No active background context for " + id)
                }
                let name = library.items.last!.name
                print("Worker loading",name,installed.errors.map { ($0 as NSError).code })
                try await installed.loadBackgroundContent()
                try await Task.sleep(for:.milliseconds(300))
                try require(installed.errors.isEmpty && !installed.hasAccessToPrivateData && !installed.hasAccessToAllURLs)
                library.updateActiveWebView(web)
                guard let target = library.bridge.tab(for:installed), let action = installed.action(for:target) else {
                    throw TestFailure(description:"No eligible active tab for " + id)
                }
                try library.showAction(id:id,from:web)
                guard let child = action.popupWebView else { throw TestFailure(description:"No popup for " + id) }
                try await Task.sleep(for:.milliseconds(500))
                let ready = (try? await child.evaluateJavaScript("document.readyState")) as? String
                let populated = (try? await child.evaluateJavaScript("document.body.innerText.length")) as? Int
                let apiStatus = try? await child.evaluateJavaScript("[typeof chrome.contextMenus,typeof chrome.menus,typeof chrome.storage,typeof chrome.scripting]")
                if permissions.contains("contextMenus") {
                    try require((apiStatus as? [String])?.first == "object")
                }
                print("Worker and popup", name,ready ?? "-",populated ?? 0,"native menu entries",library.menuItems(id:id).count)
                try require(ready == "complete" && (populated ?? 0)>0)
                if installed.optionsPageURL != nil {
                    try library.showAction(id:id,from:web,options:true)
                    try await Task.sleep(for:.milliseconds(550))
                    @MainActor func findOptions(_ root:NSView?) -> WKWebView? {
                        if let view = root as? WKWebView,view.url == installed.optionsPageURL {return view}
                        for child in root?.subviews ?? [] { if let match=findOptions(child) {return match} }
                        return nil
                    }
                    guard let options = NSApp.windows.compactMap({findOptions($0.contentView)}).first else {
                        throw TestFailure(description:"Extension options view not found")
                    }
                    let optionCount = try await options.evaluateJavaScript("document.querySelectorAll('input,button').length")
                    print("Options controls",optionCount as Any)
                    try require((optionCount as? Int ?? 0)>0)
                }
                library.updateActiveWebView(nil)
                try library.remove(id:id)
            }
            print("PASS: three native workers, real popup content, local options controls")
            // Reject broader, signed packages without even showing consent.
            for unsupportedID in ["hgcjfbkghfhfghonolkjibcllhmfdhad","hohnneiphpemlbhmiiipkfjnfhmnobpo"] {
                let bytes = try Data(contentsOf:source.appendingPathComponent(unsupportedID+".crx"))
                var sawReview = false
                do {
                    _ = try await library.install(id:unsupportedID,fetch:{_ in bytes},isCurrent:{true}) { _ in sawReview=true; return false }
                    throw TestFailure(description:"Broad access reached review")
                } catch ExtensionLimit.access { } catch ExtensionLimit.optional { }
                try require(!sawReview && library.items.count == 1)
            }
            print("PASS: no broad or optional signed extension permissions")
            // A new-tab click can open the popup to configure preferences, but
            // there is no active web view to read or manipulate.
            try library.showAction(id:wide,from:web)
            try await Task.sleep(for:.milliseconds(360))
            guard let homePopup=context.action(for:nil)?.popupWebView else { throw TestFailure(description:"No public popup on home tab") }
            let none = try await homePopup.callAsyncJavaScript("return (await chrome.tabs.query({active:true,currentWindow:true})).length",arguments:[:],in:nil,contentWorld:.page)
            try require(none as? Int == 0)
            _ = try await homePopup.callAsyncJavaScript("await chrome.storage.sync.set({githubWideEnabled:false}); return true",arguments:[:],in:nil,contentWorld:.page)
            library.shutdown()
            let reopened = ExtensionLibrary(root:base,dataStore:website)
            await reopened.restore()
            guard let previously = reopened.controller.extensionContexts.first else { throw TestFailure(description:"No saved extension") }
            try reopened.showAction(id:wide,from:web)
            try await Task.sleep(for:.milliseconds(560))
            let stored = try await previously.action(for:nil)?.popupWebView?.callAsyncJavaScript("return (await chrome.storage.sync.get(null)).githubWideEnabled",arguments:[:],in:nil,contentWorld:.page)
            print("Restored via storage.sync",stored as Any)
            try require(stored as? Bool == false,"Approved extension lost its saved preference")
            try reopened.remove(id:wide)
            reopened.shutdown()
            print("PASS: blank-tab access stays empty and approved local storage survives reopening")
        }
    }
}
