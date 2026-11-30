import AppKit
import Combine
import Darwin
import Foundation
import WebKit

enum DownloadStatus: String, Codable, Equatable {
    case choosingLocation, downloading, pausing, paused, completed, cancelled, failed
}

struct DownloadItem: Identifiable {
    let id: String
    var filename: String
    var destinationURL: URL?
    var receivedBytes: Int64 = 0
    var totalBytes: Int64?
    var status: DownloadStatus = .choosingLocation
    var errorKey: String?
    var canResume = false
    var canRetry = false
    var sourceURL: URL?
    var updatedAt = Date().timeIntervalSince1970
}

@MainActor final class DownloadManager: NSObject, ObservableObject, WKDownloadDelegate {
    typealias DestinationChooser = (String, NSWindow?, @escaping (URL?) -> Void) -> Void

    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var lastStartedDownloadID: String?
    @Published private(set) var historyError: String?
    var downloadDirectory: URL?
    var askDownloadLocation = true
    private let destinationChooser: DestinationChooser?
    private let historyStore: CoreStore?
    private let recoveryStore: DownloadRecoveryStore?
    private var websiteDataStore: WKWebsiteDataStore?
    private var recoveryWebView: WKWebView?
    private var historyRestored: Bool
    private var historyNeedsRepair = false
    private var historyReloading = false
    private var historySaveRevision = 0
    private var recoverySavingFailed = false
    private var transfers: [ObjectIdentifier: Transfer] = [:]
    private var recoveries: [String: DownloadRecoveryState] = [:]
    private var pendingStarts: [UUID: PendingStart] = [:]
    private var quiescenceCompletions: [() -> Void] = []
    private static let maximumAutomaticBytes: Int64 = 256 * 1024 * 1024
    private static let minimumFreeBytes: Int64 = 512 * 1024 * 1024
    private static let maximumAutomaticTransfers = 2
    private static let automaticLimitError = "Automatic download stopped. Check the file size and free disk space."

    private enum StopIntent { case pause, discard }
    private final class PendingStart {
        let id: String
        let recovery: DownloadRecoveryState?
        var stopIntent: StopIntent?
        init(id: String, recovery: DownloadRecoveryState?) { self.id = id; self.recovery = recovery }
    }
    private final class Transfer {
        let id: String
        let download: WKDownload
        weak var window: NSWindow?
        var destinationCompletion: ((URL?) -> Void)?
        var panel: NSSavePanel?
        var observations: [NSKeyValueObservation] = []
        var stopIntent: StopIntent?
        var usesRecoveryView = false
        var explicitlyRequested = false
        var automaticDirectory: URL?
        var nextCapacityCheck: Int64 = 0
        init(id: String, download: WKDownload, window: NSWindow?) {
            self.id = id; self.download = download; self.window = window
        }
    }

    init(websiteDataStore: WKWebsiteDataStore? = nil, historyStore: CoreStore? = nil,
         recoveryDirectory: URL? = nil, destinationChooser: DestinationChooser? = nil) {
        self.websiteDataStore = websiteDataStore
        self.historyStore = historyStore
        self.recoveryStore = recoveryDirectory.map { DownloadRecoveryStore(directoryURL: $0) }
        self.historyRestored = historyStore == nil
        self.destinationChooser = destinationChooser
        super.init()
    }

    var activeCount: Int {
        items.filter { $0.status == .choosingLocation || $0.status == .downloading || $0.status == .pausing }.count
    }

    var hasPendingTransfers: Bool { !transfers.isEmpty || !pendingStarts.isEmpty }

    func hasActiveTransfer(from webView: WKWebView) -> Bool {
        transfers.values.contains { $0.download.webView === webView }
    }

    func restoreHistory(_ records: [DownloadHistoryRecord], damaged: Bool) {
        guard !historyRestored else { return }
        historyRestored = true
        historyNeedsRepair = damaged
        mergeHistory(records)
        if damaged { historyError = "Couldn't load download history. Try again." }
        // A partial snapshot must never replace unreadable database rows.
        if !damaged { persistHistory() }
    }

