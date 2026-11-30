import AppKit
import Foundation
import WebKit

@main struct TabSleepActivityTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await run()
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
            throw TestFailure(description: "A local tab sleep fixture port is required")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-sleep-activity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3")), websiteDataStore: .nonPersistent())
        let page = WebPage(id: model.activeID, model: model, websiteDataStore: .nonPersistent())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [], backing: .buffered, defer: false)
        window.contentView = page.webView
        defer { page.stop() }
        try require(await page.sleepSnapshot() == nil, "An uninitialized document must stay awake")
        let clean = URL(string: "http://127.0.0.1:\(port)/clean")!
        page.load(clean)
        try require(await page.sleepSnapshot() == nil, "A provisional navigation must stay awake")
        try await ready(page)
        _ = try await page.webView.evaluateJavaScript("window.scrollTo(0, 360)")
        let snapshot = await page.sleepSnapshot()
        try require(snapshot?.url == clean && abs((snapshot?.scrollPosition.y ?? -1) - 360) < 1,
                    "A quiet, fully loaded document must produce its real address and scroll position")
        try require(snapshot.map { page.isCurrentSleepSnapshot($0) } == true, "The inspected document must be current before any navigation")

        _ = try await page.webView.evaluateJavaScript("document.querySelector('input').value = 'Unsent draft'; document.querySelector('input').dispatchEvent(new Event('input', {bubbles: true}))")
        try require(await page.sleepSnapshot() == nil, "An unsent input must never be discarded")
        page.load(clean); try await ready(page)
        _ = try await page.webView.evaluateJavaScript("document.querySelector('textarea').value = 'Programmatic draft'")
        try require(await page.sleepSnapshot() == nil, "Modified form values must be protected even without an input event")
        page.load(clean); try await ready(page)
        _ = try await page.webView.evaluateJavaScript("document.querySelector('[contenteditable]').dispatchEvent(new Event('beforeinput', {bubbles: true}))")
        try require(await page.sleepSnapshot() == nil, "A contenteditable draft must stay awake")
        page.load(clean); try await ready(page)
        _ = try await page.webView.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend', '<iframe src=\"/clean\"></iframe>')")
        try require(await page.sleepSnapshot() == nil, "A document containing uninspected child frames must stay awake")
        page.load(clean); try await ready(page)
        try require(await page.sleepSnapshot() != nil, "A fresh GET document must reset old form and frame guards")
        _ = try await page.webView.callAsyncJavaScript("""
            const player = document.createElement('audio');
            player.src = '/silence.wav'; player.muted = true; player.loop = true;
            document.body.append(player);
            await Promise.race([player.play(), new Promise((_, reject) => setTimeout(() => reject(new Error('Muted playback did not start')), 2000))]);
            return true;
            """, arguments: [:], in: nil, contentWorld: .page)
        try require(await page.sleepSnapshot() == nil, "A playing media document must never be discarded")
        _ = try await page.webView.evaluateJavaScript("document.querySelector('audio').pause()")
        try require(await page.sleepSnapshot() == nil, "A retained media session stays protected even when WebKit reports paused, which may mask another playing session")

        let state = page.webView.interactionState
        let restored = WebPage(id: model.activeID, model: model, websiteDataStore: .nonPersistent())
        defer { restored.stop() }
        window.contentView = restored.webView
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        restored.webView.layoutSubtreeIfNeeded()
        try require(restored.webView.bounds.width > 0 && restored.webView.bounds.height > 0,
                    "The wake fixture must mount the restored document in a real viewport before testing scroll")
        restored.webView.interactionState = state
        let scheduledURL = restored.webView.url?.absoluteString ?? "nil"
        restored.restoreScrollPosition(CGPoint(x: 0, y: 540))
        try await ready(restored)
        let scrollDeadline = ContinuousClock.now + .seconds(2)
        var restoredY = -1.0
        var stableSince: ContinuousClock.Instant?
        var restoredStably = false
        repeat {
            restoredY = try await restored.webView.evaluateJavaScript("window.scrollY") as? Double ?? -1
            if abs(restoredY - 540) < 1 {
                let now = ContinuousClock.now
                if stableSince == nil { stableSince = now }
                if let stableSince, now - stableSince >= .milliseconds(200) {
                    restoredStably = true
                    break
                }
            } else {
                stableSince = nil
            }
            try await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < scrollDeadline
        try require(restoredStably, "Waking an evicted native document must restore its captured scroll position continuously for 200 ms; scheduledURL=\(scheduledURL), finalURL=\(restored.webView.url?.absoluteString ?? "nil"), frame=\(restored.webView.frame), scroll=\(restoredY)")

        restored.restoreScrollPosition(CGPoint(x: 0, y: 800))
        _ = try await restored.webView.evaluateJavaScript("window.dispatchEvent(new KeyboardEvent('keydown')); window.scrollTo(0, 225)")
        try await Task.sleep(for: .milliseconds(200))
        let userPosition = try await restored.webView.evaluateJavaScript("window.scrollY") as? Double ?? -1
        try require(abs(userPosition - 225) < 1,
                    "A pending wake restoration must not override input after the user starts interacting")

        var request = URLRequest(url: clean)
        request.httpMethod = "POST"; request.httpBody = Data("draft=important".utf8)
        page.webView.load(request); try await ready(page)
        try require(await page.sleepSnapshot() == nil, "A POST result cannot be safely restored as a GET")
        page.load(clean); try await ready(page)
        try require(snapshot.map { page.isCurrentSleepSnapshot($0) } == false,
                    "An old inspection must be invalid after returning to the same URL")
        page.stop()
        try require(await page.sleepSnapshot() == nil, "Stopped pages must not produce a stale discard snapshot")
        print("PASS: WebPage sleep safety for readiness, real scroll/wake, edited forms, media, frames, POST documents and teardown")
    }

    @MainActor private static func ready(_ page: WebPage) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while (page.webView.isLoading || page.webView.title != "Sleep fixture"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        try require(!page.webView.isLoading && page.webView.title == "Sleep fixture", "Local sleep fixture did not finish loading")
    }
}
