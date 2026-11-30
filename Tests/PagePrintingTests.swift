import AppKit
import Foundation
import PDFKit
import WebKit

/// Exercises the production WebKit print path without a print dialog or printer.
@main struct PagePrintingTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    let group = CommandLine.arguments.dropFirst().first ?? "--all"
                    try require(["--all", "--core", "--generated-documents"].contains(group),
                                "Expected --all, --core, or --generated-documents")
                    if group == "--all" || group == "--core" { try await run() }
                    if group == "--all" || group == "--generated-documents" { try await generatedDocuments() }
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-print-" + UUID().uuidString,
                                                                                   isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 820, height: 600), configuration: configuration)
        let controller = PagePrintController()
        let printInfo = NSPrintInfo(dictionary: [:])
        printInfo.paperSize = NSSize(width: 300, height: 400)
        printInfo.topMargin = 20
        printInfo.bottomMargin = 20
        printInfo.leftMargin = 20
        printInfo.rightMargin = 20
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .automatic
        printInfo.isHorizontallyCentered = false
        printInfo.isVerticallyCentered = false
        let output = folder.appendingPathComponent("three-page-document.pdf")
        printInfo.jobDisposition = .save
        printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output
        try require(PagePrintController.makeOperation(for: view, printInfo: printInfo) == nil && !controller.present(view),
                    "Printing an unloaded web view must be rejected without presenting a sheet")

        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "aer isolated printing checks"
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { controller.shutdown(); view.stopLoading(); window.close() }
        view.loadHTMLString("""
            <!doctype html><html><head><title>Paginated printing fixture</title><style>
            body { margin: 0; font: 14px sans-serif; }
            .printOnly { display: none; }
            @media print {
                .screenOnly { display: none; }
                .printOnly { display: block; }
                section { break-after: page; }
                section:last-of-type { break-after: auto; }
            }
            </style></head><body>
            <p class="screenOnly">SCREEN_VISIBLE_ONLY</p>
            <section><h1>FIRST_SHEET</h1><p class="printOnly">PRINT_VISIBLE_ALPHA</p></section>
            <section><h1>MIDDLE_SHEET</h1></section>
            <section><h1>FINAL_SHEET</h1></section>
            <input id="draft" value="original">
            <script>window.printSentinel = 'preserved'; document.querySelector('#draft').value = 'unsent draft';</script>
            </body></html>
            """, baseURL: URL(string: "https://printing-fixture.invalid/"))
        try await wait("The isolated print fixture must finish loading") {
            !view.isLoading && view.title == "Paginated printing fixture"
        }
        let sharedMargins = [NSPrintInfo.shared.leftMargin, NSPrintInfo.shared.rightMargin,
                             NSPrintInfo.shared.topMargin, NSPrintInfo.shared.bottomMargin]
        guard let operation = PagePrintController.makeOperation(for: view, printInfo: printInfo) else {
            throw TestFailure(description: "A loaded document must produce a WebKit print operation")
        }
        try require(operation.printInfo !== printInfo, "A print operation must own a private copy of the caller's print settings")
        operation.printInfo.leftMargin = 21
        try require(printInfo.leftMargin == 20, "Editing one job must leave the supplied print settings unchanged")
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        let printed = try await runPrintOperation(operation, for: window)
        try require(printed, "WebKit must successfully render the paginated document directly to an owned PDF")
        guard let document = PDFDocument(url: output) else {
            throw TestFailure(description: "The print operation must create a readable PDF at its requested destination")
        }
        try require(document.pageCount == 3, "Print CSS page breaks must produce three ordinary paper pages, got \(document.pageCount)")
        for (index, marker) in ["FIRST_SHEET", "MIDDLE_SHEET", "FINAL_SHEET"].enumerated() {
            guard let page = document.page(at: index) else { throw TestFailure(description: "Printed page \(index + 1) is missing") }
            try require(page.string?.contains(marker) == true, "Printed page \(index + 1) must contain its document section")
            let bounds = page.bounds(for: .mediaBox)
            try require(abs(bounds.width - 300) < 1 && abs(bounds.height - 400) < 1,
                        "PDF output must use the print job's paper dimensions")
        }
        let text = document.string ?? ""
        try require(text.contains("PRINT_VISIBLE_ALPHA") && !text.contains("SCREEN_VISIBLE_ONLY"),
                    "Printing must honor the document's print media CSS rather than capture its screen layout")
        let state = try await view.evaluateJavaScript("window.printSentinel + ':' + document.querySelector('#draft').value") as? String
        try require(state == "preserved:unsent draft", "Printing must preserve the live document and unsent form values")
        try require(sharedMargins == [NSPrintInfo.shared.leftMargin, NSPrintInfo.shared.rightMargin,
                                      NSPrintInfo.shared.topMargin, NSPrintInfo.shared.bottomMargin],
                    "Printing must leave the user's shared print settings unchanged")
        view.removeFromSuperview()
        try require(!controller.present(view) && !controller.busy,
                    "A document without a host window must not start a print job")
        controller.invalidate(view)
        controller.shutdown()
        try require(!controller.busy, "Stopping a controller without a job must remain idle")
        print("PASS: paginated WebKit PDF, print CSS, paper size, preserved form state and private print settings")
        print("PASS: unloaded and unhosted print requests remain idle")
    }

    @MainActor private static func wait(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(predicate(), message)
    }

    /// A scheme whitelist would reject real documents generated by websites.
    @MainActor private static func generatedDocuments() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-generated-print-" + UUID().uuidString,
                                                                                   isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 820, height: 600), configuration: configuration)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { view.stopLoading(); window.close() }
        view.loadHTMLString("<html><head><title>Generated about document</title></head><body>ABOUT_PRINT_CONTENT</body></html>",
                            baseURL: nil)
        try await wait("The generated about:blank document must finish loading") {
            !view.isLoading && view.title == "Generated about document"
        }
        try require(view.url?.absoluteString == "about:blank", "The fixture must exercise an actual about:blank document")
        try await saveGeneratedDocument(view, in: window, to: folder.appendingPathComponent("about.pdf"),
                                        marker: "ABOUT_PRINT_CONTENT", description: "A loaded about:blank document")
        _ = try await view.evaluateJavaScript("""
            const content = '<html><head><title>Generated blob document</title></head><body>BLOB_PRINT_CONTENT</body></html>';
            location.href = URL.createObjectURL(new Blob([content], {type:'text/html'}));
            """)
        try await wait("The generated blob document must finish loading") {
            !view.isLoading && view.title == "Generated blob document" && view.url?.scheme == "blob"
        }
        try await saveGeneratedDocument(view, in: window, to: folder.appendingPathComponent("blob.pdf"),
                                        marker: "BLOB_PRINT_CONTENT", description: "A loaded blob document")
        print("PASS: generated about:blank and blob documents print their actual content to PDF")
    }

    @MainActor private static func saveGeneratedDocument(_ view: WKWebView, in window: NSWindow, to output: URL,
                                                       marker: String, description: String) async throws {
        let printInfo = NSPrintInfo(dictionary: [:])
        printInfo.jobDisposition = .save
        printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output
        guard let operation = PagePrintController.makeOperation(for: view, printInfo: printInfo) else {
            throw TestFailure(description: "\(description) must produce a print operation")
        }
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        let printed = try await runPrintOperation(operation, for: window)
        try require(printed, "\(description) must print without a dialog")
        guard let document = PDFDocument(url: output) else {
            throw TestFailure(description: "\(description) must create a readable PDF")
        }
        try require(document.pageCount == 1 && document.string?.contains(marker) == true,
                    "\(description) must print its rendered content")
    }

    @MainActor private static func runPrintOperation(_ operation: NSPrintOperation, for window: NSWindow) async throws -> Bool {
        let completion = PrintCompletion()
        // WebKit computes pages asynchronously on the main run loop and renders
        // actual print data on the print thread. run() would block page setup.
        RunLoop.main.perform {
            MainActor.assumeIsolated { completion.start(operation, for: window) }
        }
        try await wait("The asynchronous WebKit print operation must complete") { completion.completed }
        return completion.successful
    }

    @MainActor private final class PrintCompletion: NSObject {
        private(set) var completed = false
        private(set) var successful = false
        private var keepAlive: PrintCompletion?

        func start(_ operation: NSPrintOperation, for window: NSWindow) {
            keepAlive = self
            operation.runModal(for: window, delegate: self,
                               didRun: #selector(didRun(_:success:contextInfo:)), contextInfo: nil)
        }

        @objc nonisolated private func didRun(_ operation: NSPrintOperation, success: Bool,
                                             contextInfo: UnsafeMutableRawPointer?) {
            Task { @MainActor [self] in
                successful = success
                completed = true
                keepAlive = nil
            }
        }
    }
}