    private func mergeHistory(_ records: [DownloadHistoryRecord]) {
        var restored: [DownloadItem] = []
        let currentIDs = Set(items.map(\.id))
        for record in records.prefix(200) where !currentIDs.contains(record.id) {
            var item = DownloadItem(id: record.id, filename: Self.safeFilename(record.filename),
                                    destinationURL: record.destinationURL, receivedBytes: max(0, record.receivedBytes),
                                    totalBytes: record.totalBytes, status: DownloadStatus(rawValue: record.status) ?? .failed)
            item.sourceURL = Self.safeSourceURL(record.sourceURL)
            item.canRetry = item.sourceURL != nil
            item.updatedAt = record.updatedAt
            if let key = record.resumeKey, let destination = record.destinationURL, let recoveryStore {
                do {
                    let recovery = try recoveryStore.load(key: key, expectedID: record.id, expectedDestination: destination)
                    if recovery.resumeData != nil, try recovery.partialIsUnchanged(), try recovery.destinationIsUnchanged(),
                       item.status == .paused || item.status == .failed {
                        recoveries[item.id] = recovery
                        item.canResume = true
                    } else {
                        recovery.removeOwnedPartial()
                        recoveryStore.remove(key: key)
                        if item.status != .completed && item.status != .cancelled { item.status = .failed }
                    }
                } catch {
                    if item.status != .completed && item.status != .cancelled { item.status = .failed }
                }
            }
            if item.status == .choosingLocation || item.status == .downloading || item.status == .pausing || (item.status == .paused && !item.canResume) {
                item.status = .failed
            }
            if item.status == .failed { item.errorKey = "Couldn't download this file. Try again." }
            restored.append(item)
        }
        items.append(contentsOf: restored)
        _ = boundHistory()
    }

    func retryHistorySaving() {
        guard !historyReloading else { return }
        if historyNeedsRepair, let historyStore {
            historyReloading = true
            Task { [weak self] in
                guard let self else { return }
                do {
                    let snapshot = try await historyStore.execute(["op": "snapshot"])
                    self.historyReloading = false
                    guard !snapshot.downloadHistoryDamaged else {
                        self.historyError = "Couldn't load download history. Try again."
                        return
                    }
                    self.mergeHistory(snapshot.downloads)
                    self.historyNeedsRepair = false
                    self.retryHistorySaving()
                } catch {
                    self.historyReloading = false
                    self.historyError = "Couldn't load download history. Try again."
                }
            }
            return
        }
        recoverySavingFailed = false
        for recovery in recoveries.values { saveRecovery(recovery) }
        persistHistory()
    }

    func adopt(_ download: WKDownload, from webView: WKWebView, explicitlyRequested: Bool = false) {
        guard transfers[ObjectIdentifier(download)] == nil else { return }
        guard boundHistory(reserving: 1) else {
            // All retained rows have a native writer. Track rejection until its
            // cancellation callback so shutdown still waits for quiescence.
            let id = UUID().uuidString
            attach(download, id: id, window: nil)
            if let transfer = transfer(for: id) { stop(transfer, intent: .discard) }
            historyError = "Too many active downloads. Try again when one finishes."
            return
        }
        if websiteDataStore == nil { websiteDataStore = webView.configuration.websiteDataStore }
        let id = UUID().uuidString
        let filename = Self.safeFilename(download.originalRequest?.url?.lastPathComponent ?? "Download")
        var item = DownloadItem(id: id, filename: filename)
        item.sourceURL = Self.retryURL(for: download.originalRequest)
        item.canRetry = item.sourceURL != nil
        items.insert(item, at: 0)
        attach(download, id: id, window: webView.window)
        transfers[ObjectIdentifier(download)]?.explicitlyRequested = explicitlyRequested
        persistHistory()
    }

    func pause(_ id: String) {
        guard let index = index(of: id), items[index].status == .downloading else { return }
        items[index].status = .pausing
        changed(id)
        if let pending = pendingStarts.values.first(where: { $0.id == id }) { pending.stopIntent = .pause; return }
        guard let transfer = transfer(for: id) else { return }
        stop(transfer, intent: .pause)
    }

