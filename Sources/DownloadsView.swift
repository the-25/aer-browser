import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Observing transfers here keeps byte updates out of the browser's page layout.
@MainActor struct DownloadsView: View {
    @ObservedObject var manager: DownloadManager
    let palette: AerPalette
    var expanded = false
    var dismiss: () -> Void = {}
    @FocusState private var keyboardActive: Bool

    var body: some View {
        DownloadsList(items: manager.items, palette: palette, cancel: manager.cancel,
                      reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
                      clearFinished: manager.clearFinished, dismiss: dismiss,
                      historyError: manager.historyError, retryHistorySaving: manager.retryHistorySaving,
                      pause: manager.pause, resume: manager.resume, retry: manager.retry, expanded: expanded)
            .focusable()
            .focusEffectDisabled()
            .focused($keyboardActive)
            .onAppear { keyboardActive = true }
            .onExitCommand { if !expanded { dismiss() } }
    }
}

struct DownloadsList: View {
    let items: [DownloadItem]
    let palette: AerPalette
    let cancel: (String) -> Void
    let reveal: (URL) -> Void
    let clearFinished: () -> Void
    var dismiss: () -> Void = {}
    var historyError: String? = nil
    var retryHistorySaving: (() -> Void)? = nil
    var pause: (String) -> Void = { _ in }
    var resume: (String) -> Void = { _ in }
    var retry: (String) -> Void = { _ in }
    var expanded = false

    private var hasFinished: Bool {
        items.contains { $0.status == .completed || $0.status == .cancelled || $0.status == .failed }
    }

    private var listHeight: CGFloat {
        min(304, items.reduce(CGFloat.zero) { $0 + rowHeight($1) })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(AerL10n.string("Downloads"))
                    .font(.system(size: expanded ? 22 : 14, weight: .semibold))
                    .accessibilityAddTraits(expanded ? .isHeader : [])
                if !items.isEmpty {
                    Text(items.count.formatted())
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.subtle)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(palette.rule.opacity(0.45), in: Capsule())
                }
                Spacer(minLength: 0)
                if !expanded {
                    Button(action: dismiss) {
                        AerIcon(.close).frame(width: 13, height: 13)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(AerControlButtonStyle(palette: palette)).foregroundStyle(palette.subtle)
                    .help(AerText.close).accessibilityLabel(AerText.close)
                    .accessibilityIdentifier("aer-downloads-close")
                }
            }
            .padding(.leading, 18).padding(.trailing, 14)
            .frame(height: expanded ? 60 : 48)

            if let historyError {
                HStack(spacing: 10) {
                    Text(AerL10n.string(historyError))
                        .font(.system(size: 10)).foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let retryHistorySaving {
                        Button(action: retryHistorySaving) {
                            Text(AerL10n.string("Try again"))
                                .fixedSize()
                                .frame(minHeight: 28)
                                .contentShape(Rectangle())
                        }
                            .buttonStyle(AerControlButtonStyle(palette: palette))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.accent)
                            .accessibilityIdentifier("aer-downloads-retry-history")
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 7)
                .accessibilityIdentifier("aer-downloads-history-error")
            }

            if items.isEmpty {
                VStack(spacing: 10) {
                    AerIcon(.download).frame(width: 27, height: 27)
                        .foregroundStyle(palette.accent)
                    Text(AerL10n.string("No downloads yet"))
                        .font(.system(size: 13, weight: .medium))
                    Text(AerL10n.string("Files you download appear here."))
                        .font(.system(size: 11)).foregroundStyle(palette.subtle)
                }
                .frame(maxWidth: .infinity).frame(height: 132)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            DownloadFileRow(item: item, palette: palette,
                                            cancel: cancel, reveal: reveal,
                                            pause: pause, resume: resume, retry: retry)
                                .frame(height: rowHeight(item))
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .frame(height: expanded ? nil : listHeight)
                Rectangle().fill(palette.rule.opacity(0.65)).frame(height: 1)
                HStack {
                    Text(AerL10n.string("Files stay on your Mac."))
                        .font(.system(size: 10)).foregroundStyle(palette.subtle)
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 8)
                    Button(action: clearFinished) {
                        Text(AerL10n.string("Clear finished"))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6).frame(minHeight: 28)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(AerControlButtonStyle(palette: palette))
                        .foregroundStyle(palette.accent)
                        .disabled(!hasFinished)
                        .accessibilityIdentifier("aer-downloads-clear")
                }
                .padding(.horizontal, 18).frame(height: 39)
            }
        }
        .frame(width: expanded ? nil : 360)
        .background(palette.floating)
        .foregroundStyle(palette.ink)
    }

    private func rowHeight(_ item: DownloadItem) -> CGFloat {
        // Failures get two lines of useful context without enlarging every row.
        item.status == .failed ? 88 : 76
    }
}

