import AppKit
import WebKit

/// Explicit opt-in QA only. Contacts only the public Chrome Web Store and the
/// official Translate popup with the synthetic word "hello". No regular profile.
@main enum StorePopupOnlyTests {
    @MainActor static func main() async {
        do {
            guard #available(macOS 15.4, *) else { return }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aer-translate-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:dir) }
            let store = WKWebsiteDataStore.nonPersistent()
            let lib = ExtensionLibrary(root:dir,dataStore:store)
            defer { lib.shutdown() }
            await lib.restore()
            let id = "aapbdbdomjkkjkaonfhkkikfgjllcleb"
            let data = try await StoreTransfer.download(id:id)
            let cancelled = try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}) { _ in false }
            try require(!cancelled && lib.items.isEmpty && lib.controller.extensionContexts.isEmpty)
            let added = try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}) { item in
                item.toolbarOnly && item.sites.isEmpty && item.permissions == ["contextMenus","storage"]
            }
            guard added, let context = lib.controller.extensionContexts.first else {
                throw TestFailure(description:"Signed Google Translate did not install with popup-only permissions")
            }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = store
            lib.configure(config)
            let page = WKWebView(frame:.init(x:0,y:0,width:600,height:300),configuration:config)
            let site = URL(string:"https://example.org/")!
            page.loadHTMLString("<body><main>Only a local test</main></body>",baseURL:site)
            for _ in 0..<30 {
                try await Task.sleep(for:.milliseconds(100))
                if !page.isLoading && page.url == site { break }
            }
            lib.updateActiveWebView(page)
            try require(page.url == site && lib.bridge.tab(for:context) == nil && !context.hasAccess(to:site))
            try require(!context.hasAccessToAllURLs && !context.hasAccessToAllHosts && !context.hasAccessToPrivateData)
            try require(context.openTabs.isEmpty && context.currentPermissionMatchPatterns.isEmpty)
            try require(context.currentPermissions == [.storage,.contextMenus])
            print("PASS: real store download, cancel, restricted installation, no open tabs or hosts")
            // Model the second user action after closing the consent sheet.
            // This also allows the freshly installed worker to initialise.
            try await Task.sleep(for:.milliseconds(2400))
            guard let action = context.action(for:nil), let popup = action.popupWebView else {
                throw TestFailure(description:"No original popup")
            }
            let win = NSWindow(contentRect:.init(x:-4800,y:-5200,width:450,height:350),styleMask:.borderless,backing:.buffered,defer:false)
            win.contentView = popup
            win.orderBack(nil)
            defer { win.orderOut(nil) }
            var ready = false
            for _ in 0..<420 {
                try await Task.sleep(for:.milliseconds(100))
                if (try? await popup.evaluateJavaScript("document.querySelector('#search-bar div')!=null")) as? Bool == true {
                    let languages = try await popup.callAsyncJavaScript("""
                        const v=await chrome.storage.local.get(['gtxTargetLangList','gtxSourceLangList']);
                        return !!v.gtxTargetLangList && !!v.gtxSourceLangList;
                        """,arguments:[:],in:nil,contentWorld:.page)
                    if languages as? Bool == true {ready=true;break}
                }
            }
            try require(ready,"Google Translate popup or supported languages did not load")
            _ = try await popup.evaluateJavaScript("""
                const field=document.getElementById('text-input');
                field.value='hello';
                field.dispatchEvent(new KeyboardEvent('keypress',{key:'Enter',code:'Enter',bubbles:true,keyCode:13,which:13}));
                """)
            var translation = ""
            for _ in 0..<120 {
                try await Task.sleep(for:.milliseconds(130))
                translation = (try? await popup.evaluateJavaScript("Array.from(document.querySelectorAll('#translation .gtx-body'),e=>e.textContent).join('|')")) as? String ?? ""
                if translation.lowercased().contains("привет") {break}
            }
            print("Translation elements",translation.prefix(80))
            try require(translation.lowercased().contains("привет"),"The real translation did not render in Russian")
            try require(context.openTabs.isEmpty && !context.hasAccess(to:site) && context.currentPermissionMatchPatterns.isEmpty)
            print("PASS: Google Translate actual popup hello → привет; no site or tab permissions")
            try lib.setEnabled(false,id:id)
            try require(lib.controller.extensionContexts.isEmpty)
            try lib.setEnabled(true,id:id)
            try require(lib.controller.extensionContexts.first?.currentPermissions == [.storage,.contextMenus])
            lib.shutdown()
            let restored = ExtensionLibrary(root:dir,dataStore:store)
            defer { restored.shutdown() }
            await restored.restore()
            try require(restored.items.first?.toolbarOnly==true && restored.controller.extensionContexts.first?.currentPermissionMatchPatterns.isEmpty==true)
            try restored.remove(id:id)
            print("PASS: restricted approval survives toggle and restart; removal")
        } catch { reportTestFailure(error) }
    }
}