    func resume(_ id: String) {
        guard let index = index(of: id), items[index].canResume,
              items[index].status == .paused || items[index].status == .failed,
              let recovery = recoveries[id], let data = recovery.resumeData else { return }
        do {
            guard recovery.pathsAreValid, try recovery.partialIsUnchanged(), try recovery.destinationIsUnchanged() else {
                invalidateRecovery(id, errorKey: "The destination changed. Choose another location.")
                return
            }
        } catch {
            invalidateRecovery(id, errorKey: "Couldn't save this file. Choose another location.")
            return
        }
        items[index].status = .downloading
        items[index].canResume = false
        items[index].errorKey = nil
        changed(id)
        let token = UUID()
        let pending = PendingStart(id: id, recovery: recovery)
        pendingStarts[token] = pending
        let detachedStore = recoveryStore
        recoveryView().resumeDownload(fromResumeData: data) { [weak self, pending] download in
            guard let self else {
                download.cancel { _ in
                    pending.recovery?.removeOwnedPartial()
                    if let key = pending.recovery?.key { detachedStore?.remove(key: key) }
                }
                return
            }
            self.started(download, token: token)
        }
    }

    func retry(_ id: String) {
        guard let index = index(of: id), items[index].status == .failed || items[index].status == .cancelled,
              let source = Self.safeSourceURL(items[index].sourceURL), transfer(for: id) == nil,
              !pendingStarts.values.contains(where: { $0.id == id }) else { return }
        discardRecovery(id)
        items[index].status = .choosingLocation
        items[index].destinationURL = nil
        items[index].receivedBytes = 0
        items[index].totalBytes = nil
        items[index].errorKey = nil
        items[index].canResume = false
        changed(id)
        let token = UUID()
        pendingStarts[token] = PendingStart(id: id, recovery: nil)
        recoveryView().startDownload(using: URLRequest(url: source)) { [weak self] download in
            guard let self else { download.cancel(nil); return }
            self.started(download, token: token)
        }
    }

    func cancel(_ id: String) {
        guard let index = index(of: id), items[index].status != .completed else { return }
        items[index].status = .cancelled
        items[index].canResume = false
        items[index].errorKey = nil
        changed(id)
        if let pending = pendingStarts.values.first(where: { $0.id == id }) { pending.stopIntent = .discard; return }
        if let transfer = transfer(for: id) { stop(transfer, intent: .discard) }
        else { discardRecovery(id); persistHistory(); finishQuiescenceIfNeeded() }
    }

    func clearFinished() {
        let ids = items.filter { $0.status == .completed || $0.status == .cancelled || $0.status == .failed }.map(\.id)
        for id in ids { cancel(id); discardRecoveryWhenIdle(id) }
        items.removeAll { ids.contains($0.id) }
        persistHistory()
    }

    func pauseAll(completion: @escaping () -> Void) {
        quiescenceCompletions.append(completion)
        let rows = items
        for item in rows {
            if item.status == .downloading { pause(item.id) }
            else if item.status == .choosingLocation { cancel(item.id) }
        }
        finishQuiescenceIfNeeded()
    }

