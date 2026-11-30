import AppKit
import WebKit

@main enum TabMemoryTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = MemoryTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try checkMemoryCopy()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-memory-model-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("memory.sqlite3")),
                                     websiteDataStore: .nonPersistent())
            await model.restore()
            defer { model.shutdown() }
            model.pages = [PageRecord(id: "live", title: "Memory fixture", url: "about:blank"),
                           PageRecord(id: "lazy", title: "Lazy", url: "https://lazy.invalid")]
            model.activeID = "live"
            var view = model.webView(for: "live")
            guard let loadingView = view else { throw TestFailure(description: "The memory fixture needs a live page") }
            let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 700, height: 450),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = loadingView
            window.orderFront(nil)
            defer { window.contentView = nil; window.orderOut(nil); window.close() }
            loadingView.loadHTMLString("<html><head><title>Memory model fixture</title></head><body>Memory fixture</body></html>", baseURL: nil)
            let deadline = ContinuousClock.now + .seconds(12)
            while (loadingView.title != "Memory model fixture" || loadingView.isLoading), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try require(loadingView.title == "Memory model fixture" && !loadingView.isLoading)
            guard let before = model.pageMemorySample("live") else {
                throw TestFailure(description: "A loaded model page must report its real main-renderer memory")
            }
            try require(before.processID == TabMemoryReader.processIdentifier(of: loadingView) && before.bytes > 0,
                        "Model memory must come from this page's native process")
            loadingView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            let openerID = model.activeID
            _ = try await loadingView.evaluateJavaScript("const p=window.open('about:blank'); p.document.write('<title>Shared memory fixture</title>'); p.document.close(); true")
            let popupDeadline = ContinuousClock.now + .seconds(8)
            while model.activeID == openerID && ContinuousClock.now < popupDeadline { try await Task.sleep(for: .milliseconds(20)) }
            let popupID = model.activeID
            guard popupID != openerID, let popup = model.webView(for: popupID) else { throw TestFailure(description: "The related-process fixture must open a native popup") }
            let processDeadline = ContinuousClock.now + .seconds(8)
            while TabMemoryReader.processIdentifier(of: popup) == nil && ContinuousClock.now < processDeadline { try await Task.sleep(for: .milliseconds(20)) }
            let sharedOpener = model.pageMemorySample(openerID)
            let sharedPopup = model.pageMemorySample(popupID)
            try require(sharedOpener?.processID == sharedPopup?.processID && sharedOpener?.isShared == true && sharedPopup?.isShared == true,
                        "Related same-origin views must mark their actual shared renderer footprint rather than present independent usage")
            model.closePage(popupID)
            try require(model.pageMemorySample(openerID)?.isShared == false, "Closing the other live view must clear shared-process status")
            let monitor = TabMemoryMonitor()
            monitor.watch("live", in: model)
            try require(monitor.sample?.processID == before.processID, "Hover must measure its page immediately")
            let count = model.livePageCount
            try require(model.pageMemorySample("lazy") == nil && model.pageMemorySample("missing") == nil && model.livePageCount == count,
                        "Reading memory must never instantiate or wake an unvisited tab")
            _ = try await loadingView.evaluateJavaScript("window.__memoryFixture = new Uint8Array(64 * 1024 * 1024); for(let i=0;i<__memoryFixture.length;i+=4096)__memoryFixture[i]=1; true")
            var grown = model.pageMemorySample("live")
            let growthDeadline = ContinuousClock.now + .seconds(5)
            while (grown?.bytes ?? 0) < before.bytes + 24 * 1024 * 1024, ContinuousClock.now < growthDeadline {
                try await Task.sleep(for: .milliseconds(40))
                grown = model.pageMemorySample("live")
            }
            try require((grown?.bytes ?? 0) >= before.bytes + 24 * 1024 * 1024,
                        "Current memory must respond to a resident 64 MiB page allocation instead of staying cached")
            let monitorDeadline = ContinuousClock.now + .seconds(3)
            while (monitor.sample?.bytes ?? 0) < before.bytes + 24 * 1024 * 1024, ContinuousClock.now < monitorDeadline {
                try await Task.sleep(for: .milliseconds(40))
            }
            try require((monitor.sample?.bytes ?? 0) >= before.bytes + 24 * 1024 * 1024, "Visible hover must refresh the live process value")
            monitor.watch("lazy", in: model)
            try require(monitor.sample == nil && model.livePageCount == count, "Switching hover to a lazy tab must clear the previous number without waking it")
            monitor.watch("live", in: model)
            monitor.stop()
            try await Task.sleep(for: .milliseconds(1100))
            try require(monitor.sample == nil && monitor.pageID == nil, "A dismissed card's cancelled refresh must never publish an old sample")
            monitor.watch("live", in: model)
            print("MEASURED: renderer pid=\(before.processID), baseline=\(before.bytes), after64MiB=\(grown?.bytes ?? 0)")
            window.contentView = nil
            model.newPage() // Keep a blank selected so closing does not legitimately activate the lazy tab.
            model.closePage("live")
            view = nil
            try require(model.pageMemorySample("live") == nil && model.livePageCount == 0,
                        "Closed pages must have no stale memory number or retained live page")
            try await Task.sleep(for: .milliseconds(1100))
            try require(monitor.sample == nil && monitor.pageID == nil, "Closing the sampled page must clear the card's value and stop observation")
            model.shutdown()
            try require(model.pageMemorySample("lazy") == nil, "Shutdown must invalidate all samples")
            print("PASS: model memory follows actual allocation and never wakes lazy or closed tabs")
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }
    @MainActor private static func checkMemoryCopy() throws {
        let page = PageRecord(id: "page", title: "Page", url: "https://example.test")
        let measured = TabMemorySample(processID: 1, bytes: 180_000_000, isShared: false)
        AerL10n.language = "en"
        let info = TabHoverInfo(page: page, state: .loaded, memory: measured)
        try require(info.memoryText == "≈ 180 MB" && info.sharedMemoryLabel == nil)
        let shared = TabHoverInfo(page: page, state: .loaded, memory: TabMemorySample(processID: 2, bytes: 1_400_000_000, isShared: true))
        try require(shared.memoryText == "≈ 1.4 GB" && shared.sharedMemoryLabel == "Shared")
        for state: TabResourceState in [.sleeping, .unloaded, .empty] {
            try require(TabHoverInfo(page: page, state: state, memory: measured).memoryText == nil,
                        "Released or unvisited tabs must never display a stale number")
        }
        try require(TabHoverInfo(page: page, state: .loaded).memoryText == nil,
                    "An unavailable reading must omit the number instead of inventing zero memory")
        AerL10n.language = "ru"
        try require(info.memoryText == "≈ 180 МБ" && shared.memoryText == "≈ 1,4 ГБ" && shared.sharedMemoryLabel == "Общая")
        AerL10n.language = "en"
    }
}

@MainActor private final class MemoryTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await TabMemoryTests.runChecks() } }
}
