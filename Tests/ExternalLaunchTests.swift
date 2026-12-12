import AppKit
import Foundation
import WebKit

// Exercises the production application delegate through real LaunchServices
// events. The runner executes outside the fixture bundle so LaunchServices
// cannot mistake it for the application it is about to cold-launch.
@main enum ExternalLaunchTests {
    @MainActor static func main() {
        let application = NSApplication.shared
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--run" {
            let runner = ExternalLaunchRunner(
                applicationURL: URL(fileURLWithPath: CommandLine.arguments[2]),
                directory: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true))
            application.delegate = runner
            application.setActivationPolicy(.accessory)
            withExtendedLifetime(runner) { application.run() }
        } else {
            do {
                guard let configurationURL = Bundle.main.url(forResource: "external-launch", withExtension: "json") else {
                    throw ExternalLaunchFailure("Missing isolated fixture configuration")
                }
                let configuration = try JSONDecoder().decode(FixtureConfiguration.self, from: Data(contentsOf: configurationURL))
                let directory = URL(fileURLWithPath: configuration.directory, isDirectory: true)
                // Each test bundle has its own identifier, SQLite file and
                // ephemeral website data. No production aer profile is opened.
                let delegate = AerAppDelegate(
                    store: CoreStore(databaseURL: directory.appendingPathComponent("profile.sqlite3")),
                    websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
                application.delegate = delegate
                application.setActivationPolicy(.regular)
                let receiptTask = Task { @MainActor in
                    let deadline = Date().addingTimeInterval(60)
                    while Date() < deadline {
                        let minimizeRequest = directory.appendingPathComponent("minimize")
                        if FileManager.default.fileExists(atPath: minimizeRequest.path) {
                            try? FileManager.default.removeItem(at: minimizeRequest)
                            application.windows.first { $0.styleMask.contains(.miniaturizable) }?.miniaturize(nil)
                        }
                        if let model = delegate.model {
                            let enableChoice = directory.appendingPathComponent("enable-space-choice")
                            if FileManager.default.fileExists(atPath: enableChoice.path), model.canManageSpaces {
                                try? FileManager.default.removeItem(at: enableChoice)
                                model.previewCreateSpace(name: "Work", symbol: "briefcase", color: 2, activate: false)
                                var options = model.preferences
                                options.appearance.askExternalLinkSpace = true
                                model.updatePreferences(options)
                            }
                            let sheet = application.windows.compactMap(\.attachedSheet).first {
                                $0.identifier?.rawValue == "aer-external-link-space-choice"
                            }
                            let picker = sheet?.contentView.flatMap { findSubview(NSPopUpButton.self, in: $0) }
                            let answer = directory.appendingPathComponent("answer-space-choice")
                            if let sheet, let picker, let text = try? String(contentsOf: answer, encoding: .utf8),
                               let view = sheet.contentView {
                                if text == "Work", let id = model.previewSpaces.first(where: { $0.name == "Work" })?.id,
                                   let index = picker.itemArray.firstIndex(where: { ($0.representedObject as? String) == id }),
                                   let open = findButton("Open", in: view) {
                                    try? FileManager.default.removeItem(at: answer)
                                    picker.selectItem(at: index)
                                    open.performClick(nil)
                                } else if text == "Cancel", let cancel = findButton("Don't Open", in: view) {
                                    try? FileManager.default.removeItem(at: answer)
                                    cancel.performClick(nil)
                                }
                            }
                            let english = SettingsSearchIndex.results(for: "Ask which space to use for external links", isPrivate: false)
                            let russian = SettingsSearchIndex.results(for: "Спрашивать, в каком пространстве открывать внешние ссылки", isPrivate: false)
                            let receipt = FixtureReceipt(pid: ProcessInfo.processInfo.processIdentifier,
                                                         pages: model.pages, activeID: model.activeID,
                                                         minimized: application.windows.contains { $0.isMiniaturized },
                                                         storageError: model.storageError,
                                                         restoringStorage: model.restoringStorage,
                                                         preparingWelcome: model.preparingWelcome,
                                                         welcomePresented: model.welcomePresented,
                                                         activeSpaceID: model.previewSpaceID,
                                                         workSpaceID: model.previewSpaces.first(where: { $0.name == "Work" })?.id,
                                                         pendingChoiceURLs: model.externalLinkSpaceRequest?.urls.map(\.absoluteString) ?? [],
                                                         chooserVisible: sheet != nil && picker != nil,
                                                         chooserSpaceIDs: picker?.itemArray.compactMap { $0.representedObject as? String } ?? [],
                                                         choiceSettingSearchable: english.first?.anchor == "ask-external-link-space" &&
                                                            russian.first?.anchor == "ask-external-link-space")
                            try? JSONEncoder().encode(receipt).write(
                                to: directory.appendingPathComponent("receipt.json"), options: .atomic)
                        }
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    application.terminate(nil)
                }
                withExtendedLifetime((delegate, receiptTask)) { application.run() }
                receiptTask.cancel()
            } catch {
                fputs("FAIL: \(error)\n", stderr)
                exit(EXIT_FAILURE)
            }
        }
    }

    @MainActor private static func findSubview<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let found = view as? T { return found }
        return view.subviews.lazy.compactMap { findSubview(type, in: $0) }.first
    }

    @MainActor private static func findButton(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { findButton(title, in: $0) }.first
    }
}