    func cancelAll(completion: @escaping () -> Void) {
        quiescenceCompletions.append(completion)
        let ids = items.filter { $0.status != .completed }.map(\.id)
        for id in ids { cancel(id) }
        finishQuiescenceIfNeeded()
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard let transfer = transfers[ObjectIdentifier(download)], let index = index(of: transfer.id),
              items[index].status == .choosingLocation else { completionHandler(nil); return }
        let filename = Self.safeFilename(suggestedFilename)
        items[index].filename = filename
        items[index].totalBytes = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        transfer.destinationCompletion = completionHandler
        var automaticallyChosen = false
        let chosen: (URL?) -> Void = { [weak self, weak transfer] url in
            guard let self, let transfer, let index = self.index(of: transfer.id),
                  self.items[index].status == .choosingLocation, let completion = transfer.destinationCompletion else { return }
            transfer.destinationCompletion = nil
            transfer.panel = nil
            guard let url else {
                self.items[index].status = .cancelled
                completion(nil)
                self.changed(transfer.id)
                self.release(transfer)
                return
            }
            let destination = url.standardizedFileURL
            guard destination.isFileURL, !destination.lastPathComponent.isEmpty,
                  FileManager.default.isWritableFile(atPath: destination.deletingLastPathComponent().path) else {
                self.destinationFailed(transfer, completion: completion)
                return
            }
            do {
                let snapshot = try DownloadFileSnapshot.read(destination)
                if automaticallyChosen && snapshot != nil {
                    self.destinationFailed(transfer, completion: completion)
                    return
                }
                let partial = destination.deletingLastPathComponent().appendingPathComponent(".aer-download-" + UUID().uuidString + ".partial")
                self.recoveries[transfer.id] = DownloadRecoveryState(id: transfer.id, key: UUID().uuidString,
                    partialURL: partial, destinationURL: destination, destinationSnapshot: snapshot,
                    partialSnapshot: nil, resumeData: nil)
                self.items[index].destinationURL = destination
                self.items[index].filename = destination.lastPathComponent
                self.items[index].status = .downloading
                self.lastStartedDownloadID = transfer.id
                self.changed(transfer.id)
                completion(partial)
            } catch { self.destinationFailed(transfer, completion: completion) }
        }
        if let destinationChooser {
            destinationChooser(filename, transfer.window, chosen)
            return
        }
        if !askDownloadLocation, !transfer.usesRecoveryView,
                let directory = downloadDirectory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
                FileManager.default.isWritableFile(atPath: directory.path) {
            let active = transfers.values.filter { $0.automaticDirectory != nil }.count
            let reservation = Int64(active + 1) * Self.maximumAutomaticBytes
            if active < Self.maximumAutomaticTransfers,
               !transfer.explicitlyRequested || response.expectedContentLength >= 0,
               response.expectedContentLength <= Self.maximumAutomaticBytes,
               Self.hasDiskSpace(in: directory, reserve: reservation) {
                transfer.automaticDirectory = directory
                automaticallyChosen = true
                chosen(automaticDestination(for: filename, in: directory))
                return
            }
            if !transfer.explicitlyRequested {
                fail(transfer.id, errorKey: Self.automaticLimitError)
                transfer.destinationCompletion = nil
                completionHandler(nil)
                release(transfer)
                return
            }
        }
        guard transfer.window?.attachedSheet == nil,
              !transfers.values.contains(where: { $0.panel != nil && $0.window === transfer.window }) else {
            chosen(nil)
            return
        }
        let panel = NSSavePanel()
        panel.title = AerL10n.string("Save download")
        panel.prompt = AerL10n.string("Save")
        panel.nameFieldStringValue = filename
        panel.directoryURL = downloadDirectory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        transfer.panel = panel
        if let window = transfer.window { panel.beginSheetModal(for: window) { chosen($0 == .OK ? panel.url : nil) } }
        else { panel.begin { chosen($0 == .OK ? panel.url : nil) } }
    }

    private func automaticDestination(for filename: String, in directory: URL) -> URL {
        let name = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = directory.appendingPathComponent(filename)
        var suffix = 1
        let occupied = Set(items.filter {
            [.choosingLocation, .downloading, .paused, .pausing].contains($0.status)
        }.compactMap(\.destinationURL))
        while FileManager.default.fileExists(atPath: candidate.path) || occupied.contains(candidate) {
            let numbered = "\(name) \(suffix)" + (ext.isEmpty ? "" : ".\(ext)")
            candidate = directory.appendingPathComponent(numbered)
            suffix += 1
        }
        return candidate
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let transfer = transfers[ObjectIdentifier(download)], transfer.stopIntent == nil,
              let index = index(of: transfer.id), items[index].status == .downloading,
              let recovery = recoveries[transfer.id] else { return }
        defer { release(transfer) }
        capturePartialIdentity(transfer.id)
        do {
            guard let partial = try DownloadFileSnapshot.read(recovery.partialURL), partial.isRegular,
                  recovery.partialSnapshot.map({ partial.sameIdentity(as: $0) }) ?? true else {
                discardRecovery(transfer.id); fail(transfer.id, errorKey: "Couldn't save this file. Choose another location."); return
            }
            if let directory = transfer.automaticDirectory,
               (partial.size > Self.maximumAutomaticBytes || !Self.hasDiskSpace(in: directory)) {
                discardRecovery(transfer.id)
                fail(transfer.id, errorKey: Self.automaticLimitError)
                return
            }
            guard try recovery.destinationIsUnchanged() else {
                discardRecovery(transfer.id); fail(transfer.id, errorKey: "The destination changed. Choose another location."); return
            }
            let result = recovery.destinationSnapshot == nil
                ? renamex_np(recovery.partialURL.path, recovery.destinationURL.path, UInt32(RENAME_EXCL))
                : rename(recovery.partialURL.path, recovery.destinationURL.path)
            guard result == 0 else {
                discardRecovery(transfer.id); fail(transfer.id, errorKey: "Couldn't save this file. Choose another location."); return
            }
            items[index].receivedBytes = Int64(partial.size)
            items[index].totalBytes = Int64(partial.size)
            items[index].status = .completed
            items[index].canResume = false
            discardRecovery(transfer.id)
            changed(transfer.id)
        } catch {
            discardRecovery(transfer.id)
            fail(transfer.id, errorKey: "Couldn't save this file. Choose another location.")
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let transfer = transfers[ObjectIdentifier(download)], transfer.stopIntent == nil,
              let index = index(of: transfer.id) else { return }
        if items[index].status == .downloading { recordProgress(download, at: index) }
        if let directory = transfer.automaticDirectory,
           (!withinAutomaticSize(download) || !Self.hasDiskSpace(in: directory)) {
            discardRecovery(transfer.id)
            fail(transfer.id, errorKey: Self.automaticLimitError)
            release(transfer)
            return
        }
        items[index].status = .failed
        items[index].errorKey = "Couldn't download this file. Try again."
        if !captureStoppedRecovery(transfer.id, resumeData: resumeData) { discardRecovery(transfer.id) }
        changed(transfer.id)
        release(transfer)
    }

    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }

    private func attach(_ download: WKDownload, id: String, window: NSWindow?, usesRecoveryView: Bool = false) {
        let transfer = Transfer(id: id, download: download, window: window)
        transfer.usesRecoveryView = usesRecoveryView
        transfers[ObjectIdentifier(download)] = transfer
        download.delegate = self
        let changed: () -> Void = { [weak self, weak download] in
            DispatchQueue.main.async { [weak self, weak download] in
                guard let self, let download else { return }
                self.updateProgress(download)
            }
        }
        transfer.observations = [
            download.progress.observe(\.completedUnitCount, options: [.new]) { _, _ in changed() },
            download.progress.observe(\.totalUnitCount, options: [.new]) { _, _ in changed() }
        ]
    }

    private func started(_ download: WKDownload, token: UUID) {
        guard let pending = pendingStarts.removeValue(forKey: token) else { download.cancel(nil); return }
        attach(download, id: pending.id, window: nil, usesRecoveryView: true)
        guard let transfer = transfer(for: pending.id) else { return }
        if let recovery = pending.recovery { recoveries[pending.id] = recovery }
        if let intent = pending.stopIntent { stop(transfer, intent: intent) }
        else if index(of: pending.id) == nil { stop(transfer, intent: .discard) }
    }

    private func recoveryView() -> WKWebView {
        if let recoveryWebView { return recoveryWebView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = websiteDataStore ?? WKWebsiteDataStore.nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        recoveryWebView = view
        return view
    }

    private func stop(_ transfer: Transfer, intent: StopIntent) {
        if transfer.stopIntent != nil {
            if intent == .discard { transfer.stopIntent = .discard }
            return
        }
        transfer.stopIntent = intent
        capturePartialIdentity(transfer.id)
        closeDestinationPrompt(for: transfer)
        let detachedRecovery = recoveries[transfer.id]
        let detachedStore = recoveryStore
        transfer.download.cancel { [weak self, transfer] data in
            guard let self else {
                // Keep cleanup alive even if a caller releases the manager
                // before an already requested cancellation has completed.
                detachedRecovery?.removeOwnedPartial()
                if let key = detachedRecovery?.key { detachedStore?.remove(key: key) }
                transfer.download.delegate = nil
                return
            }
            self.capturePartialIdentity(transfer.id)
            if transfer.stopIntent == .pause, let index = self.index(of: transfer.id) {
                if self.captureStoppedRecovery(transfer.id, resumeData: data) {
                    self.items[index].status = .paused
                    self.items[index].errorKey = nil
                } else {
                    self.discardRecovery(transfer.id)
                    self.items[index].status = .failed
                    self.items[index].errorKey = "Couldn't download this file. Try again."
                }
                self.changed(transfer.id)
            } else {
                self.capturePartialIdentity(transfer.id)
                self.discardRecovery(transfer.id)
                self.persistHistory()
            }
            self.release(transfer)
        }
    }

    private func captureStoppedRecovery(_ id: String, resumeData: Data?) -> Bool {
        guard var recovery = recoveries[id], let data = resumeData, !data.isEmpty,
              let snapshot = try? DownloadFileSnapshot.read(recovery.partialURL), snapshot.isRegular,
              recovery.partialSnapshot.map({ snapshot.sameIdentity(as: $0) }) ?? true else { return false }
        recovery.partialSnapshot = snapshot
        recovery.resumeData = data
        recoveries[id] = recovery
        if let index = index(of: id) { items[index].receivedBytes = Int64(snapshot.size); items[index].canResume = true }
        saveRecovery(recovery)
        return true
    }

    private func capturePartialIdentity(_ id: String) {
        guard var recovery = recoveries[id], recovery.partialSnapshot == nil,
              let snapshot = try? DownloadFileSnapshot.read(recovery.partialURL), snapshot.isRegular else { return }
        recovery.partialSnapshot = snapshot
        recoveries[id] = recovery
        saveRecovery(recovery)
        persistHistory()
    }

    private func updateProgress(_ download: WKDownload) {
        guard let transfer = transfers[ObjectIdentifier(download)], let index = index(of: transfer.id),
              transfer.stopIntent == nil, items[index].status == .downloading else { return }
        recordProgress(download, at: index)
        guard let directory = transfer.automaticDirectory else { return }
        let received = items[index].receivedBytes
        let withinSize = withinAutomaticSize(download)
        if withinSize, received < transfer.nextCapacityCheck { return }
        if withinSize, Self.hasDiskSpace(in: directory) {
            transfer.nextCapacityCheck = received + 8 * 1024 * 1024
        } else {
            fail(transfer.id, errorKey: Self.automaticLimitError)
            stop(transfer, intent: .discard)
        }
    }

    private func recordProgress(_ download: WKDownload, at index: Int) {
        items[index].receivedBytes = max(0, download.progress.completedUnitCount)
        if download.progress.totalUnitCount > 0 { items[index].totalBytes = download.progress.totalUnitCount }
        capturePartialIdentity(items[index].id)
    }

    private func withinAutomaticSize(_ download: WKDownload) -> Bool {
        download.progress.completedUnitCount <= Self.maximumAutomaticBytes &&
            download.progress.totalUnitCount <= Self.maximumAutomaticBytes
    }

    private static func hasDiskSpace(in directory: URL, reserve: Int64 = 0) -> Bool {
        guard let info = try? FileManager.default.attributesOfFileSystem(forPath: directory.path),
              let free = info[.systemFreeSize] as? NSNumber else { return false }
        return free.int64Value >= minimumFreeBytes + reserve
    }

    private func destinationFailed(_ transfer: Transfer, completion: (URL?) -> Void) {
        fail(transfer.id, errorKey: "Couldn't save this file. Choose another location.")
        completion(nil)
        release(transfer)
    }

    private func invalidateRecovery(_ id: String, errorKey: String) {
        discardRecovery(id)
        fail(id, errorKey: errorKey)
    }

    private func fail(_ id: String, errorKey: String) {
        guard let index = index(of: id) else { return }
        items[index].status = .failed
        items[index].canResume = false
        items[index].errorKey = errorKey
        changed(id)
    }

    private func discardRecoveryWhenIdle(_ id: String) {
        guard transfer(for: id) == nil, !pendingStarts.values.contains(where: { $0.id == id }) else { return }
        discardRecovery(id)
    }

    private func discardRecovery(_ id: String) {
        guard let recovery = recoveries.removeValue(forKey: id) else { return }
        recovery.removeOwnedPartial()
        recoveryStore?.remove(key: recovery.key)
        if let index = index(of: id) { items[index].canResume = false }
    }

    private func saveRecovery(_ recovery: DownloadRecoveryState) {
        guard let recoveryStore else { return }
        do { try recoveryStore.save(recovery) }
        catch { recoverySavingFailed = true; historyError = "Couldn't save download history. Try again." }
    }

    private func release(_ transfer: Transfer) {
        transfer.observations.removeAll()
        transfer.download.delegate = nil
        transfers.removeValue(forKey: ObjectIdentifier(transfer.download))
        closeDestinationPrompt(for: transfer)
        finishQuiescenceIfNeeded()
    }

    private func closeDestinationPrompt(for transfer: Transfer) {
        let completion = transfer.destinationCompletion
        let panel = transfer.panel
        transfer.destinationCompletion = nil
        transfer.panel = nil
        completion?(nil)
        panel?.cancel(nil)
    }

    private func finishQuiescenceIfNeeded() {
        if pendingStarts.isEmpty && !transfers.values.contains(where: \.usesRecoveryView) { recoveryWebView = nil }
        guard transfers.isEmpty, pendingStarts.isEmpty else { return }
        let completions = quiescenceCompletions
        quiescenceCompletions.removeAll()
        for completion in completions { completion() }
    }

    private func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }
    private func transfer(for id: String) -> Transfer? { transfers.values.first { $0.id == id } }
    private func changed(_ id: String) {
        if let index = index(of: id) { items[index].updatedAt = Date().timeIntervalSince1970 }
        persistHistory()
    }

