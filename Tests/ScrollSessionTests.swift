import AppKit
import Foundation
import WebKit

@main struct ScrollSessionTests {
    @MainActor static func main() async {
        do { try await run(); print("PASS: durable per-page scroll, lazy/split/private restoration and navigation isolation") }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else { throw TestFailure(description: "Expected loopback port") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-scroll-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = URL(string: "http://127.0.0.1:\(port)/first")!
        let store = CoreStore(databaseURL: folder.appendingPathComponent("session.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        var preferences = model.preferences
        preferences.appearance.showReadingProgress = true
        model.updatePreferences(preferences)
        let firstID = model.activeID
        model.navigate(url)
        let first = try view(model, id: firstID)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = first
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil) }
        try await ready(first)
        var darkPreferences = model.preferences
        model.updateWebAppearance(effectiveDark: true)
        darkPreferences.appearance.darkenLightPages = true
        model.updatePreferences(darkPreferences)
        try await wait("A light page receives the darkening style") {
            (try? await first.evaluateJavaScript("document.querySelectorAll('style[data-aer-darken-light-pages]').length")) as? Int == 1
        }
        let darkURL = url.deletingLastPathComponent().appendingPathComponent("dark")
        model.navigate(darkURL)
        try await wait("A page with a dark background is left unchanged") {
            guard first.url == darkURL, !first.isLoading, !model.loading else { return false }
            return (try? await first.evaluateJavaScript("""
                location.pathname === '/dark' && document.readyState === 'complete'
                    && getComputedStyle(document.body).backgroundColor === 'rgb(20, 20, 20)'
                    && getComputedStyle(document.documentElement).filter === 'none'
                    && !document.querySelector('style[data-aer-darken-light-pages]')
                """)) as? Bool == true
        }
        model.navigate(url)
        try await wait("Returning to a light page restores darkening") {
            guard first.url == url, !first.isLoading, !model.loading else { return false }
            return (try? await first.evaluateJavaScript("""
                location.pathname === '/first' && document.readyState === 'complete'
                    && document.querySelectorAll('style[data-aer-darken-light-pages]').length === 1
                    && getComputedStyle(document.documentElement).filter !== 'none'
                """)) as? Bool == true
        }
        darkPreferences.appearance.darkenLightPages = false
        model.updatePreferences(darkPreferences)
        try await wait("Disabling darkening restores the page") {
            (try? await first.evaluateJavaScript("document.querySelectorAll('style[data-aer-darken-light-pages]').length")) as? Int == 0
        }
        try require(model.webView(for: firstID) === first, "Changing page appearance must retain the live WebView")
        _ = try await first.evaluateJavaScript("window.scrollTo(120, 1400)")
        try await wait("First page actually scrolled") { (try? await first.evaluateJavaScript("window.scrollY")) as? Double == 1400 }
        let expectedProgress = try await first.evaluateJavaScript(
            "scrollY / (document.scrollingElement.scrollHeight - document.scrollingElement.clientHeight)"
        ) as? Double
        try await wait("The active tab must receive the actual page reading progress") {
            guard let actual = model.activeReadingProgress, let expectedProgress else { return false }
            return abs(actual - expectedProgress) < 0.01 && actual > 0 && actual < 1
        }
        // Captures the missing production observer/persistence behavior, using
        // encoded real model records so this test also runs against old models.
        try await wait("Ordinary page must retain scroll coordinates in session metadata") {
            guard let page = model.pages.first(where: { $0.id == firstID }),
                  let bytes = try? JSONEncoder().encode(page),
                  let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let scroll = object["scrollPosition"] as? [String: Double] else { return false }
            return scroll["x"] == 120 && scroll["y"] == 1400
        }
        model.newPage()
        try require(model.activeReadingProgress == nil, "A new tab must not inherit another page's progress")
        let secondID = model.activeID
        model.navigate(url.deletingLastPathComponent().appendingPathComponent("second"))
        let second = try view(model, id: secondID)
        window.contentView = second
        try await ready(second)
        _ = try await second.evaluateJavaScript("window.scrollTo(40, 2800)")
        await model.prepareSessionForClosing()
        model.shutdown()
        _ = try await store.execute(["op": "snapshot"])

        let restored = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("session.sqlite3")), websiteDataStore: .nonPersistent())
        await restored.restore()
        defer { restored.shutdown() }
        try require(restored.pageResourceState(firstID) == .unloaded, "Restoring position must not eagerly load a background tab")
        let restoredSecond = try view(restored, id: secondID)
        window.contentView = restoredSecond
        try await ready(restoredSecond)
        try await wait("Active page restores its own scroll after a fresh model") { (try? await restoredSecond.evaluateJavaScript("window.scrollY")) as? Double == 2800 }
        restored.activatePage(firstID)
        let restoredFirst = try view(restored, id: firstID)
        window.contentView = restoredFirst
        try await ready(restoredFirst)
        try await wait("Lazy page restores only when selected") { (try? await restoredFirst.evaluateJavaScript("window.scrollY")) as? Double == 1400 }
        try require(restored.placePage(secondID, on: .right, fraction: 0.5), "Create retained split for per-pane restoration")
        try require(restored.webView(for: firstID) === restoredFirst && restored.webView(for: secondID) === restoredSecond,
                    "Splitting must retain documents and their restored positions")

