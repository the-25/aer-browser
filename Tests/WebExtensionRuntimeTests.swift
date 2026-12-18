import AppKit
import WebKit

@main enum WebExtensionRuntimeTests {
    @MainActor static func main() async {
        do {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.accessory)
            guard #available(macOS 15.4, *) else { print("SKIP: WebKit extensions unavailable"); return }
            guard CommandLine.arguments.count == 2 else { throw TestFailure(description:"Use the public Wide GitHub Notebooks CRX3 as the single test argument.") }
            let package = try Data(contentsOf: URL(fileURLWithPath:CommandLine.arguments[1]))
            let id = "epailonghjlgjiofdakmjonkflbhpccm"
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("aer-runtime-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:base) }
            let store = WKWebsiteDataStore.nonPersistent()
            let runtime = ExtensionLibrary(root:base, dataStore:store)
            await runtime.restore()
            try require(runtime.items.isEmpty)
            var observed = false
            let rejected = try await runtime.install(id:id, fetch:{ _ in package }, isCurrent:{true}) { description in
                observed = description.sites == ["https://github.com/*"] && description.permissions.isEmpty
                return false
            }
            try require(observed && !rejected && runtime.items.isEmpty && runtime.controller.extensionContexts.isEmpty,
                        "Declining must not install or execute any code")
            try require(!FileManager.default.fileExists(atPath:base.path), "Cancelling left a receipt or package")
            var current = true
            let stale = try await runtime.install(id:id, fetch:{ _ in current = false; return package }, isCurrent:{current}) { _ in true }
            try require(!stale && runtime.items.isEmpty && runtime.controller.extensionContexts.isEmpty, "Stale detail page")
            let allowed = try await runtime.install(id:id, fetch:{ _ in package }, isCurrent:{true}) { _ in true }
            try require(allowed && runtime.items.count == 1 && runtime.items.first?.enabled == true)
            guard let context = runtime.controller.extensionContexts.first, let github = URL(string:"https://github.com/"),
                  let other = URL(string:"https://example.org/") else { throw TestFailure(description:"No active context") }
            try require(context.hasAccess(to:github) && !context.hasAccess(to:other) && !context.hasAccessToPrivateData,
                        "Access must cover only explicitly approved origins in regular windows")
            try require(context.hasInjectedContent(for:github) && !context.hasInjectedContent(for:other))
            print("PASS: staging, decline, stale origin, exact permission, WebKit context")
            let config = WKWebViewConfiguration()
            config.websiteDataStore = store
            runtime.configure(config)
            let web = WKWebView(frame:NSRect(x:0,y:0,width:600,height:400),configuration:config)
            let window = NSWindow(contentRect:NSRect(x:-5100,y:-5000,width:600,height:400),styleMask:.borderless,backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false; window.contentView=web;window.orderBack(nil)
            defer { window.orderOut(nil); web.stopLoading() }
            // A synthetic document; no GitHub session, cookies, account or network required.
            web.loadHTMLString("<html><body><div id='nb' data-host='https://notebooks.githubusercontent.com' style='width:12px'>fixture</div></body></html>",baseURL:github)
            var ran = false
            for _ in 0..<90 {
                try await Task.sleep(for:.milliseconds(100))
                if let result = try? await web.evaluateJavaScript("document.getElementById('nb')?.style.width") as? String, result == "100%" {
                    ran = true; break
                }
            }
            print("WebKit synthetic injection:",ran)
            try runtime.setEnabled(false, id:id)
            try require(runtime.controller.extensionContexts.isEmpty)
            runtime.shutdown()
            let reopened=ExtensionLibrary(root:base,dataStore:store)
            await reopened.restore()
            try require(reopened.items.count==1 && reopened.items.first?.enabled==false && reopened.controller.extensionContexts.isEmpty)
            try reopened.setEnabled(true,id:id)
            try require(reopened.controller.extensionContexts.count==1)
            reopened.shutdown()
            let final=ExtensionLibrary(root:base,dataStore:store)
            await final.restore()
            try require(final.items.first?.enabled==true && final.controller.extensionContexts.count==1)
            try final.remove(id:id)
            try require(final.items.isEmpty && final.controller.extensionContexts.isEmpty)
            final.shutdown()
            let removed=ExtensionLibrary(root:base,dataStore:store)
            await removed.restore()
            try require(removed.items.isEmpty && removed.controller.extensionContexts.isEmpty)
            removed.shutdown()
            print("PASS: disabled restore, enabled restore, removal")
            try require(ran, "WebKit did not run the approved public content script in the isolated test view")
        } catch { reportTestFailure(error) }
    }
}
