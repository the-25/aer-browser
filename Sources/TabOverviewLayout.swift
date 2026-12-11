import CoreGraphics
import Foundation

/// Geometry of the tab overview, shared by the resting grid and the pinch
/// transition so both draw every card at exactly the same place.
/// Every spacing is a multiple of the 8-point unit; only the card width is
/// free, and the space it leaves is split evenly between the two margins.
struct TabOverviewLayout: Equatable {
    static let unit: CGFloat = 8
    static let columns = 4
    /// Space between cards, horizontally and vertically.
    static let gap: CGFloat = 3 * unit
    /// Smallest outer margin, left and right.
    static let margin: CGFloat = 4 * unit
    /// The row above the grid that holds "Search Tabs".
    static let searchRowHeight: CGFloat = 8 * unit
    static let bottomInset: CGFloat = 4 * unit
    static let titleHeight: CGFloat = 4 * unit
    static let cornerRadius: CGFloat = 12

    let width: CGFloat
    /// Width over height of the page's pane; every picture keeps it.
    let aspect: CGFloat
    /// Cards including the "+" cell, which is always last.
    let count: Int

    init(width: CGFloat, aspect: CGFloat, count: Int) {
        self.width = max(0, width)
        self.aspect = min(2.4, max(0.8, aspect.isFinite && aspect > 0 ? aspect : 16 / 10))
        self.count = max(0, count)
    }

    var cardWidth: CGFloat {
        let free = width - 2 * Self.margin - CGFloat(Self.columns - 1) * Self.gap
        return max(1, floor(free / CGFloat(Self.columns)))
    }

    var pictureHeight: CGFloat { max(1, (cardWidth / aspect).rounded()) }
    var cardHeight: CGFloat { Self.titleHeight + pictureHeight }

    /// Left margin: equal to the right one, rounded to whole points.
    var leading: CGFloat {
        let used = CGFloat(Self.columns) * cardWidth + CGFloat(Self.columns - 1) * Self.gap
        return floor((width - used) / 2)
    }

    var rows: Int { count == 0 ? 0 : (count + Self.columns - 1) / Self.columns }

    var contentHeight: CGFloat {
        guard rows > 0 else { return Self.searchRowHeight + Self.bottomInset }
        return Self.searchRowHeight + CGFloat(rows) * cardHeight + CGFloat(rows - 1) * Self.gap + Self.bottomInset
    }

    /// A whole card: title bar and picture, in content coordinates.
    func cardFrame(_ index: Int) -> CGRect {
        let column = index % Self.columns
        let row = index / Self.columns
        return CGRect(x: leading + CGFloat(column) * (cardWidth + Self.gap),
                      y: Self.searchRowHeight + CGFloat(row) * (cardHeight + Self.gap),
                      width: cardWidth, height: cardHeight)
    }

    /// The page's picture inside a card, under its title bar.
    func pictureFrame(_ index: Int) -> CGRect {
        let card = cardFrame(index)
        return CGRect(x: card.minX, y: card.minY + Self.titleHeight, width: card.width, height: pictureHeight)
    }

    /// The scroll position that centres a card, clamped like a scroll view.
    func scrollOffset(centering index: Int, viewport: CGFloat) -> CGFloat {
        guard index >= 0, index < count else { return 0 }
        let limit = max(0, contentHeight - viewport)
        return min(limit, max(0, (cardFrame(index).midY - viewport / 2).rounded()))
    }
}