private struct FixtureConfiguration: Decodable { let directory: String }
private struct FixtureReceipt: Codable {
    let pid: Int32
    let pages: [PageRecord]
    let activeID: String
    let minimized: Bool
    let storageError: String?
    let restoringStorage: Bool
    let preparingWelcome: Bool
    let welcomePresented: Bool
    let activeSpaceID: String
    let workSpaceID: String?
    let pendingChoiceURLs: [String]
    let chooserVisible: Bool
    let chooserSpaceIDs: [String]
    let choiceSettingSearchable: Bool
}
private struct ExternalLaunchFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@MainActor private final class ExternalLaunchRunner: NSObject, NSApplicationDelegate {
    private let applicationURL: URL
    private let directory: URL
    private var fixture: NSRunningApplication?

    init(applicationURL: URL, directory: URL) {
        self.applicationURL = applicationURL
        self.directory = directory
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                try await run()
                print("PASS: real LaunchServices cold/warm URLs, preserved saved tab, native Space choice/cancel, exact URL data, unchanged default handlers")
                exit(EXIT_SUCCESS)
            } catch {
                fixture?.terminate()
                fputs("FAIL: \(error)\n", stderr)
                exit(EXIT_FAILURE)
            }
        }
    }

    private func run() async throws {
        let before = defaultHandlers()
        var report: [String: Any] = ["defaultsBefore": before]
        var failure: Error?
        do {
            guard let identifier = Bundle(url: applicationURL)?.bundleIdentifier else {
                throw ExternalLaunchFailure("Fixture has no unique bundle identifier")
            }
            try check(identifier.hasPrefix("dev.aer.external-launch-tests."), "Refusing a production bundle identifier")
            try check(NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty,
                      "Cold-launch fixture must not already be running")
            let saved = PageRecord(id: "saved", title: "Existing saved tab", url: "", pinned: true)
            let store = CoreStore(databaseURL: directory.appendingPathComponent("profile.sqlite3"))
            _ = try await store.execute(["op": "save_session", "pages": try jsonValue([saved]), "activeID": saved.id])

            let coldURLs = [
                URL(string: "http://127.0.0.1:9/first?q=a%2Bb%20c&x=%26#part%2Fone")!,
                URL(string: "https://links.invalid/second?text=%D1%82&literal=%2520#section%20two")!
            ]
            let warmURL = URL(string: "https://links.invalid/third?url=https%3A%2F%2Fexample.net%2Fa%3Fb%3D1#tail")!
            for url in coldURLs {
                let deadline = Date().addingTimeInterval(2)
                var registered = false
                repeat {
                    registered = NSWorkspace.shared.urlsForApplications(toOpen: url).contains {
                        Bundle(url: $0)?.bundleIdentifier == identifier
                    }
                    if registered { break }
                    try await Task.sleep(for: .milliseconds(25))
                } while Date() < deadline
                try check(registered,
                          "Registered fixture is not an HTTP/HTTPS candidate for \(url.scheme ?? "")")
            }
            fixture = try await open(coldURLs)
            guard let fixture else { throw ExternalLaunchFailure("LaunchServices returned no running fixture") }
            try String(fixture.processIdentifier).write(to: directory.appendingPathComponent("fixture.pid"), atomically: true, encoding: .utf8)
            let cold = try await waitForReceipt(count: 3)
            try check(cold.pid == fixture.processIdentifier, "Cold receipt came from a different process")
            try check(cold.pages.first == saved, "Cold URL launch replaced or changed the saved tab")
            try check(cold.pages.dropFirst().map(\.url) == coldURLs.map(\.absoluteString),
                      "Cold URLs must arrive in order with encoded query and fragment intact")
            try check(cold.pages.last?.id == cold.activeID, "The last cold URL must be selected")
            report["cold"] = try jsonValue(cold)

            try Data().write(to: directory.appendingPathComponent("minimize"))
            report["beforeWarm"] = try jsonValue(try await waitForReceipt(count: 3, minimized: true))
            let warmApplication = try await open([warmURL])
            try check(warmApplication.processIdentifier == fixture.processIdentifier,
                      "Warm URL delivery launched a second browser process")
            let warm = try await waitForReceipt(count: 4, minimized: false)
            try check(warm.pid == cold.pid, "Warm receipt came from a different process")
            try check(warm.pages.first == saved && warm.pages.prefix(3).map(\.id) == cold.pages.map(\.id)
                        && warm.pages.prefix(3).map(\.url) == cold.pages.map(\.url),
                      "Warm delivery replaced or changed an existing tab")
            try check(warm.pages.last?.url == warmURL.absoluteString && warm.pages.last?.id == warm.activeID,
                      "Warm URL must open a selected new tab with its exact query and fragment")
            report["warm"] = try jsonValue(warm)

            // Exercise the actual native sheet, not only the model's choice API.
            try Data().write(to: directory.appendingPathComponent("enable-space-choice"))
            let configured = try await waitForReceipt(count: 4) { $0.workSpaceID != nil && $0.choiceSettingSearchable }
            guard let workID = configured.workSpaceID else { throw ExternalLaunchFailure("Missing custom fixture Space") }
            let askURL = URL(string: "http://localhost:9/choose?q=a%20b#part")!
            let ignoredURL = URL(string: "http://localhost:9/decline")!
            _ = try await open([askURL])
            let chooser = try await waitForReceipt(count: 4) { $0.pendingChoiceURLs == [askURL.absoluteString] && $0.chooserVisible }
            try check(chooser.chooserSpaceIDs == ["default", workID], "Native chooser must include the default and custom Space")
            try String("Work").write(to: directory.appendingPathComponent("answer-space-choice"), atomically: true, encoding: .utf8)
            let chosen = try await waitForReceipt(count: 5) { !$0.chooserVisible && $0.activeSpaceID == workID }
            try check(chosen.pages.first { $0.id == chosen.activeID }?.url == askURL.absoluteString,
                      "Choosing the real Work menu item must open the intact URL in Work")
            report["choice"] = try jsonValue(chosen)

            _ = try await open([ignoredURL])
            _ = try await waitForReceipt(count: 5) { $0.pendingChoiceURLs == [ignoredURL.absoluteString] && $0.chooserVisible }
            try String("Cancel").write(to: directory.appendingPathComponent("answer-space-choice"), atomically: true, encoding: .utf8)
            let declined = try await waitForReceipt(count: 5) { !$0.chooserVisible && $0.pendingChoiceURLs.isEmpty }
            try check(!declined.pages.contains { $0.url == ignoredURL.absoluteString },
                      "Native Don't Open must not create a tab")
            fixture.terminate()
            let deadline = Date().addingTimeInterval(5)
            while !fixture.isTerminated && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try check(fixture.isTerminated, "Fixture did not terminate after the test")
        } catch {
            failure = error
            if let data = try? Data(contentsOf: directory.appendingPathComponent("receipt.json")),
               let receipt = try? JSONSerialization.jsonObject(with: data) {
                report["lastReceipt"] = receipt
            }
        }

        fixture?.terminate()
        let after = defaultHandlers()
        report["defaultsAfter"] = after
        report["passed"] = failure == nil && before == after
        if let failure { report["error"] = String(describing: failure) }
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(
            to: directory.appendingPathComponent("report.json"), options: .atomic)
        try check(before == after, "HTTP/HTTPS default handlers changed during an explicit-app test")
        if let failure { throw failure }
    }

    private func open(_ urls: [URL]) async throws -> NSRunningApplication {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        return try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.open(urls, withApplicationAt: applicationURL, configuration: configuration) { application, error in
                if let error { continuation.resume(throwing: error) }
                else if let application { continuation.resume(returning: application) }
                else { continuation.resume(throwing: ExternalLaunchFailure("LaunchServices returned neither application nor error")) }
            }
        }
    }

    private func waitForReceipt(count: Int, minimized: Bool? = nil,
                                matching: (FixtureReceipt) -> Bool = { _ in true }) async throws -> FixtureReceipt {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let data = try? Data(contentsOf: directory.appendingPathComponent("receipt.json")),
               let receipt = try? JSONDecoder().decode(FixtureReceipt.self, from: data), receipt.pages.count >= count {
                try check(receipt.pages.count == count, "A URL event opened duplicate tabs")
                if (minimized == nil || receipt.minimized == minimized) && matching(receipt) { return receipt }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ExternalLaunchFailure("Timed out waiting for \(count) tabs from the real application delegate")
    }

    private func defaultHandlers() -> [String: String] {
        Dictionary(uniqueKeysWithValues: ["http", "https"].map { scheme in
            (scheme, NSWorkspace.shared.urlForApplication(toOpen: URL(string: "\(scheme)://example.net/")!)?.standardizedFileURL.path ?? "<none>")
        })
    }

    private func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw ExternalLaunchFailure(message) }
    }

    private func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
