import AppKit

@main @MainActor enum UpdateLaunchTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await checkLaunch()
                app.terminate(nil)
            } catch { reportTestFailure(error) }
        }
        app.run()
    }

    private static func checkLaunch() async throws {
        let window = NSWindow(contentRect: NSRect(x: -900, y: 80, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        // A recent check by the previous version must not suppress this launch.
        UserDefaults.standard.set(Date(), forKey: "AerLastAutomaticUpdateCheck")
        defer { UserDefaults.standard.removeObject(forKey: "AerLastAutomaticUpdateCheck") }
        let updater = AppUpdater()
        updater.check(.automatic, window: window, confirmRestart: { false }, restart: {
            reportTestFailure(TestFailure(description: "A launch check tried to restart the app"))
        })
        for _ in 0..<250 where updater.isBusy {
            try require(window.attachedSheet == nil, "Startup must not present an update sheet")
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(!updater.isBusy && window.attachedSheet == nil, "Startup check did not finish silently")
        let expected: BrowserRootView.UpdateControl.Phase? = CommandLine.arguments.contains("--newer") ? .ready : nil
        try require(updater.updateStatus.phase == expected, "Wrong toolbar state after launch")
    }
}
