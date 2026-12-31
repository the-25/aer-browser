import SwiftUI

struct SplitDropPreview: Equatable {
    let targetID: String
    let placement: SplitDropPlacement
    let bounds: CGRect
}

enum SplitDropPlacement: CaseIterable {
    case leftThird, leftHalf, rightHalf, rightThird
    case topThird, topHalf, bottomHalf, bottomThird

    var side: SplitSide {
        switch self {
        case .leftThird, .leftHalf: return .left
        case .rightHalf, .rightThird: return .right
        case .topThird, .topHalf: return .top
        case .bottomHalf, .bottomThird: return .bottom
        }
    }
    var fraction: Double {
        switch self {
        case .leftThird, .rightThird, .topThird, .bottomThird: return 1.0 / 3
        default: return 0.5
        }
    }

    static func resolve(at point: CGPoint, in bounds: CGRect) -> SplitDropPlacement? {
        guard point.x.isFinite, point.y.isFinite, bounds.minX.isFinite, bounds.minY.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              !bounds.isEmpty, !bounds.isNull, bounds.contains(point) else { return nil }
        let x = (point.x - bounds.minX) / bounds.width
        let y = (point.y - bounds.minY) / bounds.height
        let edges: [(CGFloat, SplitDropPlacement, SplitDropPlacement)] = [
            (x, .leftThird, .leftHalf), (1 - x, .rightThird, .rightHalf),
            (y, .topThird, .topHalf), (1 - y, .bottomThird, .bottomHalf)
        ]
        guard let nearest = edges.min(by: { $0.0 < $1.0 }) else { return nil }
        return nearest.0 < 0.2 ? nearest.1 : nearest.2
    }

    func frame(in bounds: CGRect) -> CGRect {
        switch side {
        case .left:
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width * fraction, height: bounds.height)
        case .right:
            let width = bounds.width * fraction
            return CGRect(x: bounds.maxX - width, y: bounds.minY, width: width, height: bounds.height)
        case .top:
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height * fraction)
        case .bottom:
            let height = bounds.height * fraction
            return CGRect(x: bounds.minX, y: bounds.maxY - height, width: bounds.width, height: height)
        }
    }
}

/// Use the actual drop geometry for both halves and thirds.
struct SplitDragGlyph: View {
    let placement: SplitDropPlacement

    var body: some View {
        GeometryReader { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            let pane = placement.frame(in: bounds.insetBy(dx: 2, dy: 2))
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(.foreground.opacity(0.55), lineWidth: 1)
            RoundedRectangle(cornerRadius: 1.5)
                .fill(.foreground)
                .frame(width: pane.width, height: pane.height)
                .position(x: pane.midX, y: pane.midY)
        }
    }
}

/// Only a neutral shape animates. Native pages retain their size until release.
struct SplitPlacementOverlay: View {
    let preview: SplitDropPreview?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSaving

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let preview, !preview.bounds.isEmpty {
                let bounds = preview.placement.frame(in: preview.bounds)
                let inset = min(8, min(bounds.width, bounds.height) / 6)
                let frame = bounds.insetBy(dx: inset, dy: inset)
                RoundedRectangle(cornerRadius: min(8, inset))
                    .fill(Color(white: 0.7).opacity(0.16))
                    .overlay {
                        RoundedRectangle(cornerRadius: min(8, inset))
                            .strokeBorder(Color.gray.opacity(0.38), lineWidth: 1)
                    }
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(reduceMotion || powerSaving || preview == nil ? nil : .easeOut(duration: 0.09), value: preview)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