    /// Keep owned recovery files represented by visible rows. Terminal history
    /// goes first; idle recoverable rows are evicted only when the cap requires
    /// it, and their owned scratch/sidecar are discarded together.
    @discardableResult private func boundHistory(reserving slots: Int = 0) -> Bool {
        let limit = max(0, 200 - slots)
        let activeIDs = Set(transfers.values.map(\.id) + pendingStarts.values.map(\.id))
        while items.count > limit {
            let candidates = items.enumerated().filter {
                !activeIDs.contains($0.element.id) && $0.element.status != .choosingLocation &&
                $0.element.status != .downloading && $0.element.status != .pausing
            }
            let terminal = candidates.filter { $0.element.status != .paused && !$0.element.canResume }
            let pool = terminal.isEmpty ? candidates : terminal
            guard let oldest = pool.min(by: {
                if $0.element.updatedAt == $1.element.updatedAt { return $0.offset > $1.offset }
                return $0.element.updatedAt < $1.element.updatedAt
            }) else { return false }
            discardRecovery(oldest.element.id)
            items.remove(at: oldest.offset)
        }
        return true
    }

    private func persistHistory(clearError: Bool = true) {
        guard historyRestored else { return }
        guard boundHistory(), !historyNeedsRepair, let historyStore else { return }
        let records = items.map { item in
            DownloadHistoryRecord(id: item.id, filename: Self.safeFilename(item.filename), destinationURL: item.destinationURL,
                sourceURL: item.sourceURL, receivedBytes: item.receivedBytes, totalBytes: item.totalBytes,
                status: item.status.rawValue, resumeKey: recoveries[item.id]?.key, updatedAt: item.updatedAt)
        }
        do {
            let data = try JSONEncoder().encode(records)
            let json = try JSONSerialization.jsonObject(with: data)
            historySaveRevision += 1
            let revision = historySaveRevision
            historyStore.submit(["op": "download_history_save", "downloads": json]) { [weak self] result in
                DispatchQueue.main.async { [weak self] in
                    guard let self, revision == self.historySaveRevision else { return }
                    switch result {
                    case .success: if clearError && !self.recoverySavingFailed { self.historyError = nil }
                    case .failure: self.historyError = "Couldn't save download history. Try again."
                    }
                }
            }
        } catch { historyError = "Couldn't save download history. Try again." }
    }

    private static func retryURL(for request: URLRequest?) -> URL? {
        guard let request, (request.httpMethod ?? "GET").uppercased() == "GET",
              request.httpBody == nil, request.httpBodyStream == nil else { return nil }
        return safeSourceURL(request.url)
    }

    private static func safeSourceURL(_ url: URL?) -> URL? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.absoluteString.utf8.count <= 8192, url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func safeFilename(_ suggested: String) -> String {
        var name = (suggested as NSString).lastPathComponent.components(separatedBy: .controlCharacters).joined()
            .replacingOccurrences(of: "\\", with: "_")
        if name.isEmpty || name == "." || name == ".." || name == "/" { return "Download" }
        name = String(name.prefix(240))
        while name.utf8.count > 960 { name.removeLast() }
        return name.isEmpty ? "Download" : name
    }
}
