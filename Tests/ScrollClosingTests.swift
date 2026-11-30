import AppKit
import Foundation
import SwiftUI
import WebKit

/// Exercise the production window delegate and asynchronous application quit,
/// including the last scroll that has not reached the throttled observer yet.
@main enum ScrollClosingTests {
    @MainActor final class State {
        var expectedPage: (id: String, url: String)?
        var closeVerified = false
    }

    @MainActor static func main() {
        setbuf(stdout, nil)
        do {
            guard CommandLine.arguments.count == 5,
                  let port = Int(CommandLine.arguments[1]),
                  ["close", "quit"].contains(CommandLine.arguments[2]),
                  let base = URL(string: "http://127.0.0.1:\(port)") else {
                throw TestFailure(description: "Expected loopback port, close/quit mode, database path and verification path")
            }
            let mode = CommandLine.arguments[2]
            let database = URL(fileURLWithPath: CommandLine.arguments[3])
            let verification = URL(fileURLWithPath: CommandLine.arguments[4])
            let store = CoreStore(databaseURL: database)
            let delegate = AerAppDelegate(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
            let app = NSApplication.shared
            let state = State()
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            let termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: app, queue: .main) { _ in
                MainActor.assumeIsolated {
                    do {
                        if mode == "quit" {
                            guard let expected = state.expectedPage else { throw TestFailure(description: "Application quit before the final-scroll fixture was ready") }
                            // willTerminate is sent only after the delegate has
                            // replied to AppKit following its storage flush.
                            try verify(try synchronousSnapshot(database), id: expected.id, url: expected.url)
                        } else {
                            try require(state.closeVerified, "Ordinary window must close and persist before application termination")
                        }
                        try Data("verified".utf8).write(to: verification)
                        print("PASS: immediate scroll survives real \(mode == "close" ? "ordinary-window close" : "application quit")")
                    } catch { reportTestFailure(error) }
                }
            }
            let launched = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: app, queue: .main) { _ in
                Task { @MainActor in
                    do { try await run(delegate, store: store, base: base, mode: mode, state: state) }
                    catch { reportTestFailure(error) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
                reportTestFailure(TestFailure(description: "Native \(mode) fixture did not complete"))
            }
            withExtendedLifetime((delegate, state, launched, termination)) { app.run() }
            throw TestFailure(description: "Application stopped without completing native termination")
        } catch { reportTestFailure(error) }
    }

    @MainActor static func run(_ delegate: AerAppDelegate, store: CoreStore, base: URL, mode: String, state: State) async throws {
        try await wait("Ordinary browser restore") { delegate.model?.needsStorageRecovery == false }
        guard let model = delegate.model, let window = browserWindow(model) else { throw TestFailure(description: "Expected production ordinary browser window") }
        let url = base.appendingPathComponent("closing-\(mode)")
        model.navigate(url)
        let id = model.activeID
        guard let view = model.webView(for: id) else { throw TestFailure(description: "Expected live local fixture document") }
        try await wait("Local document load") {
            !view.isLoading && view.url == url && view.title == "Scroll fixture"
        }
        // Let didFinish and the isolated document-ready handshake settle before
        // testing the separate final-capture path.
        try await Task.sleep(for: .milliseconds(250))
        if mode == "close" {
            // A real private window keeps AppKit running while the ordinary
            // window's asynchronous close and durable session are inspected.
            delegate.newPrivateWindow()
            try await wait("Private keeper window restore") {
                NSApp.windows.contains { candidate in
                    guard let keeper = (candidate.contentView as? NSHostingView<BrowserRootView>)?.rootView.model else { return false }
                    return keeper.isPrivate && !keeper.needsStorageRecovery
                }
            }
        }
        let sampled = try await view.evaluateJavaScript("window.scrollTo(120, 2460); ({x:scrollX,y:scrollY})") as? [String: Double]
        try require(sampled?["x"] == 120 && sampled?["y"] == 2460, "Fixture must actually scroll both axes")
        try require(model.pages.first(where: { $0.id == id })?.scrollPosition != PageScrollPosition(x: 120, y: 2460),
                    "Fixture must close before the throttled scroll observer receives the final position")
        state.expectedPage = (id, url.absoluteString)
        if mode == "quit" {
            RunLoop.main.perform { NSApp.terminate(nil) }
            return
        }
        // Do not call prepareSessionForClosing from the fixture: the ordinary
        // NSWindow close route itself must arrange the final sample.
        window.performClose(nil)
        try await wait("Ordinary close completes through its real delegate") {
            delegate.model == nil && window.contentView == nil && window.delegate == nil
        }
        let snapshot = try await store.execute(["op": "snapshot"])
        try verify(snapshot, id: id, url: url.absoluteString)
        state.closeVerified = true
        RunLoop.main.perform { NSApp.terminate(nil) }
    }

    static func verify(_ snapshot: Snapshot, id: String, url: String) throws {
        guard let page = snapshot.pages.first(where: { $0.id == id }) else { throw TestFailure(description: "Closed ordinary page must remain in the durable session") }
        try require(page.url == url && page.scrollPosition == PageScrollPosition(x: 120, y: 2460),
                    "Real lifecycle callback must persist the final document's x/y before stopping WebKit; got \(String(describing: page.scrollPosition))")
        try require(snapshot.pages.count == 1, "Private keeper window must not enter the ordinary durable session")
    }

    /// A fresh synchronous core connection checks committed storage while
    /// AppKit is already delivering its final termination notification.
    static func synchronousSnapshot(_ database: URL) throws -> Snapshot {
        let path = Data(database.path.utf8)
        guard let handle = path.withUnsafeBytes({ aer_core_open($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) else {
            throw TestFailure(description: "Could not reopen disposable session at termination")
        }
        defer { aer_core_close(handle) }
        let command = Data(#"{"op":"snapshot"}"#.utf8)
        let buffer = command.withUnsafeBytes { aer_core_call(handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        defer { aer_core_buffer_free(buffer) }
        guard let bytes = buffer.data, buffer.len > 0 else { throw TestFailure(description: "Termination snapshot returned no data") }
        struct Envelope: Decodable { var ok: Bool; var data: Snapshot?; var error: String? }
        let response = try JSONDecoder().decode(Envelope.self, from: Data(bytes: bytes, count: buffer.len))
        guard response.ok, let snapshot = response.data else { throw TestFailure(description: response.error ?? "Termination snapshot failed") }
        return snapshot
    }

    @MainActor static func browserWindow(_ model: BrowserModel) -> NSWindow? {
        NSApp.windows.first { ($0.contentView as? NSHostingView<BrowserRootView>)?.rootView.model === model }
    }

    @MainActor static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }
}