@MainActor private struct DownloadFileRow: View {
    let item: DownloadItem
    let palette: AerPalette
    let cancel: (String) -> Void
    let reveal: (URL) -> Void
    let pause: (String) -> Void
    let resume: (String) -> Void
    let retry: (String) -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: DownloadFileIcons.icon(for: item.filename))
                .resizable().interpolation(.high).scaledToFit()
                .frame(width: 31, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.filename).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .help(item.filename)
                Text(status).font(.system(size: 10))
                    .foregroundStyle(item.status == .completed ? palette.success : palette.subtle)
                    .lineLimit(item.status == .failed ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                if item.status == .downloading {
                    if let total = item.totalBytes, total > 0 {
                        ProgressView(value: Double(min(max(0, item.receivedBytes), total)), total: Double(total))
                            .progressViewStyle(.linear).tint(palette.accent)
                    } else {
                        ProgressView().progressViewStyle(.linear).tint(palette.accent)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                if item.status == .downloading {
                    transferButton(symbol: "pause", help: "Pause download", label: "Pause download: %@",
                                   identifier: "pause", action: pause)
                    cancelButton
                } else if item.status == .choosingLocation {
                    cancelButton
                } else if item.status == .paused {
                    if item.canResume {
                        resumeButton
                    }
                    cancelButton
                } else if item.status == .failed || item.status == .cancelled {
                    if item.canResume {
                        resumeButton
                    } else if item.canRetry {
                        transferButton(symbol: "arrow.clockwise", help: "Retry download", label: "Retry download: %@",
                                       identifier: "retry", action: retry)
                    } else {
                        emptyAction
                    }
                } else if item.status == .completed, let url = item.destinationURL {
                    Button { reveal(url) } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 13, weight: .regular))
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(AerControlButtonStyle(palette: palette)).foregroundStyle(palette.subtle)
                    .help(AerL10n.string("Show in Finder"))
                    .accessibilityLabel(AerL10n.string("Show in Finder"))
                    .accessibilityIdentifier("aer-download-reveal-" + item.id)
                } else {
                    emptyAction
                }
            }
        }
        .padding(.leading, 18).padding(.trailing, 14)
        .frame(maxHeight: .infinity)
        .background(hovered ? palette.rule.opacity(0.22) : Color.clear)
        .onHover { hovered = $0 }
    }

    private var status: String {
        switch item.status {
        case .choosingLocation: return AerL10n.string("Choosing location…")
        case .downloading: return transferredBytes
        case .pausing: return AerL10n.string("Pausing…")
        case .paused: return AerL10n.string("Paused") + " · " + transferredBytes
        case .completed:
            let size = item.totalBytes ?? item.receivedBytes
            return AerL10n.string("Completed") + (size > 0 ? " · " + bytes(size) : "")
        case .cancelled: return AerL10n.string("Cancelled")
        case .failed: return AerL10n.string(item.errorKey ?? "Couldn't download this file. Try again.")
        }
    }

    private var transferredBytes: String {
        let received = bytes(item.receivedBytes)
        if let total = item.totalBytes, total > 0 {
            return AerL10n.format("%@ of %@", received, bytes(total))
        }
        return received
    }

    private var cancelButton: some View {
        Button { cancel(item.id) } label: {
            AerIcon(.close).frame(width: 13, height: 13)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(AerControlButtonStyle(palette: palette)).foregroundStyle(palette.subtle)
        .help(AerL10n.string("Cancel"))
        .accessibilityLabel(AerL10n.format("Cancel download: %@", item.filename))
        .accessibilityIdentifier("aer-download-cancel-" + item.id)
    }

    private var resumeButton: some View {
        transferButton(symbol: "play", help: "Resume download", label: "Resume download: %@",
                       identifier: "resume", action: resume)
    }

    private var emptyAction: some View {
        Color.clear.frame(width: 28, height: 28).accessibilityHidden(true)
    }

    private func transferButton(symbol: String, help: String, label: String, identifier: String,
                                action: @escaping (String) -> Void) -> some View {
        Button { action(item.id) } label: {
            Image(systemName: symbol).font(.system(size: 12, weight: .regular))
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(AerControlButtonStyle(palette: palette)).foregroundStyle(palette.subtle)
        .help(AerL10n.string(help))
        .accessibilityLabel(AerL10n.format(label, item.filename))
        .accessibilityIdentifier("aer-download-" + identifier + "-" + item.id)
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
    }
}

/// The icon describes the file type, so displaying a row never reads the downloaded file.
@MainActor private enum DownloadFileIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for filename: String) -> NSImage {
        let suffix = (filename as NSString).pathExtension.lowercased()
        if let cached = cache[suffix] { return cached }
        let image = NSWorkspace.shared.icon(for: UTType(filenameExtension: suffix) ?? .data)
        // Bound the cache even if a site offers many unusual file extensions.
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[suffix] = image
        return image
    }
}
