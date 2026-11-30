import AppKit
import Foundation

@main struct DefaultBrowserTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        let app = URL(fileURLWithPath: "/Applications/aer.app", isDirectory: true)
        let identifier = "dev.aer.browser"
        let system = SimulatedBrowserDefaults(identifier: identifier)
        let controller = DefaultBrowserController(system: system, applicationURL: app, applicationIdentifier: identifier)
        system.handlers = ["http": identifier, "https": identifier]
        controller.refresh()
        try require(controller.isDefault && !controller.isRequesting,
                    "Both web schemes assigned to aer must be shown as the default browser")

        system.handlers["https"] = "com.other.browser"
        controller.refresh()
        try require(!controller.isDefault, "An http-only default must never be reported as the default browser")
        await controller.makeDefault()
        try require(controller.isDefault && controller.feedbackKey == nil && !controller.isRequesting,
                    "Successful verification of both schemes must update the visible status")
        try require(system.requests.map(\.scheme) == ["https"] && system.requests.allSatisfy { $0.application == app },
                    "Only the missing scheme may be requested, using this application's URL")

        system.reset()
        await controller.makeDefault()
        try require(controller.isDefault && !controller.isRequesting && system.requests.map(\.scheme) == ["http", "https"],
                    "The two missing handlers must be requested sequentially and then verified")

        system.reset()
        system.outcomes["http"] = .cancel
        await controller.makeDefault()
        try require(!controller.isDefault && !controller.isRequesting && controller.feedbackKey == "Your default browser is unchanged.",
                    "Dismissing macOS consent must leave an honest, usable status")
        try require(system.requests.map(\.scheme) == ["http"],
                    "Cancelling one consent must stop instead of presenting another prompt")

        system.reset()
        system.outcomes["https"] = .fail
        await controller.makeDefault()
        try require(!controller.isDefault && !controller.isRequesting && controller.feedbackKey == "Some links still open in another browser. Try again.",
                    "A partial system change must not look like success")
        system.outcomes["https"] = .change
        system.requests.removeAll()
        await controller.makeDefault()
        try require(controller.isDefault && controller.feedbackKey == nil && system.requests.map(\.scheme) == ["https"],
                    "Retry must finish only the missing handler and clear the old failure")

        system.reset()
        system.outcomes["http"] = .unchanged
        await controller.makeDefault()
        try require(!controller.isDefault && !controller.isRequesting && controller.feedbackKey != nil,
                    "A successful completion without the requested handler must never claim success")
        try require(system.requests.map(\.scheme) == ["http"],
                    "Unverified consent must not trigger an additional prompt")

        system.reset()
        system.outcomes["http"] = .suspend
        let first = Task { await controller.makeDefault() }
        while system.pending == nil { await Task.yield() }
        try require(controller.isRequesting && !controller.isDefault,
                    "The row must remain busy while macOS is waiting for consent")
        await controller.makeDefault()
        try require(controller.isRequesting && system.requests.count == 1,
                    "Repeated activation while awaiting consent must not request it again")
        system.pending?.resume()
        system.pending = nil
        await first.value
        try require(controller.isDefault && !controller.isRequesting,
                    "The original request must still finish normally after a duplicate click")

        system.handlers["https"] = "com.other.browser"
        controller.refresh()
        try require(!controller.isDefault, "Refreshing after an external change must update the status")
        system.handlers["https"] = identifier
        controller.refresh()
        try require(controller.isDefault && controller.feedbackKey == nil,
                    "Returning from a successful system change must remove stale feedback")

        system.handlers.removeAll()
        controller.refresh()
        try require(!controller.isDefault, "Missing handler information must not be interpreted as aer")

        print("PASS: verified http/https default status, sequential consent, cancellation, partial failure, retry and duplicate-click guard")
        print("PASS: controller refresh after external changes; all system writes were simulated")
    }
}

@MainActor private final class SimulatedBrowserDefaults: DefaultBrowserSystem {
    enum Outcome { case change, unchanged, cancel, fail, suspend }
    struct Request { let application: URL; let scheme: String }
    let identifier: String
    var handlers: [String: String] = [:]
    var outcomes: [String: Outcome] = [:]
    var requests: [Request] = []
    var pending: CheckedContinuation<Void, Never>?

    init(identifier: String) { self.identifier = identifier }

    func applicationIdentifier(forScheme scheme: String) -> String? { handlers[scheme] }

    func setDefaultApplication(at applicationURL: URL, forScheme scheme: String) async throws {
        requests.append(Request(application: applicationURL, scheme: scheme))
        switch outcomes[scheme] ?? .change {
        case .change: handlers[scheme] = identifier
        case .unchanged: break
        case .cancel: throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        case .fail: throw NSError(domain: NSOSStatusErrorDomain, code: -10814)
        case .suspend:
            await withCheckedContinuation { pending = $0 }
            handlers[scheme] = identifier
        }
    }

    func reset() { handlers.removeAll(); outcomes.removeAll(); requests.removeAll() }
}
