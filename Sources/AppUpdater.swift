import AppKit

@MainActor final class AppUpdater {
    enum Request { case automatic, manual, available }

    let updateStatus = BrowserRootView.UpdateControl.Status()
    private var availableUpdate: UpdateManifest? {
        didSet { updateStatus.phase = availableUpdate == nil ? nil : .ready }
    }
    private var operation: Task<Void, Never>?
    private var isInstalling = false
    private(set) var isReplacing = false
    private(set) var didLaunchReplacement = false
    var isBusy: Bool { operation != nil }

    func check(_ request: Request, window: NSWindow, confirmRestart: @escaping @MainActor () -> Bool,
               restart: @escaping @MainActor () -> Void) {
        guard !isBusy, let identifier = Bundle.main.bundleIdentifier,
              let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        let check = UpdateCheck(currentVersion: version)
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        operation = Task { [weak window] in
            defer { operation = nil }
            do {
                let manifest: UpdateManifest?
                if request == .available {
                    guard let availableUpdate else { return }
                    manifest = availableUpdate
                } else {
                    manifest = try await check.latestVersion()
                    try Task.checkCancellation()
                    availableUpdate = manifest
                    // Launch only updates the toolbar. The menu still offers an explicit confirmation.
                    if request == .automatic { return }
                }
                try Task.checkCancellation()
                guard let window, window.isVisible else { return }
                if let manifest {
                    let inline = request == .available
                    if !inline, !(await offer(manifest, in: window)) { return }
                    try Task.checkCancellation()
                    let installer = UpdateInstaller(app: app, identifier: identifier, currentVersion: version)
                    await install(manifest, check: check, installer: installer, in: window, inline: inline,
                                  confirmRestart: confirmRestart, restart: restart)
                } else if request == .manual {
                    await showMessage("You’re up to date.", detail: AerL10n.format("You’re using aer. %@.", version), in: window)
                }
            } catch {
                if request == .manual, !Task.isCancelled, let window, window.isVisible {
                    await showMessage("Could not check for updates.", detail: error.localizedDescription, in: window)
                }
            }
        }
    }

    func cancelForQuit() -> Task<Void, Never>? {
        if didLaunchReplacement { return nil }
        operation?.cancel()
        return isInstalling ? operation : nil
    }

    func cancelInstallation() {
        guard isInstalling, !isReplacing else { return }
        operation?.cancel()
    }

    private func offer(_ manifest: UpdateManifest, in window: NSWindow) async -> Bool {
        let alert = NSAlert()
        alert.messageText = AerL10n.format("aer. %@ is available", manifest.version)
        let size = ByteCountFormatter.string(fromByteCount: manifest.size, countStyle: .file)
        alert.informativeText = AerL10n.format("Download size: %@", size)
        alert.addButton(withTitle: AerL10n.string("Update"))
        alert.addButton(withTitle: AerL10n.string("Later")).keyEquivalent = "\u{1b}"
        return await present(alert, in: window) == .alertFirstButtonReturn
    }

    private func install(_ manifest: UpdateManifest, check: UpdateCheck, installer: UpdateInstaller, in window: NSWindow, inline: Bool,
                         confirmRestart: @escaping @MainActor () -> Bool, restart: @escaping @MainActor () -> Void) async {
        isInstalling = true
        let progress = inline ? nil : UpdateProgress(version: manifest.version)
        if inline { updateStatus.phase = .downloading(0) }
        progress?.alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.cancelInstallation() }
        }
        defer { isInstalling = false; isReplacing = false }
        do {
            try await installer.install(manifest, check: check, onProgress: { [weak self, weak progress] percent in
                Task { @MainActor in
                    progress?.setPercent(percent)
                    if case let .downloading(previous) = self?.updateStatus.phase, percent > previous {
                        self?.updateStatus.phase = .downloading(percent)
                    }
                }
            }, didDownload: {
                if inline { self.updateStatus.phase = .verifying }
            }, beginReplacement: {
                try Task.checkCancellation()
                self.isReplacing = true
                if inline { self.updateStatus.phase = .installing }
                progress?.preparingToRestart()
                guard confirmRestart() else {
                    if inline { throw UpdateError.privateDownloads }
                    throw CancellationError()
                }
            })
            didLaunchReplacement = true
            availableUpdate = nil
            progress?.dismiss()
            if inline {
                updateStatus.phase = .restarting
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    try? await Task.sleep(for: .milliseconds(260))
                }
            }
            restart()
        } catch {
            isInstalling = false
            isReplacing = false
            progress?.dismiss()
            if inline { updateStatus.phase = .ready }
            if Task.isCancelled || error is CancellationError { return }
            if (error as? UpdateError) == .readOnlyLocation, let url = UpdateCheck.releasePage {
                if !NSWorkspace.shared.open(url) {
                    await showMessage("Could not open the releases page.", detail: url.absoluteString, in: window)
                }
            } else {
                await showMessage("Could not install the update.", detail: error.localizedDescription, in: window)
            }
        }
    }

    private func showMessage(_ title: String, detail: String, in window: NSWindow) async {
        guard window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = AerL10n.string(title)
        alert.informativeText = detail
        alert.addButton(withTitle: AerL10n.string("OK"))
        _ = await present(alert, in: window)
    }

    private func present(_ alert: NSAlert, in window: NSWindow) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
    }
}

@MainActor private final class UpdateProgress {
    let alert = NSAlert()
    private let bar = NSProgressIndicator()
    private let percentage = NSTextField(labelWithString: "")

    init(version: String) {
        alert.messageText = AerL10n.format("Downloading aer. %@", version)
        alert.addButton(withTitle: AerL10n.string("Cancel")).keyEquivalent = "\u{1b}"
        bar.isIndeterminate = false
        bar.maxValue = 100
        bar.setAccessibilityLabel(AerL10n.string("Update download progress"))
        percentage.alignment = .right
        percentage.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let row = NSStackView(views: [bar, percentage])
        row.spacing = 12
        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalToConstant: 225),
            percentage.widthAnchor.constraint(equalToConstant: 50)
        ])
        setPercent(0)
        row.frame = NSRect(origin: .zero, size: row.fittingSize)
        alert.accessoryView = row
    }

    func setPercent(_ value: Int) {
        guard value >= Int(bar.doubleValue) else { return }
        bar.doubleValue = Double(value)
        percentage.stringValue = AerL10n.format("%d%%", value)
    }

    func preparingToRestart() {
        setPercent(100)
        alert.messageText = AerL10n.string("Installing the update…")
        alert.buttons.first?.isEnabled = false
    }

    func dismiss() {
        alert.window.sheetParent?.endSheet(alert.window, returnCode: .stop)
    }
}
