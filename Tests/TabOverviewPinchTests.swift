import AppKit
import Foundation

@main struct TabOverviewPinchTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    private static func run() throws {
        let step = TabOverviewPinch.threshold / 4

        var pinchIn = TabOverviewPinch()
        try require(pinchIn.action(magnification: -step, phase: .began, overviewShown: false) == .passThrough,
                    "The start of a pinch must still reach the page")
        try require(pinchIn.action(magnification: -step, phase: .changed, overviewShown: false) == .passThrough,
                    "A small pinch must not open the overview")
        _ = pinchIn.action(magnification: -step, phase: .changed, overviewShown: false)
        try require(pinchIn.action(magnification: -step * 1.1, phase: .changed, overviewShown: false) == .open,
                    "Pinching in past the threshold must open the overview")
        try require(pinchIn.action(magnification: -step, phase: .changed, overviewShown: true) == .consume,
                    "The rest of the gesture must not act a second time")
        try require(pinchIn.action(magnification: 0, phase: .ended, overviewShown: true) == .consume,
                    "The end of an acted gesture must not reach the page")

        var pinchOutOnPage = TabOverviewPinch()
        _ = pinchOutOnPage.action(magnification: step, phase: .began, overviewShown: false)
        for _ in 0..<10 {
            try require(pinchOutOnPage.action(magnification: step, phase: .changed, overviewShown: false) == .passThrough,
                        "Pinching out on a page must never open or close the overview")
        }

        var pinchOut = TabOverviewPinch()
        try require(pinchOut.action(magnification: step, phase: .began, overviewShown: true) == .consume,
                    "The overview owns every pinch shown over it")
        _ = pinchOut.action(magnification: step * 2, phase: .changed, overviewShown: true)
        try require(pinchOut.action(magnification: step * 1.1, phase: .changed, overviewShown: true) == .close,
                    "Pinching out on the overview must open the selected tab")

        var pinchInOnOverview = TabOverviewPinch()
        _ = pinchInOnOverview.action(magnification: -step, phase: .began, overviewShown: true)
        try require(pinchInOnOverview.action(magnification: -step * 8, phase: .changed, overviewShown: true) == .consume,
                    "Pinching in on the overview must do nothing")

        var reversal = TabOverviewPinch()
        _ = reversal.action(magnification: -step * 3, phase: .began, overviewShown: false)
        try require(reversal.action(magnification: step * 2, phase: .changed, overviewShown: false) == .passThrough,
                    "Spreading the fingers back must undo the progress")
        try require(reversal.action(magnification: -step * 1.5, phase: .changed, overviewShown: false) == .passThrough,
                    "Progress must follow the net movement, not the largest one")

        var separate = TabOverviewPinch()
        _ = separate.action(magnification: -step * 3, phase: .began, overviewShown: false)
        _ = separate.action(magnification: 0, phase: .ended, overviewShown: false)
        try require(separate.action(magnification: -step * 2, phase: .began, overviewShown: false) == .passThrough,
                    "A new gesture must not inherit the previous gesture's progress")

        var cancelled = TabOverviewPinch()
        _ = cancelled.action(magnification: -step * 3, phase: .began, overviewShown: false)
        _ = cancelled.action(magnification: 0, phase: .cancelled, overviewShown: false)
        try require(cancelled.action(magnification: -step * 3, phase: .changed, overviewShown: false) == .passThrough,
                    "Events after a cancelled gesture must belong to no gesture")

        var stray = TabOverviewPinch()
        try require(stray.action(magnification: -1, phase: .changed, overviewShown: false) == .passThrough,
                    "A pinch already in progress when the window appeared must not open the overview")

        print("PASS: tab overview pinch opens once on pinch in, closes once on pinch out, and leaves other pinches alone")
    }
}