        // A pending restore must yield to pointer/keyboard activity in the new
        // document instead of fighting the reader's first scroll.
        let interrupted = WebPage(id: "interrupted", model: restored, websiteDataStore: .nonPersistent())
        interrupted.webView.frame = NSRect(x: 0, y: 0, width: 760, height: 540)
        interrupted.load(url)
        window.contentView = interrupted.webView
        try await ready(interrupted.webView)
        _ = try await interrupted.webView.evaluateJavaScript("window.dispatchEvent(new Event('wheel')); window.scrollTo(0, 500)")
        interrupted.restoreScrollPosition(CGPoint(x: 0, y: 1400), for: url)
        try await Task.sleep(for: .milliseconds(250))
        try require((try await interrupted.webView.evaluateJavaScript("window.scrollY")) as? Double == 500,
                    "Restoration must yield once the user interacts with the document")
        interrupted.stop()

        let replaced = WebPage(id: "replaced", model: restored, websiteDataStore: .nonPersistent())
        replaced.webView.frame = NSRect(x: 0, y: 0, width: 760, height: 540)
        let replacedURL = url.deletingLastPathComponent().appendingPathComponent("replace")
        replaced.load(replacedURL)
        replaced.restoreScrollPosition(CGPoint(x: 0, y: 1400), for: replacedURL)
        window.contentView = replaced.webView
        try await wait("Same-URL replacement document finishes") {
            guard !replaced.webView.isLoading else { return false }
            return (try? await replaced.webView.evaluateJavaScript("window.replacedReady")) as? Bool == true
        }
        try await Task.sleep(for: .milliseconds(250))
        try require((try await replaced.webView.evaluateJavaScript("window.scrollY")) as? Double == 0,
                    "A superseding same-URL navigation must cancel the old document's pending position")
        replaced.stop()

        restored.navigate(url.deletingLastPathComponent().appendingPathComponent("replacement"))
        try await ready(restoredFirst)
        try require((try await restoredFirst.evaluateJavaScript("window.scrollY")) as? Double == 0,
                    "A new destination must not inherit the previous page position")

        let privateStore = CoreStore(inMemory: ())
        let privateModel = BrowserModel(store: privateStore, websiteDataStore: .nonPersistent(), isPrivate: true)
        await privateModel.restore()
        privateModel.navigate(url)
        let privateView = try view(privateModel, id: privateModel.activeID)
        window.contentView = privateView
        try await ready(privateView)
        _ = try await privateView.evaluateJavaScript("window.scrollTo(0, 1900)")
        try await Task.sleep(for: .milliseconds(450))
        privateModel.shutdown()
        let privateSnapshot = try await privateStore.execute(["op": "snapshot"])
        try require(privateSnapshot.pages.isEmpty, "Private scroll and tabs must never write session data")

        window.contentView = restoredFirst
        _ = try await restoredFirst.evaluateJavaScript("window.scrollTo(20,1100)")
        await restored.prepareSessionForClosing()
        restored.shutdown()
        let splitRestored = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("session.sqlite3")), websiteDataStore: .nonPersistent())
        await splitRestored.restore()
        defer { splitRestored.shutdown() }
        try require(Set(splitRestored.visiblePageIDs) == Set([firstID, secondID]), "A saved split must restore both existing members")
        let container = NSView(frame: window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 760, height: 540))
        window.contentView = container
        for (index, id) in [firstID, secondID].enumerated() {
            let child = try view(splitRestored, id: id)
            child.frame = NSRect(x: index * 380, y: 0, width: 380, height: 540)
            container.addSubview(child)
        }
        let splitFirst = try view(splitRestored, id: firstID)
        let splitSecond = try view(splitRestored, id: secondID)
        try await ready(splitFirst)
        try await ready(splitSecond)
        try await wait("Each saved split pane restores its independent position") {
            let firstY = (try? await splitFirst.evaluateJavaScript("window.scrollY")) as? Double
            let secondY = (try? await splitSecond.evaluateJavaScript("window.scrollY")) as? Double
            return firstY == 1100 && secondY == 2800
        }
    }

    @MainActor static func view(_ model: BrowserModel, id: String) throws -> WKWebView {
        guard let view = model.webView(for: id) else { throw TestFailure(description: "Expected live fixture page") }
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 540)
        return view
    }

    @MainActor static func ready(_ view: WKWebView) async throws {
        try await wait("Fixture load") {
            guard !view.isLoading else { return false }
            return (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete"
        }
    }

    @MainActor static func wait(_ message: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw TestFailure(description: message)
    }
}
