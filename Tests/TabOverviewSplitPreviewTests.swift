import AppKit

@MainActor enum TabOverviewSplitPreviewTests {
    static func run() throws {
        var layout = SplitLayout(pageID: "left")
        try require(layout.insertPage("top-right", on: .right, fraction: 0.30, relativeTo: "left"))
        try require(layout.insertPage("bottom-right", on: .bottom, fraction: 0.65, relativeTo: "top-right"))

        func swatch(_ color: NSColor) -> NSImage {
            NSImage(size: CGSize(width: 60, height: 60), flipped: false) { rect in
                color.setFill()
                NSBezierPath(rect: rect).fill()
                return true
            }
        }

        var requestedFallbacks: [String] = []
        let canvas = CGSize(width: 300, height: 200)
        let image = TabOverviewSplitPreview.make(layout: layout, imageFor: {
            switch $0 {
            case "left": return swatch(.red)
            case "top-right": return swatch(.blue)
            default: return nil
            }
        }, titleFor: {
            requestedFallbacks.append($0)
            return "Missing snapshot"
        }, canvas: canvas)
        guard let image, let bitmap = image.representations.first as? NSBitmapImageRep else {
            throw TestFailure(description: "Expected a bitmap for the entire split card")
        }
        try require(image.size == canvas && requestedFallbacks == ["bottom-right"],
                    "A missing snapshot must still have its own tile and label")

        func pixel(_ x: Int, _ y: Int) throws -> NSColor {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                throw TestFailure(description: "Missing color at \(x),\(y)")
            }
            return color
        }
        let left = try pixel(185, 40)
        let right = try pixel(250, 35)
        let bottom = try pixel(250, 155)
        let divider = try pixel(207, 35)
        try require(left.redComponent > 0.8 && left.blueComponent < 0.2,
                    "The wider left pane must use its own red snapshot")
        try require(right.blueComponent > 0.8 && right.redComponent < 0.2,
                    "The upper right pane must use its blue snapshot, not flip to the bottom")
        try require(abs(bottom.redComponent - bottom.blueComponent) < 0.07 &&
                    bottom.redComponent > divider.redComponent + 0.04,
                    "The lower right pane must stay distinct from the divider even without an image")

        try require(TabOverviewSplitPreview.make(layout: layout, imageFor: { _ in nil },
                                                 titleFor: { _ in "" }, canvas: .zero) == nil,
                    "An unavailable canvas must not allocate a bitmap")
    }
}
