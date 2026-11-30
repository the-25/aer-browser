import AppKit
import SwiftUI
import WebKit
import Darwin

@main struct PrivateWindowTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        do {
            guard CommandLine.arguments.count == 2 else { throw TestFailure(description: "Local fixture port required") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-private-windows-" + UUID().uuidString)
            let store = CoreStore(databaseURL: folder.appendingPathComponent("regular.sqlite3"))
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AerAppDelegate(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
            app.delegate = delegate
            let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    do {
                        try await run(delegate, port: CommandLine.arguments[1])
                        try? FileManager.default.removeItem(at: folder)
                        print("PASS: native private windows share only their temporary session, isolate regular data, reset after last close and route external links to regular browsing")
                        RunLoop.main.perform { app.terminate(nil) }
                    } catch { reportTestFailure(error) }
                }
            }
            withExtendedLifetime((delegate, observer)) { app.run() }
            NotificationCenter.default.removeObserver(observer)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func run(_ delegate: AerAppDelegate, port: String) async throws {
        try await wait("Regular model restore") { delegate.model?.needsStorageRecovery == false }
        guard let regular = delegate.model else { throw TestFailure(description: "Regular model missing") }
        let regularWindow = try window(for: regular)
        let url = URL(string: "http://127.0.0.1:\(port)/same-document")!
        regular.navigate(url)
        try await ready(regular)
        try await cookie(regular, value: "regular")
        try await localStorage(regular, value: "regular")
        let regularStore = regular.webView(for: regular.activeID)!.configuration.websiteDataStore
        delegate.newPrivateWindow()
        try require(privateContexts().count == 1, "New Private Window must create a separate native private window")
        let (firstWindow, first) = privateContexts()[0]
        try await wait("Private ready") { !first.needsStorageRecovery }
        try require(first.contentBlocker === regular.contentBlocker, "Private windows must reuse the immutable native rule cache")
        first.navigate(url)
        try await ready(first)
        let privateStore = first.webView(for: first.activeID)!.configuration.websiteDataStore
        try require(!privateStore.isPersistent && privateStore !== regularStore && first.history.isEmpty,
                    "Private windows must use a separate ephemeral website store without history")
        try require(await cookieValue(first) == nil, "Regular cookies must not enter private browsing")
        try require(try await localStorageValue(first) == nil, "Regular local storage must not enter private browsing")
        try await cookie(first, value: "private")
        try await localStorage(first, value: "private")
        delegate.newPrivateWindow()
        let (secondWindow, second) = try privateContexts().first(where: { $0.1 !== first }).unwrap("Second private window missing")
        try await wait("Second private ready") { !second.needsStorageRecovery }
        second.navigate(url)
        try await ready(second)
        try require(second.webView(for: second.activeID)!.configuration.websiteDataStore === privateStore,
                    "Concurrent private windows share one temporary website session")
        let secondCookie = await cookieValue(second)
        let regularCookie = await cookieValue(regular)
        try require(secondCookie == "private" && regularCookie == "regular",
                    "Private cookies must be shared only inside the private session")
        let secondStorage = try await localStorageValue(second)
        let regularStorage = try await localStorageValue(regular)
        try require(secondStorage == "private" && regularStorage == "regular",
                    "Local storage must be shared only inside the matching browsing session")
        secondWindow.makeKeyAndOrderFront(nil)
        try await wait("Private window receives menu actions") { NSApp.keyWindow === secondWindow }
        try require(NSApp.sendAction(NSSelectorFromString("newPage"), to: delegate, from: nil))
        try require(second.pages.count == 2 && regular.pages.count == 1,
                    "New Tab must target the focused private window")
        try require(NSApp.sendAction(NSSelectorFromString("closePage"), to: delegate, from: nil))
        try require(second.pages.count == 1, "Close Tab must target the focused private window")
        let historyAction = NSMenuItem(title: "History", action: NSSelectorFromString("history"), keyEquivalent: "y")
        try require(!delegate.validateMenuItem(historyAction), "Private windows must disable durable history")
        _ = NSApp.sendAction(historyAction.action!, to: delegate, from: nil)
        try require(second.panel == nil, "Disabled history action must not reveal the regular history")
        firstWindow.close()
        let remainingCookie = await cookieValue(second)
        try require(privateContexts().count == 1 && remainingCookie == "private",
                    "Closing one private window must preserve the remaining private session")
        secondWindow.close()
        try require(privateContexts().isEmpty)
        delegate.newPrivateWindow()
        let (thirdWindow, third) = privateContexts()[0]
        try await wait("Third private ready") { !third.needsStorageRecovery }
        third.navigate(url)
        try await ready(third)
        let thirdCookie = await cookieValue(third)
        let thirdStorage = try await localStorageValue(third)
        try require(third.webView(for: third.activeID)!.configuration.websiteDataStore !== privateStore && thirdCookie == nil,
                    "A new private session after the last close must have fresh website data")
        try require(thirdStorage == nil, "The next private session must not inherit local storage")
        regularWindow.close()
        try require(privateContexts().count == 1, "Closing a regular window must preserve private windows")
        delegate.application(NSApp, open: [url])
        try await wait("External link recreates regular window") { delegate.model != nil && delegate.model?.needsStorageRecovery == false }
        try require(delegate.model?.isPrivate == false && third.pages.count == 1,
                    "External links while private is open must target regular browsing")
        thirdWindow.close()
    }

    @MainActor private static func privateContexts() -> [(NSWindow, BrowserModel)] {
        NSApp.windows.compactMap { window in
            guard let host = window.contentView as? NSHostingView<BrowserRootView>, host.rootView.model.isPrivate else { return nil }
            return (window, host.rootView.model)
        }
    }
    @MainActor private static func window(for model: BrowserModel) throws -> NSWindow {
        guard let window = NSApp.windows.first(where: { ($0.contentView as? NSHostingView<BrowserRootView>)?.rootView.model === model }) else {
            throw TestFailure(description: "Native browser window missing")
        }
        return window
    }
    @MainActor private static func cookie(_ model: BrowserModel, value: String) async throws {
        let cookie = HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "aer-private-fixture", .value: value])!
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Cookie view missing") }
        await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
    }
    @MainActor private static func cookieValue(_ model: BrowserModel) async -> String? {
        guard let view = model.webView(for: model.activeID) else { return nil }
        return await view.configuration.websiteDataStore.httpCookieStore.allCookies().first { $0.name == "aer-private-fixture" }?.value
    }
    @MainActor private static func localStorage(_ model: BrowserModel, value: String) async throws {
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Storage view missing") }
        _ = try await view.evaluateJavaScript("localStorage.setItem('aer-private-fixture', '\(value)')")
    }
    @MainActor private static func localStorageValue(_ model: BrowserModel) async throws -> String? {
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Storage view missing") }
        return try await view.evaluateJavaScript("localStorage.getItem('aer-private-fixture')") as? String
    }
    @MainActor private static func ready(_ model: BrowserModel) async throws {
        try await wait("Local private fixture ready") { !model.loading && model.webView(for: model.activeID)?.title == "Same document result" }
    }
    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let self else { throw TestFailure(description: message) }
        return self
    }
}
