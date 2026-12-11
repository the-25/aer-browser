import AppKit

/// Trackpad pinch for the tab overview, as in Safari: pinch in (fingers
/// together) on a page shows every tab as a card; pinch out (fingers apart)
/// on the overview opens the card under the pointer or the selected card.
/// Pure state: no window, event synthesis or model, so it is testable alone.
struct TabOverviewPinch {
    enum Action: Equatable { case passThrough, consume, open, close }

    /// Accumulated `NSEvent.magnification` needed to act; about a quarter of
    /// the page's size, so a casual two-finger touch never changes the view.
    static let threshold: CGFloat = 0.22

    private var total: CGFloat = 0
    private var tracking = false
    private var fired = false

    mutating func reset() {
        total = 0
        tracking = false
        fired = false
    }

    mutating func action(magnification: CGFloat, phase: NSEvent.Phase, overviewShown: Bool) -> Action {
        if phase.contains(.began) {
            total = 0
            fired = false
            tracking = true
        }
        // A stray event without a beginning belongs to no gesture we own.
        guard tracking else { return overviewShown ? .consume : .passThrough }
        let ending = phase.contains(.ended) || phase.contains(.cancelled)
        // One gesture acts once; its remaining events must not reach the page.
        if fired {
            if ending { reset() }
            return .consume
        }
        total += magnification
        if !overviewShown, total <= -Self.threshold {
            fired = true
            if ending { reset() }
            return .open
        }
        if overviewShown, total >= Self.threshold {
            fired = true
            if ending { reset() }
            return .close
        }
        if ending { reset() }
        // The overview owns every pinch shown over it; pages keep theirs.
        return overviewShown ? .consume : .passThrough
    }
}
