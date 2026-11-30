import Foundation
import SwiftUI

@main struct SplitPlacementTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    private static func run() throws {
        let bounds = CGRect(x: 37, y: 96, width: 900, height: 600)
        let cases: [(CGPoint, CGRect)] = [
            (CGPoint(x: 87, y: 396), CGRect(x: 37, y: 96, width: 300, height: 600)),
            (CGPoint(x: 352, y: 396), CGRect(x: 37, y: 96, width: 450, height: 600)),
            (CGPoint(x: 622, y: 396), CGRect(x: 487, y: 96, width: 450, height: 600)),
            (CGPoint(x: 887, y: 396), CGRect(x: 637, y: 96, width: 300, height: 600)),
            (CGPoint(x: 487, y: 126), CGRect(x: 37, y: 96, width: 900, height: 200)),
            (CGPoint(x: 487, y: 306), CGRect(x: 37, y: 96, width: 900, height: 300)),
            (CGPoint(x: 487, y: 486), CGRect(x: 37, y: 396, width: 900, height: 300)),
            (CGPoint(x: 487, y: 666), CGRect(x: 37, y: 496, width: 900, height: 200))
        ]
        for (point, expected) in cases {
            guard let choice = SplitDropPlacement.resolve(at: point, in: bounds) else {
                throw TestFailure(description: "An interior pointer must offer a placement")
            }
            let actual = choice.frame(in: bounds)
            try require(abs(actual.minX - expected.minX) < 0.001 && abs(actual.minY - expected.minY) < 0.001 &&
                        abs(actual.width - expected.width) < 0.001 && abs(actual.height - expected.height) < 0.001,
                        "Placement at \(point) must preview \(expected), got \(actual)")
        }
        for point in [CGPoint(x: 0, y: 200), CGPoint(x: 100, y: 20), CGPoint(x: CGFloat.nan, y: 200)] {
            try require(SplitDropPlacement.resolve(at: point, in: bounds) == nil,
                        "Outside and nonfinite pointers must not offer a placement")
        }
        for invalid in [CGRect.zero, CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 200)] {
            try require(SplitDropPlacement.resolve(at: CGPoint(x: 1, y: 1), in: invalid) == nil,
                        "Invalid pane bounds must not offer a placement")
        }
        print("PASS: left/right/top/bottom half and third previews use the actual pane bounds without text targets")
    }
}
