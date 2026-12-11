import AppKit

/// Trackpad pinch for the tab overview, as in Safari. Pinching in on a page
/// shrinks it into its tile while the fingers move; pinching out over a tile
/// grows that tile into its page. Releasing past the midpoint, or with a flick
/// toward it, completes the change; otherwise it springs back.
/// Pure state: no window, event synthesis or model, so it is testable alone.
struct TabOverviewPinch {
    enum Mode: Equatable { case enter, exit }
    enum Action: Equatable {
        case passThrough, consume
        case begin(Mode)
        case update(CGFloat)
        case finish(Mode, commit: Bool)
    }

    /// Magnification ignored before a gesture takes over, so two resting
    /// fingers never move the page.
    static let slop: CGFloat = 0.02
    /// Magnification after the slop that moves the page all the way.
    static let travel: CGFloat = 0.45
    static let commitProgress: CGFloat = 0.35
    /// How far past the grid a continued pinch in may shrink it, at most.
    static let overshootLimit: CGFloat = 0.12
    /// A last step at least this large toward the end completes a short pinch.
    static let flick: CGFloat = 0.012

    private var total: CGFloat = 0
    private var tracking = false
    private var lastStep: CGFloat = 0
    private(set) var mode: Mode?

    /// 0 where the gesture started, 1 where it completes.
    var progress: CGFloat { min(1, rawProgress) }

    /// Progress as shown: past the grid a pinch in keeps shrinking it with
    /// growing resistance, and the release springs it back.
    var displayedProgress: CGFloat {
        let raw = rawProgress
        guard mode == .enter, raw > 1 else { return min(1, raw) }
        return 1 + Self.rubberBand(raw - 1)
    }

    private var rawProgress: CGFloat {
        guard let mode else { return 0 }
        let travelled = (mode == .enter ? -total : total) - Self.slop
        return max(0, travelled / Self.travel)
    }

    /// Approaches `overshootLimit` and never passes it.
    static func rubberBand(_ excess: CGFloat) -> CGFloat {
        let limit = overshootLimit
        return limit * (1 - 1 / (excess * 1.6 / limit + 1))
    }

    mutating func reset() {
        total = 0
        tracking = false
        lastStep = 0
        mode = nil
    }

    /// - Parameter overTile: the pointer rests on a tile of the overview.
    mutating func action(magnification: CGFloat, phase: NSEvent.Phase,
                         overviewShown: Bool, overTile: Bool) -> Action {
        if phase.contains(.began) {
            reset()
            tracking = true
        }
        // The overview owns every pinch shown over it; pages keep theirs.
        let idle: Action = overviewShown ? .consume : .passThrough
        // A stray event without a beginning belongs to no gesture we own.
        guard tracking else { return idle }
        let cancelled = phase.contains(.cancelled)
        let ending = cancelled || phase.contains(.ended)
        total += magnification

        guard let mode else {
            if !ending, !overviewShown, total <= -Self.slop {
                mode = .enter
                return .begin(.enter)
            }
            if !ending, overviewShown, overTile, total >= Self.slop {
                mode = .exit
                return .begin(.exit)
            }
            if ending { reset() }
            return idle
        }

        if magnification != 0 { lastStep = mode == .enter ? -magnification : magnification }
        if ending {
            let commit = !cancelled && decides()
            reset()
            return .finish(mode, commit: commit)
        }
        return .update(displayedProgress)
    }

    private func decides() -> Bool {
        let value = progress
        // Fingers moving back at release cancel, unless almost done.
        if lastStep < -Self.flick / 2 && value < 0.9 { return false }
        if value >= Self.commitProgress { return true }
        return lastStep >= Self.flick && value >= 0.1
    }
}
