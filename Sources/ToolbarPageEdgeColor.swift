#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_PAGE_EDGE_COLOR_TESTING
import AppKit
import WebKit

/// Sample only a flat top edge, not page text, screenshots, or site content.
enum ToolbarPageEdgeColor {
    static let enabledKey = "softensToolbarEdge"
    static let enabledByDefault = true
    private static let script = #"""
    (() => {
        const w = document.documentElement.clientWidth;
        if (w < 160 || innerHeight < 24) return null;
        const samples = [0.06, 0.24, 0.43, 0.62, 0.81, 0.94];
        let found = null;
        for (const x of samples) {
            let color = null;
            for (let el = document.elementFromPoint(Math.floor(w * x), 2); el; el = el.parentElement) {
                const style = getComputedStyle(el);
                if (style.backgroundImage !== 'none' || style.opacity !== '1' ||
                    style.filter !== 'none' || style.backdropFilter !== 'none') return null;
                const match = /^rgba?\(([^)]+)\)$/.exec(style.backgroundColor);
                if (!match) return null;
                const parts = match[1].trim().split(/[ ,/]+/).map(Number);
                const alpha = parts.length === 3 ? 1 : parts[3];
                if (alpha === 0) continue;
                if (alpha !== 1 || parts.length > 4) return null;
                color = parts.slice(0, 3);
                break;
            }
            if (!color || color.some(v => !Number.isFinite(v) || v < 0 || v > 255)) return null;
            if (found && color.some((v, i) => v !== found[i])) return null;
            found = color;
        }
        return found;
    })()
    """#

    @MainActor static func read(from view: WKWebView) async -> NSColor? {
        await withCheckedContinuation { continuation in
            view.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                guard case .success(let data) = result, let rgb = data as? [Double], rgb.count == 3,
                      rgb.allSatisfy({ $0.isFinite && (0...255).contains($0) }) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: NSColor(srgbRed: rgb[0] / 255, green: rgb[1] / 255,
                                                       blue: rgb[2] / 255, alpha: 1))
            }
        }
    }
}
#endif
