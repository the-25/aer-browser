import AppKit
import SwiftUI
import WebKit
import Darwin

/// Runs twice against one disposable profile. Both phases end through the real
/// NSApplication termination path, including its asynchronous download barrier.
@main enum PrivateDownloadLifecycleTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        do {
            guard CommandLine.arguments.count == 4,
                  ["seed", "restore"].contains(CommandLine.arguments[1]),
                  let port = Int(CommandLine.arguments[3]), (1...65535).contains(port) else {
                throw TestFailure(description: "Expected seed|restore, owned fixture directory and loopback port")
            }
            let phase = CommandLine.arguments[1]
            let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let store = CoreStore(databaseURL: folder.appendingPathComponent("profile/regular.sqlite3"))
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AerAppDelegate(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
            app.delegate = delegate
            let ending = TerminationCheck()
            let watchdog = Timer(timeInterval: 65, repeats: false) { _ in
                reportTestFailure(TestFailure(description: "Private download \(phase) phase exceeded its bounded timeout"))
            }
            RunLoop.main.add(watchdog, forMode: .common)
            RunLoop.main.add(watchdog, forMode: .modalPanel)
            let terminated = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: app, queue: .main) { _ in
                MainActor.assumeIsolated {
                    do {
                        guard let check = ending.check else { throw TestFailure(description: "Application terminated before lifecycle checks were ready") }
                        try check()
                        try Data("passed\n".utf8).write(to: folder.appendingPathComponent(phase + "-passed"), options: .atomic)
                        ending.verified = true
                        print("PASS: private download lifecycle \(phase) completed through actual application termination")
                    } catch { reportTestFailure(error) }
                }
            }
            let launched = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: app, queue: .main) { _ in
                Task { @MainActor in
                    do {
                        try await wait("Regular profile restore") { delegate.model?.needsStorageRecovery == false }
                        guard let regular = delegate.model else { throw TestFailure(description: "Regular model missing") }
                        AerL10n.language = "en"
                        if phase == "seed" { try await seed(delegate, regular: regular, folder: folder, port: port, ending: ending) }
                        else { try await restore(delegate, regular: regular, store: store, folder: folder, ending: ending) }
                    } catch { reportTestFailure(error) }
                }
            }
            withExtendedLifetime((delegate, launched, terminated, watchdog)) { app.run() }
            NotificationCenter.default.removeObserver(launched)
            NotificationCenter.default.removeObserver(terminated)
            watchdog.invalidate()
            try require(ending.verified, "Native application run loop ended before termination checks")
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func seed(_ delegate: AerAppDelegate, regular: BrowserModel, folder: URL,
                                        port: Int, ending: TerminationCheck) async throws {
        let regularFolder = folder.appendingPathComponent("regular", isDirectory: true)
        let privateFolder = folder.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: regularFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: true)
        let regularDone = regularFolder.appendingPathComponent("completed.bin")
        let privateDone = privateFolder.appendingPathComponent("completed.bin")
        let regularCompletedID = try await download(regular, port: port, path: "/range?case=regular-complete", destination: regularDone)
        try await wait("Ordinary native download completes", seconds: 15) { regular.downloads.items.first?.status == .completed }
        try exactPayload(regularDone)

        let (firstWindow, first) = try await newPrivate(delegate)
        try require(first.downloads !== regular.downloads && first.downloads.items.isEmpty,
                    "Private download manager must begin separate and empty")
        let privateCompletedID = try await download(first, port: port, path: "/range?case=private-complete", destination: privateDone)
        try await wait("Private native download completes", seconds: 15) { first.downloads.items.first?.status == .completed }
        try exactPayload(privateDone)
        try require(regular.downloads.items.map(\.id) == [regularCompletedID] && first.downloads.items.map(\.id) == [privateCompletedID],
                    "Ordinary and private download rows must remain isolated")
        let closeDestination = privateFolder.appendingPathComponent("close-incomplete.bin")
        let closingID = try await download(first, port: port, path: "/slow?case=private-close", destination: closeDestination)
        try await received(first.downloads, id: closingID)
        try await chooseAlert("Keep Browsing") { firstWindow.performClose(nil) }
        try require(firstWindow.isVisible && privateContexts().contains { $0.1 === first } && first.downloads.activeCount == 1,
                    "Keep Browsing must veto the actual private window close and keep its transfer running")
        let closeCheck = CloseCheck()
        let closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: firstWindow, queue: .main) { _ in
            MainActor.assumeIsolated {
                do {
                    try require(!first.downloads.hasPendingTransfers && first.downloads.activeCount == 0,
                                "Private window must wait for the native writer before closing")
                    try require(try partials(privateFolder).isEmpty, "Private close must remove owned partials before closing")
                    closeCheck.observed = true
                } catch { reportTestFailure(error) }
            }
        }
        defer { NotificationCenter.default.removeObserver(closeObserver) }
        try await chooseAlert("Close Window") { firstWindow.performClose(nil) }
        try await wait("Private close completes after cancellation") { closeCheck.observed && !firstWindow.isVisible && first.downloads.items.isEmpty }
        try require(!FileManager.default.fileExists(atPath: closeDestination.path), "Cancelled private transfer must not publish an incomplete file")
        try exactPayload(privateDone)
        try require(regular.downloads.items.map(\.id) == [regularCompletedID], "Closing private browsing must preserve ordinary download history")
        print("PASS: private close Keep Browsing vetoes; Close Window waits, discards metadata and keeps the completed file")

        let (secondWindow, second) = try await newPrivate(delegate)
        try require(second.downloads.items.isEmpty && !second.downloads.hasPendingTransfers,
                    "A new private window must not inherit closed-session download metadata")
        let regularDestination = regularFolder.appendingPathComponent("quit-paused.bin")
        let regularActiveID = try await download(regular, port: port, path: "/slow?case=regular-quit", destination: regularDestination)
        try await received(regular.downloads, id: regularActiveID)
        let quitDestination = privateFolder.appendingPathComponent("quit-incomplete.bin")
        let privateActiveID = try await download(second, port: port, path: "/slow?case=private-quit", destination: quitDestination)
        try await received(second.downloads, id: privateActiveID)
        try require(!regular.downloads.items.contains { $0.id == privateActiveID } && second.downloads.items.count == 1,
                    "Simultaneous ordinary/private transfers must keep separate rows")
        try await chooseAlert("Keep Browsing") { NSApp.terminate(nil) }
        try require(secondWindow.isVisible && second.downloads.activeCount == 1 && regular.downloads.activeCount == 1,
                    "Keep Browsing must veto actual application termination without stopping either transfer")
        let manifest = Manifest(regularCompletedID: regularCompletedID, regularActiveID: regularActiveID,
                                privateIDs: [privateCompletedID, closingID, privateActiveID],
                                requests: try Data(contentsOf: folder.appendingPathComponent("requests.jsonl")))
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        ending.check = {
            try require(!regular.downloads.hasPendingTransfers && regular.downloads.activeCount == 0,
                        "Quit must wait for ordinary native download pausing")
            let paused = regular.downloads.items.first { $0.id == regularActiveID }
            try require(paused?.status == .paused && paused?.canResume == true, "Quit must retain an ordinary resumable row")
            try require(second.downloads.items.isEmpty && !second.downloads.hasPendingTransfers,
                        "Quit must cancel private native transfers and discard all private metadata")
            try require(try partials(privateFolder).isEmpty && !FileManager.default.fileExists(atPath: quitDestination.path),
                        "Quit must remove private partials without publishing an incomplete destination")
            try exactPayload(privateDone)
            try exactPayload(regularDone)
            try require(!FileManager.default.fileExists(atPath: regularDestination.path), "Paused ordinary transfer must remain unpublished")
        }
        print("PASS: private and regular transfers stay active when quitting is declined")
        try await chooseAlert("Quit") { NSApp.terminate(nil) }
    }

    @MainActor private static func restore(_ delegate: AerAppDelegate, regular: BrowserModel, store: CoreStore,
                                           folder: URL, ending: TerminationCheck) async throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appendingPathComponent("manifest.json")))
        let requestsBefore = try Data(contentsOf: folder.appendingPathComponent("requests.jsonl"))
        try require(requestsBefore == manifest.requests, "Process restart must not issue a download request during initial restoration")
        let paused = regular.downloads.items.first { $0.id == manifest.regularActiveID }
        try require(paused?.status == .paused && paused?.canResume == true && !regular.downloads.hasPendingTransfers,
                    "A new process must restore the ordinary row as paused with Resume available")
        try require(Set(regular.downloads.items.map(\.id)) == Set([manifest.regularCompletedID, manifest.regularActiveID]),
                    "Only ordinary download rows may survive process restart")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.downloads.count == 2 && !snapshot.downloads.contains { manifest.privateIDs.contains($0.id) },
                    "Private download metadata must never enter the durable ordinary SQLite store")
        let (_, fresh) = try await newPrivate(delegate)
        try require(fresh.downloads.items.isEmpty && !fresh.downloads.hasPendingTransfers,
                    "A private session after process restart must start with empty download history")
        let bytes = paused?.receivedBytes
        try await Task.sleep(for: .milliseconds(500))
        try require(regular.downloads.items.first { $0.id == manifest.regularActiveID }?.receivedBytes == bytes &&
                    !regular.downloads.hasPendingTransfers && (try Data(contentsOf: folder.appendingPathComponent("requests.jsonl"))) == requestsBefore,
                    "Restoration must not resume network traffic automatically")
        try exactPayload(folder.appendingPathComponent("private/completed.bin"))
        try exactPayload(folder.appendingPathComponent("regular/completed.bin"))
        ending.check = {
            try require(!regular.downloads.hasPendingTransfers && fresh.downloads.items.isEmpty,
                        "Restored process must terminate without starting a transfer")
        }
        RunLoop.main.perform { NSApp.terminate(nil) }
    }

    @MainActor private static func download(_ model: BrowserModel, port: Int, path: String, destination: URL) async throws -> String {
        if model.webView(for: model.activeID) == nil,
           let fixture = URL(string: "http://127.0.0.1:\(port)/fixture-page") {
            try await wait("Browser profile is ready for fixture navigation") { model.canManageWebsites }
            model.navigate(fixture)
        }
        guard let view = model.webView(for: model.activeID), let source = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw TestFailure(description: "Native download source unavailable")
        }
        try require(!view.configuration.websiteDataStore.isPersistent, "Fixture WebKit stores must be nonpersistent")
        try await wait("Native download source is attached to its browser window") { view.window != nil }
        // Use aer's real automatic destination policy in the disposable profile.
        // Driving AppKit's remote save panel programmatically is independent
        // of the private close, quit, and restart behavior exercised here.
        model.downloads.downloadDirectory = destination.deletingLastPathComponent()
        model.downloads.askDownloadLocation = false
        let previous = Set(model.downloads.items.map(\.id))
        view.startDownload(using: URLRequest(url: source)) { model.downloads.adopt($0, from: view) }
        try await wait("Production manager accepts the temporary destination") {
            model.downloads.items.contains {
                !previous.contains($0.id) && ($0.destinationURL == destination || $0.status == .failed)
            }
        }
        guard let item = model.downloads.items.first(where: { !previous.contains($0.id) }) else {
            throw TestFailure(description: "New download row missing")
        }
        try require(item.destinationURL == destination && item.status != .failed,
                    item.errorKey ?? "Download did not use the expected fixture destination")
        return item.id
    }

    /// Modal timers click only buttons inside this helper's own actual NSAlert.
    @MainActor private static func chooseAlert(_ title: String, action: @escaping @MainActor () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // AppKit runs a nested event loop for the confirmation. Enter it
            // from the native run loop as a window or menu action normally does.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    continuation.resume(with: Result { try chooseAlertOnRunLoop(title, action: action) })
                }
            }
        }
    }

    @MainActor private static func chooseAlertOnRunLoop(_ title: String, action: () -> Void) throws {
        let choice = AlertChoice()
        let deadline = Date().addingTimeInterval(8)
        let timer = Timer(timeInterval: 0.02, repeats: true) { timer in
            MainActor.assumeIsolated {
                if let window = NSApp.modalWindow, let content = window.contentView,
                   let button = buttons(content).first(where: { $0.title == title }) {
                    choice.clicked = true
                    timer.invalidate()
                    button.performClick(nil)
                } else if Date() >= deadline {
                    timer.invalidate()
                    NSApp.abortModal()
                    reportTestFailure(TestFailure(description: "Native alert did not expose \(title) before timeout"))
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        action()
        try require(choice.clicked, "Production action did not show the expected native \(title) alert")
    }
    @MainActor private static func buttons(_ view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
    }
    @MainActor private static func newPrivate(_ delegate: AerAppDelegate) async throws -> (NSWindow, BrowserModel) {
        let old = Set(privateContexts().map { ObjectIdentifier($0.1) })
        delegate.newPrivateWindow()
        guard let result = privateContexts().first(where: { !old.contains(ObjectIdentifier($0.1)) }) else {
            throw TestFailure(description: "New native private window missing")
        }
        try await wait("Private profile restore") { !result.1.needsStorageRecovery }
        return result
    }
    @MainActor private static func privateContexts() -> [(NSWindow, BrowserModel)] {
        NSApp.windows.compactMap { window in
            guard let host = window.contentView as? NSHostingView<BrowserRootView>, host.rootView.model.isPrivate else { return nil }
            return (window, host.rootView.model)
        }
    }
    @MainActor private static func received(_ manager: DownloadManager, id: String) async throws {
        try await wait("Native slow transfer receives bytes") {
            manager.items.contains { $0.id == id && $0.status == .downloading && $0.receivedBytes >= 65536 }
        }
    }
    @MainActor private static func wait(_ message: String, seconds: TimeInterval = 8, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }
    private static func partials(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".aer-download-") }
    }
    private static func exactPayload(_ file: URL) throws {
        let data = try Data(contentsOf: file)
        try require(data.count == 8 * 1024 * 1024, "Completed fixture file must retain its exact length")
        try require(data == payload, "Completed fixture file must retain every response byte")
    }
    private static let payload: Data = {
        let block = Data((0...255).map(UInt8.init))
        var bytes = Data()
        bytes.reserveCapacity(8 * 1024 * 1024)
        for _ in 0..<32768 { bytes.append(block) }
        return bytes
    }()
}

private struct Manifest: Codable {
    let regularCompletedID: String
    let regularActiveID: String
    let privateIDs: [String]
    let requests: Data
}
@MainActor private final class TerminationCheck {
    var check: (() throws -> Void)?
    var verified = false
}
@MainActor private final class CloseCheck { var observed = false }
@MainActor private final class AlertChoice { var clicked = false }
