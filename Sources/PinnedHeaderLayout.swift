import CoreGraphics

/// Keeps page pins attached to the centered Search control while the native
/// tabs button supplies the right-hand limit of the available header space.
struct PinnedHeaderLayout {
    static func frame(in width: CGFloat, count: Int, rightLimit: CGFloat) -> CGRect? {
        guard count > 0 else { return nil }
        let start = width / 2 + 77 + 12
        let available = rightLimit - 6 - start
        guard available >= 32 else { return nil }
        let contentWidth = CGFloat(count) * 36 - 4
        return CGRect(x: start, y: 13, width: min(contentWidth, 228, available), height: 32)
    }
}
