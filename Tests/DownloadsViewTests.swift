import AppKit
import SwiftUI

@MainActor private final class DownloadsFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor private final class DownloadsFixtureHost: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@main struct DownloadsViewTests {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = DownloadsViewTestDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try await verify()
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func verify() async throws {
        let sample = [DownloadItem(id: "1", filename: "Notes.PDF", status: .completed),
                      DownloadItem(id: "2", filename: "notes.pdf", status: .paused),
                      DownloadItem(id: "3", filename: "notes.txt", status: .downloading)]
        try require(DownloadFilter(query: " PDF ", status: .completed).apply(to: sample).map(\.id) == ["1"],
                    "Download filters must combine filename and status")
        try require(DownloadFilter(status: .active).apply(to: sample).map(\.id) == ["3"] &&
                    DownloadFilter().apply(to: sample).count == sample.count,
                    "Active filters must exclude paused files and reset must restore all rows")
        let originalLanguage = AerL10n.language
        defer { AerL10n.language = originalLanguage }
        let width: CGFloat = 360
        let height: CGFloat = 200
        let host = DownloadsFixtureHost(rootView: AnyView(EmptyView()))
        let window = DownloadsFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height),
                                           styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil); window.contentView = nil }
        var cancelled: [String] = []
        var revealed: [URL] = []
        var paused: [String] = []
        var resumed: [String] = []
        var retried: [String] = []
        var cleared = 0
        var dismissed = 0
        var historyRetries = 0
        let destination = URL(fileURLWithPath: "/tmp/aer-download-view-fixture.pdf")
        let filename = "A fairly long downloaded filename that should leave its actions reachable.pdf"

        func show(_ items: [DownloadItem], dark: Bool, language: String, historyError: String? = nil) async {
            AerL10n.language = language
            host.rootView = AnyView(
                DownloadsList(items: items, palette: AerPalette(dark ? .dark : .light),
                              cancel: { cancelled.append($0) }, reveal: { revealed.append($0) },
                              clearFinished: { cleared += 1 }, dismiss: { dismissed += 1 },
                              historyError: historyError, retryHistorySaving: { historyRetries += 1 },
                              pause: { paused.append($0) }, resume: { resumed.append($0) },
                              retry: { retried.append($0) })
                    .frame(width: width, height: height, alignment: .top)
                    .background(AerPalette(dark ? .dark : .light).canvas)
                    .preferredColorScheme(dark ? .dark : .light)
                    .environment(\.locale, Locale(identifier: language == "ru" ? "ru_RU" : "en_US")))
            await settle()
            host.layoutSubtreeIfNeeded()
        }

        for (language, dark) in [("en", false), ("ru", true)] {
            let startingCancelCount = cancelled.count
            let startingRevealCount = revealed.count
            let startingClearCount = cleared
            let startingDismissCount = dismissed
            await show([DownloadItem(id: "choosing", filename: filename, status: .choosingLocation)],
                       dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(cancelled.last == "choosing" && cancelled.count == startingCancelCount + 1,
                        "The \(language) save-location row must dispatch its own cancel action from the visible trailing target")
            try await click(NSPoint(x: 292, y: 145), in: host, window: window)
            try require(cleared == startingClearCount, "Clear finished must stay disabled while only a chooser is active")

            await show([DownloadItem(id: "progress", filename: filename, receivedBytes: 512, totalBytes: 1024,
                                     status: .downloading)], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(cancelled.count == startingCancelCount + 2 && cancelled.last == "progress",
                        "A determinate progress row must keep its own cancel button responsive in \(language)")

            await show([DownloadItem(id: "unknown", filename: filename, receivedBytes: 512,
                                     status: .downloading)], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(cancelled.count == startingCancelCount + 3 && cancelled.last == "unknown",
                        "An unknown-length transfer must remain cancellable in \(language)")

            await show([DownloadItem(id: "done", filename: filename, destinationURL: destination,
                                     status: .completed)], dark: dark, language: language)
            try require(revealed.count == startingRevealCount, "Completing or presenting a file must never open or reveal it automatically")
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(revealed.count == startingRevealCount + 1 && revealed.last == destination,
                        "The \(language) Show in Finder button must pass the exact selected file URL")
            try await click(NSPoint(x: 292, y: 145), in: host, window: window)
            try require(cleared == startingClearCount + 1, "Finished downloads must enable clearing the list in \(language)")

            await show([DownloadItem(id: "failed", filename: filename, status: .failed,
                                     errorKey: "The destination changed. Choose another location.")],
                       dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(revealed.count == startingRevealCount + 1 && cancelled.count == startingCancelCount + 3,
                        "A failed row must not offer file reveal or an active transfer cancellation")
            try await click(NSPoint(x: 292, y: 157), in: host, window: window)
            try require(cleared == startingClearCount + 2, "Failed rows must remain removable without deleting a file")

            try await click(NSPoint(x: 332, y: 24), in: host, window: window)
            try require(dismissed == startingDismissCount + 1, "The compact panel must dismiss through its visible close target")

            await show([], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try await click(NSPoint(x: 292, y: 145), in: host, window: window)
            try require(cleared == startingClearCount + 2 && revealed.count == startingRevealCount + 1 &&
                        cancelled.count == startingCancelCount + 3,
                        "An empty downloads panel must contain no stale actions from its prior rows")
        }
        for (language, dark) in [("en", false), ("ru", true)] {
            let startingPauseCount = paused.count
            let startingResumeCount = resumed.count
            let startingRetryCount = retried.count
            let startingCancelCount = cancelled.count
            let startingClearCount = cleared
            let startingHistoryRetryCount = historyRetries
            await show([DownloadItem(id: "active", filename: filename, receivedBytes: 512,
                                     totalBytes: 1024, status: .downloading)], dark: dark, language: language)
            try await click(NSPoint(x: 298, y: 82), in: host, window: window)
            try require(paused.count == startingPauseCount + 1 && paused.last == "active",
                        "The \(language) progress row must dispatch pause through its visible compact button")
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(cancelled.count == startingCancelCount + 1 && cancelled.last == "active",
                        "Pause and cancel must remain distinct reachable actions in \(language)")

            await show([DownloadItem(id: "stopping", filename: filename, receivedBytes: 512,
                                     status: .pausing)], dark: dark, language: language)
            try await click(NSPoint(x: 298, y: 82), in: host, window: window)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(paused.count == startingPauseCount + 1 && cancelled.count == startingCancelCount + 1 &&
                        resumed.count == startingResumeCount && retried.count == startingRetryCount,
                        "A transfer stopping its writer must offer no duplicate transfer actions in \(language)")

            var pausedItem = DownloadItem(id: "paused", filename: filename, receivedBytes: 512,
                                          totalBytes: 1024, status: .paused)
            pausedItem.canResume = true
            await show([pausedItem], dark: dark, language: language)
            try await click(NSPoint(x: 298, y: 82), in: host, window: window)
            try require(resumed.count == startingResumeCount + 1 && resumed.last == "paused",
                        "A resumable paused transfer must dispatch its own resume action in \(language)")
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(cancelled.count == startingCancelCount + 2 && cancelled.last == "paused",
                        "A paused transfer must remain explicitly cancellable in \(language)")
            try await click(NSPoint(x: 292, y: 145), in: host, window: window)
            try require(cleared == startingClearCount, "Clear finished must preserve a paused transfer")

            pausedItem.canResume = false
            await show([pausedItem], dark: dark, language: language)
            try await click(NSPoint(x: 298, y: 82), in: host, window: window)
            try require(resumed.count == startingResumeCount + 1,
                        "A paused row without resume data must not expose a stale resume target")

            var failedItem = DownloadItem(id: "recoverable", filename: filename, status: .failed,
                                          errorKey: "Couldn't download this file. Try again.")
            failedItem.canResume = true
            failedItem.canRetry = true
            await show([failedItem], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(resumed.count == startingResumeCount + 2 && resumed.last == "recoverable" &&
                        retried.count == startingRetryCount,
                        "A failed transfer with resume data must resume instead of restarting in \(language)")

            failedItem.canResume = false
            await show([failedItem], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(retried.count == startingRetryCount + 1 && retried.last == "recoverable",
                        "A retryable failed transfer must dispatch a fresh attempt in \(language)")

            failedItem.status = .cancelled
            await show([failedItem], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(retried.count == startingRetryCount + 2 && retried.last == "recoverable",
                        "A cancelled transfer with a safe request must offer retry in \(language)")
            failedItem.canResume = true
            await show([failedItem], dark: dark, language: language)
            try await click(NSPoint(x: 328, y: 82), in: host, window: window)
            try require(resumed.count == startingResumeCount + 3 && resumed.last == "recoverable" &&
                        retried.count == startingRetryCount + 2,
                        "A cancelled transfer with resume data must prefer resume in \(language)")

            await show([], dark: dark, language: language,
                       historyError: "Couldn't save download history. Try again.")
            try capture(host, to: ".build/tests/downloads-history-error-" + language + ".png")
            // Captured geometry: this point is inside the right-aligned label in both languages.
            try await click(NSPoint(x: 320, y: 69), in: host, window: window)
            try require(historyRetries == startingHistoryRetryCount + 1,
                        "The \(language) inline history error must dispatch its retry action")
        }
        for (language, dark) in [("en", false), ("ru", true)] {
            AerL10n.language = language
            let palette = AerPalette(dark ? .dark : .light, style: .milk)
            var pausedPreview = DownloadItem(id: "document", filename: "Notes from the web.pdf",
                                              receivedBytes: 4_194_304, totalBytes: 8_388_608, status: .paused)
            pausedPreview.canResume = true
            let previewItems = [
                DownloadItem(id: "photo", filename: "small-memory-lp.jpg", destinationURL: destination,
                             receivedBytes: 524_288, totalBytes: 524_288, status: .completed),
                DownloadItem(id: "archive", filename: "aer-project.zip", receivedBytes: 7_340_032,
                             totalBytes: 20_971_520, status: .downloading),
                pausedPreview
            ]
            window.setContentSize(NSSize(width: width, height: 316))
            host.rootView = AnyView(DownloadsList(items: previewItems, palette: palette,
                                                cancel: { _ in }, reveal: { _ in }, clearFinished: {})
                .preferredColorScheme(dark ? .dark : .light)
                .environment(\.locale, Locale(identifier: language == "ru" ? "ru_RU" : "en_US")))
            await settle()
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to:
                    URL(fileURLWithPath: ".build/tests/downloads-compact-" + language + ".png"))
            }
        }
        print("PASS: native compact download pause, resume, retry, cancel, pausing guards, history retry, explicit Finder callback and Clear guards at 360 points in English/light and Russian/dark")
    }

    @MainActor private static func capture(_ host: NSView, to path: String) throws {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw TestFailure(description: "Could not capture the download history error row")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Could not encode the download history error row")
        }
        try data.write(to: URL(fileURLWithPath: path))
    }

    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: NSWindow) async throws {
        let location = host.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                          timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                        timestamp: timestamp + 0.001, windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not construct isolated download panel click")
        }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        await settle()
    }

    @MainActor private static func settle() async {
        try? await Task.sleep(for: .milliseconds(80))
        await Task.yield()
    }
}

@MainActor private final class DownloadsViewTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await DownloadsViewTests.runChecks() }
    }
}
