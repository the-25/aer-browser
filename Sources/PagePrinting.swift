import AppKit
import ApplicationServices
import Combine
import WebKit

@MainActor final class PagePrintController: NSObject, ObservableObject {
    @Published private(set) var busy = false
    private var job: PrintJob?
    private var stopped = false

    @discardableResult func present(_ view: WKWebView) -> Bool {
        guard !stopped, !busy, let window = view.window, window.attachedSheet == nil,
              NSPrintOperation.current == nil,
              let printInfo = NSPrintInfo.shared.copy() as? NSPrintInfo else { return false }
        printInfo.jobDisposition = .spool
        printInfo.dictionary().removeObject(forKey: NSPrintInfo.AttributeKey.jobSavingURL)
        guard let operation = Self.makeOperation(for: view, printInfo: printInfo) else { return false }
        let job = PrintJob(operation: operation, view: view, window: window)
        job.completion = { [weak self] in
            self?.job = nil
            self?.busy = false
        }
        self.job = job
        busy = true
        job.start()
        return true
    }

    func invalidate(_ view: WKWebView) {
        guard job?.view === view else { return }
        job?.cancel()
    }

    func shutdown() {
        stopped = true
        job?.cancel()
    }

    static func makeOperation(for view: WKWebView, printInfo: NSPrintInfo) -> NSPrintOperation? {
        guard view.url != nil,
              let privateInfo = printInfo.copy() as? NSPrintInfo else { return nil }
        let operation = view.printOperation(with: privateInfo)
        // WebKit computes pagination on the main run loop, then renders the
        // actual print data on a print thread. Main-thread rendering is preview.
        operation.canSpawnSeparateThread = true
        if let title = view.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            operation.jobTitle = title
        }
        return operation
    }

    @MainActor private final class PrintJob: NSObject {
        let operation: NSPrintOperation
        weak var view: WKWebView?
        private weak var window: NSWindow?
        private weak var printSheet: NSWindow?
        private var presenting = false
        var completion: (() -> Void)?
        private var closeObserver: NSObjectProtocol?
        // AppKit's delegate is not owned by this API. Keep it alive until the
        // completion callback, even if its browser window has been torn down.
        private var keepAlive: PrintJob?

        init(operation: NSPrintOperation, view: WKWebView, window: NSWindow) {
            self.operation = operation
            self.view = view
            self.window = window
        }

        func start() {
            guard let window else { completion?(); completion = nil; return }
            keepAlive = self
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                                   object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
            presenting = true
            operation.runModal(for: window, delegate: self,
                               didRun: #selector(didRun(_:success:contextInfo:)), contextInfo: nil)
            presenting = false
            if keepAlive != nil { printSheet = window.attachedSheet }
        }

        func cancel() {
            // Mark rendering cancelled as well as dismissing the panel. Ending
            // only the sheet would leave a job that could still render pages.
            _ = PMSessionSetError(PMPrintSession(operation.printInfo.pmPrintSession()), OSStatus(kPMCancel))
            if presenting, printSheet == nil { printSheet = window?.attachedSheet }
            if let printSheet, printSheet.sheetParent === window { cancelSheet(printSheet) }
        }

        private func cancelSheet(_ sheet: NSWindow) {
            // The system Save as PDF panel may itself be attached to the print
            // sheet. Dismiss that child before ending its parent print sheet.
            if let child = sheet.attachedSheet { cancelSheet(child) }
            guard let parent = sheet.sheetParent else { return }
            if let panel = sheet as? NSSavePanel { panel.cancel(nil) }
            else { parent.endSheet(sheet, returnCode: .cancel) }
        }

        @objc nonisolated private func didRun(_ operation: NSPrintOperation, success: Bool,
                                             contextInfo: UnsafeMutableRawPointer?) {
            Task { @MainActor [self] in finish(operation) }
        }

        private func finish(_ operation: NSPrintOperation) {
            guard operation === self.operation else { return }
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
            printSheet = nil
            let finished = completion
            completion = nil
            finished?()
            keepAlive = nil
        }
    }
}
