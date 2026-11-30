import AppKit
import Foundation
import SwiftUI
import WebKit

/// Interactive, disposable end-to-end UI probe. No synthesized GUI input runs
/// alongside CUA. The observer checks only local fake credentials in memory.
@main enum PasswordFlowProbe {
    @MainActor private static var timeout: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        let vault = InMemoryPasswordStore()
        let delegate = AerAppDelegate(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                      automaticallyShowWelcome: false, passwordStore: vault)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let timer = Timer(timeInterval: 300, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Password UI probe exceeded its deadline"))
        }
        timeout = timer
        RunLoop.main.add(timer, forMode: .common)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                              object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]),
                          let url = URL(string: "http://127.0.0.1:\(port)/standard"),
                          let origin = PasswordOrigin(url: url) else { throw TestFailure(description: "Expected local fixture port") }
                    try await wait("temporary model restoration") { delegate.model?.needsStorageRecovery == false }
                    guard let model = delegate.model else { throw TestFailure(description: "Missing temporary model") }
                    model.openExternalURLs([url])
                    try await wait("local login page") { model.activePage?.url == url.absoluteString && !model.loading }
                    print("READY: type qa-user and qa-password in the local form, then Sign in; choose Save in aer")
                    try await wait("explicit Save through the UI") {
                        (try? await vault.list(origin: origin).count) == 1
                    }
                    print("PASS: real Save button stored one local test account")
                    guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Missing live form") }
                    view.reload()
                    try await wait("reloaded empty form") {
                        guard !view.isLoading else { return false }
                        return (try? await view.evaluateJavaScript("document.getElementById('username')?.value === '' && document.getElementById('password')?.value === ''")) as? Bool == true
                    }
                    print("READY: click the username field and choose qa-user in aer's saved-login card")
                    try await wait("explicit account fill through the UI") {
                        (try? await view.evaluateJavaScript("document.getElementById('username')?.value === 'qa-user' && document.getElementById('password')?.value === 'qa-password' && window.submissions === 0")) as? Bool == true
                    }
                    print("PASS: real account choice filled both fields without submitting")
                    print("READY: open Settings → Passwords, remove qa-user and confirm Remove")
                    try await wait("Settings removal confirmation") { (try? await vault.list(origin: origin).isEmpty) == true }
                    print("PASS: Settings removal deleted only the disposable account")
                    timeout?.invalidate()
                    model.shutdown()
                    // Finish the MainActor task before AppKit's nested
                    // asynchronous-termination loop starts.
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime((delegate, observer)) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func wait(_ description: String, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TestFailure(description: "Timed out waiting for \(description)")
    }
}
