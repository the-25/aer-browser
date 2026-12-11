import CoreGraphics
import Foundation

/// The ruler: equal gaps, equal margins, whole points and the "+" in a cell.
@main struct TabOverviewLayoutTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    private static func run() throws {
        let unit = TabOverviewLayout.unit
        for value in [TabOverviewLayout.gap, TabOverviewLayout.margin, TabOverviewLayout.searchRowHeight,
                      TabOverviewLayout.bottomInset, TabOverviewLayout.titleHeight] {
            try require(value.truncatingRemainder(dividingBy: unit) == 0, "\(value) must sit on the 8-point grid")
        }

        for width in [900.0, 1000, 1280, 1440, 1512, 1728, 2056] as [CGFloat] {
            for count in [1, 2, 4, 5, 7, 8, 9, 13] {
                let layout = TabOverviewLayout(width: width, aspect: 16 / 10, count: count)
                let frames = (0..<count).map(layout.cardFrame)
                for frame in frames {
                    try require(frame.minX == frame.minX.rounded() && frame.minY == frame.minY.rounded()
                                && frame.width == frame.width.rounded() && frame.height == frame.height.rounded(),
                                "Cards must sit on whole points: \(frame) at \(width)")
                    try require(frame.height == layout.cardHeight && frame.width == layout.cardWidth,
                                "Every card, the \"+\" included, has the same size")
                }
                for index in 0..<count where index % TabOverviewLayout.columns != 0 {
                    try require(frames[index].minX - frames[index - 1].maxX == TabOverviewLayout.gap,
                                "Horizontal gaps must be equal at \(width)")
                }
                for index in TabOverviewLayout.columns..<max(TabOverviewLayout.columns, count) {
                    try require(frames[index].minY - frames[index - TabOverviewLayout.columns].maxY == TabOverviewLayout.gap,
                                "Vertical gaps must equal horizontal gaps")
                }
                let full = TabOverviewLayout(width: width, aspect: 16 / 10, count: TabOverviewLayout.columns)
                let left = full.cardFrame(0).minX
                let right = width - full.cardFrame(TabOverviewLayout.columns - 1).maxX
                try require(left >= TabOverviewLayout.margin && abs(left - right) <= 1,
                            "Margins must be equal within a point: \(left) / \(right) at \(width)")
                try require(layout.cardFrame(count - 1) == frames[count - 1],
                            "The \"+\" occupies the last cell")
                try require(layout.pictureFrame(0).minY - layout.cardFrame(0).minY == TabOverviewLayout.titleHeight,
                            "Title bars are equally tall")
                try require(abs(layout.pictureFrame(0).width / layout.pictureFrame(0).height - 16 / 10) < 0.02,
                            "Pictures keep the pane's proportions")
            }
        }

        let tall = TabOverviewLayout(width: 1440, aspect: 16 / 10, count: 30)
        let viewport: CGFloat = 800
        try require(tall.scrollOffset(centering: 0, viewport: viewport) == 0, "The first row never scrolls")
        try require(tall.scrollOffset(centering: 29, viewport: viewport) == tall.contentHeight - viewport,
                    "The last row clamps to the end")
        let middle = tall.scrollOffset(centering: 14, viewport: viewport)
        try require(abs(tall.cardFrame(14).midY - middle - viewport / 2) <= 1, "Other rows are centred")
        print("PASS: overview grid sits on the 8-point grid with equal gaps, equal margins and the \"+\" in its cell")
    }
}
