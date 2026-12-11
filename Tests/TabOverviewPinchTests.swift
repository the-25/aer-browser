import AppKit
import Foundation

@main struct TabOverviewPinchTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    private typealias Pinch = TabOverviewPinch

    private static func run() throws {
        let slop = Pinch.slop
        let travel = Pinch.travel

        var resting = Pinch()
        try require(resting.action(magnification: -slop / 2, phase: .began, overviewShown: false, overTile: false) == .passThrough,
                    "Resting fingers must still reach the page")
        try require(resting.action(magnification: 0, phase: .ended, overviewShown: false, overTile: false) == .passThrough,
                    "A pinch inside the slop must never open the overview")

        var pinchIn = Pinch()
        _ = pinchIn.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        try require(pinchIn.action(magnification: -slop * 1.5, phase: .changed, overviewShown: false, overTile: false) == .begin(.enter),
                    "Pinching in past the slop must start shrinking the page")
        guard case .update(let half) = pinchIn.action(magnification: -travel / 2, phase: .changed, overviewShown: true, overTile: false) else {
            throw TestFailure(description: "A pinch in progress must report its progress")
        }
        try require(half > 0.45 && half < 0.65, "Progress must follow the fingers: \(half)")
        guard case .update(let past) = pinchIn.action(magnification: -travel, phase: .changed, overviewShown: true, overTile: false) else {
            throw TestFailure(description: "Pinching past the grid must keep reporting")
        }
        try require(past > 1 && past < 1 + Pinch.overshootLimit, "Past the grid it shrinks a little, with resistance: \(past)")
        guard case .update(let further) = pinchIn.action(magnification: -travel * 4, phase: .changed, overviewShown: true, overTile: false) else {
            throw TestFailure(description: "Pinching further must keep reporting")
        }
        try require(further > past && further < 1 + Pinch.overshootLimit, "Resistance grows and never passes its limit")
        try require(pinchIn.action(magnification: 0, phase: .ended, overviewShown: true, overTile: false) == .finish(.enter, commit: true),
                    "Releasing after the midpoint must complete the overview")

        var shortPinch = Pinch()
        _ = shortPinch.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        _ = shortPinch.action(magnification: -slop * 1.5, phase: .changed, overviewShown: false, overTile: false)
        _ = shortPinch.action(magnification: -0.005, phase: .changed, overviewShown: true, overTile: false)
        _ = shortPinch.action(magnification: -0.005, phase: .changed, overviewShown: true, overTile: false)
        try require(shortPinch.action(magnification: 0, phase: .ended, overviewShown: true, overTile: false) == .finish(.enter, commit: false),
                    "A short slow pinch must spring back to the page")

        var flick = Pinch()
        _ = flick.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        _ = flick.action(magnification: -slop * 1.5, phase: .changed, overviewShown: false, overTile: false)
        _ = flick.action(magnification: -0.04, phase: .changed, overviewShown: true, overTile: false)
        try require(flick.action(magnification: 0, phase: .ended, overviewShown: true, overTile: false) == .finish(.enter, commit: true),
                    "A quick short pinch must complete the overview")

        var regret = Pinch()
        _ = regret.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        _ = regret.action(magnification: -slop * 1.5, phase: .changed, overviewShown: false, overTile: false)
        _ = regret.action(magnification: -travel * 0.7, phase: .changed, overviewShown: true, overTile: false)
        _ = regret.action(magnification: 0.03, phase: .changed, overviewShown: true, overTile: false)
        try require(regret.action(magnification: 0, phase: .ended, overviewShown: true, overTile: false) == .finish(.enter, commit: false),
                    "Fingers moving back at release must return to the page")

        var cancelled = Pinch()
        _ = cancelled.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        _ = cancelled.action(magnification: -slop * 1.5, phase: .changed, overviewShown: false, overTile: false)
        _ = cancelled.action(magnification: -travel, phase: .changed, overviewShown: true, overTile: false)
        try require(cancelled.action(magnification: 0, phase: .cancelled, overviewShown: true, overTile: false) == .finish(.enter, commit: false),
                    "A cancelled gesture must never complete")

        var pinchOutOnPage = Pinch()
        _ = pinchOutOnPage.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        for _ in 0..<10 {
            try require(pinchOutOnPage.action(magnification: 0.1, phase: .changed, overviewShown: false, overTile: false) == .passThrough,
                        "Pinching out on a page must stay with the page")
        }

        var pinchOut = Pinch()
        try require(pinchOut.action(magnification: 0, phase: .began, overviewShown: true, overTile: true) == .consume,
                    "The overview owns every pinch shown over it")
        try require(pinchOut.action(magnification: slop * 1.5, phase: .changed, overviewShown: true, overTile: true) == .begin(.exit),
                    "Pinching out over a tile must start growing it")
        _ = pinchOut.action(magnification: travel, phase: .changed, overviewShown: true, overTile: true)
        try require(pinchOut.action(magnification: 0, phase: .ended, overviewShown: true, overTile: true) == .finish(.exit, commit: true),
                    "Releasing a full pinch out must open the tile")

        var pinchOutBetweenTiles = Pinch()
        _ = pinchOutBetweenTiles.action(magnification: 0, phase: .began, overviewShown: true, overTile: false)
        try require(pinchOutBetweenTiles.action(magnification: travel, phase: .changed, overviewShown: true, overTile: false) == .consume,
                    "Pinching out away from every tile must do nothing")

        var pinchInOnOverview = Pinch()
        _ = pinchInOnOverview.action(magnification: 0, phase: .began, overviewShown: true, overTile: true)
        try require(pinchInOnOverview.action(magnification: -travel, phase: .changed, overviewShown: true, overTile: true) == .consume,
                    "Pinching in on the overview must do nothing")

        var separate = Pinch()
        _ = separate.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        _ = separate.action(magnification: -slop * 0.9, phase: .changed, overviewShown: false, overTile: false)
        _ = separate.action(magnification: 0, phase: .ended, overviewShown: false, overTile: false)
        _ = separate.action(magnification: 0, phase: .began, overviewShown: false, overTile: false)
        try require(separate.action(magnification: -slop * 0.9, phase: .changed, overviewShown: false, overTile: false) == .passThrough,
                    "A new gesture must not inherit the previous gesture's movement")

        var stray = Pinch()
        try require(stray.action(magnification: -1, phase: .changed, overviewShown: false, overTile: false) == .passThrough,
                    "A pinch already in progress when the window appeared must not open the overview")

        print("PASS: tab overview pinch follows the fingers, completes past the midpoint or on a flick, springs back otherwise, and opens only the tile under the pointer")
    }
}
