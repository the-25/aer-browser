import AppKit
import Foundation

@main struct CommandScrollZoomTests {
    @MainActor static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() throws {
        var wheel = PageZoomScrollState()
        try expect(wheel.action(deltaY: 3, modifiers: .command, timestamp: 1), .zoomIn,
                   "A coarse wheel tick must increase zoom once, rather than by its raw delta")
        try expect(wheel.action(deltaY: -3, modifiers: .command, timestamp: 1.1), .zoomOut,
                   "A coarse wheel tick in the other direction must decrease zoom once")
        try expect(wheel.action(deltaY: -3, inverted: true, modifiers: .command, timestamp: 1.2), .zoomIn,
                   "Natural scrolling must preserve physical wheel-up zoom-in")
        try expect(wheel.action(deltaY: 3, inverted: true, modifiers: .command, timestamp: 1.3), .zoomOut,
                   "Natural scrolling must preserve physical wheel-down zoom-out")

        for modifiers: NSEvent.ModifierFlags in [[], .control, .option, [.command, .control], [.command, .option]] {
            var ordinary = PageZoomScrollState()
            try expect(ordinary.action(deltaY: 3, modifiers: modifiers, timestamp: 1), .passThrough,
                       "Ordinary scrolling and other modifier shortcuts must remain available")
        }
        var horizontal = PageZoomScrollState()
        try expect(horizontal.action(deltaX: 20, deltaY: 2, precise: true, modifiers: .command, timestamp: 1), .passThrough,
                   "A mostly horizontal gesture must not zoom")

        var precise = PageZoomScrollState()
        try expect(precise.action(deltaY: 10, precise: true, phase: .began, modifiers: .command, timestamp: 1), .consume,
                   "Small precise deltas must accumulate without scrolling the page")
        try expect(precise.action(deltaY: 20, precise: true, phase: .changed, modifiers: .command, timestamp: 1.01), .consume,
                   "A trackpad must not zoom at every tiny event")
        try expect(precise.action(deltaY: 10, precise: true, phase: .changed, modifiers: .command, timestamp: 1.02), .zoomIn,
                   "Forty points must produce a zoom step")

        var reversal = PageZoomScrollState()
        _ = reversal.action(deltaY: 35, precise: true, phase: .began, modifiers: .command, timestamp: 1)
        try expect(reversal.action(deltaY: -10, precise: true, phase: .changed, modifiers: .command, timestamp: 1.01), .consume,
                   "Reversing direction must discard the old direction's remainder")
        try expect(reversal.action(deltaY: -30, precise: true, phase: .changed, modifiers: .command, timestamp: 1.02), .zoomOut,
                   "A reversal must respond after forty points in its new direction")

        var phases = PageZoomScrollState()
        _ = phases.action(deltaY: 35, precise: true, phase: .began, modifiers: .command, timestamp: 1)
        _ = phases.action(deltaY: 0, precise: true, phase: .ended, modifiers: .command, timestamp: 1.01)
        try expect(phases.action(deltaY: 5, precise: true, phase: .began, modifiers: .command, timestamp: 1.02), .consume,
                   "A new gesture must not inherit the previous gesture's remainder")
        try expect(phases.action(deltaY: 35, precise: true, phase: .changed, modifiers: .command, timestamp: 1.03), .zoomIn,
                   "The new gesture must still accumulate its own movement")
        _ = phases.action(deltaY: 35, precise: true, phase: .began, modifiers: .command, timestamp: 2)
        _ = phases.action(deltaY: 0, precise: true, phase: .cancelled, modifiers: .command, timestamp: 2.01)
        try expect(phases.action(deltaY: 5, precise: true, phase: .began, modifiers: .command, timestamp: 2.02), .consume,
                   "Cancelled gestures must discard their remainder")

        var gap = PageZoomScrollState()
        _ = gap.action(deltaY: 35, precise: true, modifiers: .command, timestamp: 1)
        try expect(gap.action(deltaY: 5, precise: true, modifiers: .command, timestamp: 6), .consume,
                   "A long gap must start a fresh unphased precise gesture")
        var released = PageZoomScrollState()
        _ = released.action(deltaY: 35, precise: true, modifiers: .command, timestamp: 1)
        _ = released.action(deltaY: 1, precise: true, modifiers: [], timestamp: 1.01)
        try expect(released.action(deltaY: 5, precise: true, modifiers: .command, timestamp: 1.02), .consume,
                   "Releasing Command must discard partial zoom movement")

        var momentum = PageZoomScrollState()
        _ = momentum.action(deltaY: 40, precise: true, phase: .began, modifiers: .command, timestamp: 1)
        _ = momentum.action(deltaY: 0, precise: true, phase: .ended, modifiers: .command, timestamp: 1.01)
        try expect(momentum.action(deltaY: 80, precise: true, momentum: .began, modifiers: [], timestamp: 1.02), .consume,
                   "A captured gesture's momentum must not zoom or start scrolling after Command is released")
        try expect(momentum.action(deltaY: 80, precise: true, momentum: .changed, modifiers: .command, timestamp: 1.03), .consume,
                   "Holding Command through momentum must not add zoom steps")
        _ = momentum.action(deltaY: 0, precise: true, momentum: .ended, modifiers: [], timestamp: 1.04)
        try expect(momentum.action(deltaY: 3, modifiers: [], timestamp: 1.1), .passThrough,
                   "Ordinary scrolling must resume after the captured momentum finishes")
        var ordinaryMomentum = PageZoomScrollState()
        try expect(ordinaryMomentum.action(deltaY: 80, precise: true, momentum: .began, modifiers: [], timestamp: 1), .passThrough,
                   "Uncaptured ordinary momentum must remain native scrolling")
        try expect(ordinaryMomentum.action(deltaY: 80, precise: true, momentum: .changed, modifiers: .command, timestamp: 1.01), .passThrough,
                   "Pressing Command midway through ordinary momentum must not zoom")

        for delta in [CGFloat.nan, .infinity, -.infinity] {
            var invalid = PageZoomScrollState()
            try expect(invalid.action(deltaY: delta, precise: true, modifiers: .command, timestamp: 1), .passThrough,
                       "Invalid vertical deltas must not enter the accumulator")
            try expect(invalid.action(deltaX: delta, deltaY: 40, precise: true, modifiers: .command, timestamp: 1.01), .passThrough,
                       "Invalid horizontal deltas must not enter the accumulator")
            try expect(invalid.action(deltaY: 5, precise: true, modifiers: .command, timestamp: 1.02), .consume,
                       "A rejected invalid event must not corrupt the next gesture")
        }
        print("PASS: Command-scroll zoom directions, wheel/trackpad accumulation, gesture resets and momentum isolation")
    }

    private static func expect(_ actual: PageZoomScrollAction, _ expected: PageZoomScrollAction,
                               _ message: String, file: String = #fileID, line: UInt = #line) throws {
        let matches: Bool
        switch (actual, expected) {
        case (.passThrough, .passThrough), (.consume, .consume), (.zoomIn, .zoomIn), (.zoomOut, .zoomOut): matches = true
        default: matches = false
        }
        try require(matches, message + " (received \(actual), expected \(expected))", file: file, line: line)
    }
}
