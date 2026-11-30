import AppKit
import QuartzCore
import SwiftUI

@main enum DownloadArrivalTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let delegate = ArrivalTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    @MainActor static func verify() async throws {
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 280),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Verify native animation")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 280))
        container.wantsLayer = true
        window.contentView = container
        let view = DownloadArrivalView()
        view.frame = container.bounds
        container.addSubview(view)
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let target = CGRect(x: 440, y: 14, width: 32, height: 32)
        let canvas = CGSize(width: 500, height: 280)
        let palette = AerPalette(.light)
        view.update(id: nil, target: target, canvas: canvas, headerHeight: 96, palette: palette, reduceMotion: false)
        view.update(id: "saved-file", target: target, canvas: canvas, headerHeight: 96, palette: palette, reduceMotion: false)
        CATransaction.flush()
        guard let token = view.layer?.sublayers?.first, token.animation(forKey: "arrival") != nil else {
            throw TestFailure(description: "A saved file must install its native motion")
        }
        try require(view.hitTest(NSPoint(x: 100, y: 100)) == nil, "Flight must never intercept page input")
        try await Task.sleep(for: .milliseconds(100))
        guard let presentation = token.presentation() else { throw TestFailure(description: "Native flight must have a rendered presentation layer") }
        let point = presentation.position
        try require(point.x > target.midX - 108 && point.x < target.midX && point.y > target.midY,
                    "Native file must be moving toward the actual toolbar destination: \(point)")
        try await Task.sleep(for: .milliseconds(600))
        try require((view.layer?.sublayers ?? []).isEmpty, "Completed native flight and pulse must clean their layers")
        view.update(id: "saved-file", target: target, canvas: canvas, headerHeight: 96, palette: palette, reduceMotion: false)
        try require((view.layer?.sublayers ?? []).isEmpty, "Progress/layout updates must not replay an old arrival")
        view.update(id: "reduced", target: target, canvas: canvas, headerHeight: 96, palette: palette, reduceMotion: true)
        try require(view.layer?.sublayers?.count == 1 && view.layer?.sublayers?.first?.animation(forKey: "arrival") == nil,
                    "Reduce Motion must replace flight with only the toolbar highlight")
        try await Task.sleep(for: .milliseconds(300))
        try require((view.layer?.sublayers ?? []).isEmpty, "Reduced-motion highlight must also clean up")
        print("PASS: rendered native file flight reaches toolbar, never intercepts input, cleans up, avoids replay and respects Reduce Motion")
    }
}
@MainActor private final class ArrivalTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { do { try await DownloadArrivalTests.verify(); NSApp.terminate(nil) }
               catch { reportTestFailure(error) } }
    }
}
