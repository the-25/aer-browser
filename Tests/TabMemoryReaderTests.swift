import AppKit
import Darwin
import WebKit

@main enum TabMemoryReaderTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = TabMemoryReaderTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try checkProcessFootprint()
            try checkUnavailableWebKitGetter()
            try await checkLoadedPageAndRelease()
            print("PASS: tab memory reads process footprints, handles unavailable APIs, and releases the WebView")
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func checkProcessFootprint() throws {
        let bytes = TabMemoryReader.footprint(of: getpid())
        try require((bytes ?? 0) > 0,
                    "The current native process must have a readable positive physical footprint")
        try require(TabMemoryReader.footprint(of: 0) == nil && TabMemoryReader.footprint(of: -1) == nil,
                    "Zero and negative process identifiers must be unavailable")
        try require(TabMemoryReader.footprint(of: pid_t.max) == nil,
                    "A nonexistent process must be unavailable instead of reporting zero bytes")
    }

    @MainActor private static func checkUnavailableWebKitGetter() throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WebViewWithoutProcessIdentifier(frame: .zero, configuration: configuration)
        try require(TabMemoryReader.processIdentifier(of: view) == nil,
                    "WebKit installations without the private process getter must be unavailable")
        let incompatibleView = WebViewWithIncompatibleProcessIdentifier(frame: .zero, configuration: configuration)
        try require(TabMemoryReader.processIdentifier(of: incompatibleView) == nil,
                    "A changed private getter return ABI must be unavailable before invoking its implementation")
    }

    @MainActor private static func checkLoadedPageAndRelease() async throws {
        weak var releasedView: WKWebView?
        try await autoreleasepool {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 360), configuration: configuration)
            releasedView = view
            return Task { @MainActor in
                let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 640, height: 360),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.isRestorable = false
                window.contentView = view
                window.orderFront(nil)
                defer {
                    view.stopLoading()
                    window.orderOut(nil)
                    window.contentView = nil
                }
                view.loadHTMLString("<html><head><title>Memory reader fixture</title></head><body>Isolated in-memory page</body></html>",
                                    baseURL: URL(string: "https://memory-reader.invalid"))
                let deadline = ContinuousClock.now + .seconds(12)
                while (view.title != "Memory reader fixture" || view.isLoading), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try require(view.title == "Memory reader fixture" && !view.isLoading,
                            "The isolated WebKit page must finish loading before its process is sampled")
                guard let processID = TabMemoryReader.processIdentifier(of: view) else {
                    throw TestFailure(description: "The loaded isolated page must expose its WebKit process on this test Mac")
                }
                try require(processID > 0 && processID != getpid(),
                            "The sample must identify the WebKit content process instead of the browser process")
                try require((TabMemoryReader.footprint(of: processID) ?? 0) > 0,
                            "The actual WebKit content process must have a readable positive footprint")
            }
        }.value
        let releaseDeadline = ContinuousClock.now + .seconds(3)
        while releasedView != nil, ContinuousClock.now < releaseDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try require(releasedView == nil,
                    "Reading a process identifier and its footprint must not retain the WebView")
    }
}

@MainActor private final class WebViewWithoutProcessIdentifier: WKWebView {
    override func responds(to selector: Selector!) -> Bool {
        if selector == NSSelectorFromString("_webProcessIdentifier") { return false }
        return super.responds(to: selector)
    }
}

@MainActor private final class WebViewWithIncompatibleProcessIdentifier: WKWebView {
    @objc(_webProcessIdentifier) private func incompatibleProcessIdentifier() -> Int64 { Int64(getpid()) }
}

@MainActor private final class TabMemoryReaderTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await TabMemoryReaderTests.runChecks() }
    }
}
