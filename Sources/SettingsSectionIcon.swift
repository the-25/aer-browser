import SwiftUI

struct SettingsSectionIcon: View {
    let section: SettingsSection

    var body: some View {
        Group {
            switch section {
            case .shortcuts: AerIcon(.keyboard)
            case .websites: AerIcon(.globe)
            case .tabs: AerIcon(.tabs)
            case .search: AerIcon(.search)
            default:
                glyph.stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(width: 24, height: 24)
                    .scaleEffect(0.83)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }

    private var glyph: Path {
        var path = Path()
        func line(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
            path.move(to: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: endX, y: endY))
        }
        func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
            path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }
        switch section {
        case .activity:
            line(4, 18, 4, 13)
            line(9, 18, 9, 5)
            line(14, 18, 14, 10)
            line(19, 18, 19, 7)
        case .about:
            circle(12, 12, 9)
            circle(12, 8, 0.4)
            line(12, 12, 12, 16)
        case .general:
            for (x, y): (CGFloat, CGFloat) in [(9, 7), (15, 17)] {
                line(3, y, x - 3, y)
                circle(x, y, 3)
                line(x + 3, y, 21, y)
            }
        case .appearance:
            circle(12, 12, 9)
            line(12, 3, 12, 21)
            line(15, 7, 15, 17)
            line(18, 10, 18, 14)
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        case .island:
            path.addRoundedRect(in: CGRect(x: 1, y: 6, width: 22, height: 12),
                                cornerSize: CGSize(width: 6, height: 6))
            line(8, 11, 8, 13)
            line(12, 9.5, 12, 14.5)
            line(16, 11, 16, 13)
        #endif
        case .spaces:
            for x: CGFloat in [3, 14] {
                for y: CGFloat in [3, 14] {
                    if x == 14 && y == 3 {
                        circle(17.5, 6.5, 3.5)
                    } else {
                        path.addRoundedRect(in: CGRect(x: x, y: y, width: 7, height: 7),
                                            cornerSize: CGSize(width: 2, height: 2))
                    }
                }
            }
        case .passwords:
            circle(15, 9, 6)
            circle(16.5, 7.5, 0.7)
            line(10.7, 13.3, 3, 21)
            line(5, 19, 7, 21)
            line(8, 16, 10, 18)
        case .extensions:
            path.addRoundedRect(in: CGRect(x: 3, y: 3, width: 18, height: 18),
                                cornerSize: CGSize(width: 5, height: 5))
            line(8, 12, 16, 12)
            line(12, 8, 12, 16)
        case .shortcuts, .websites, .tabs, .search: break
        }
        return path
    }
}
