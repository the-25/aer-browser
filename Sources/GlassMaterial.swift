import SwiftUI

/// Liquid Glass for any control. On macOS 26 it is the system material:
/// lensing at the edge, specular rim, tone that adapts to what is beneath and
/// blending between neighbours inside a `GlassEffectContainer`. Earlier
/// systems get a frosted material with the same rim, and "Reduce
/// transparency" gets an opaque fill.
struct GlassMaterial<S: InsettableShape>: ViewModifier {
    enum Prominence { case regular, subtle }

    let shape: S
    var prominence: Prominence = .regular
    /// Hover lightens and swells, press tightens: the system's own response.
    var interactive = false
    var tint: Color? = nil
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false
    @GestureState private var pressed = false

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background { shape.fill(scheme == .dark ? Color(white: 0.2) : Color(white: 0.94)) }
                .overlay { shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
        } else if #available(macOS 26.0, *) {
            content.glassEffect(glass, in: shape)
        } else {
            content
                .background {
                    shape.fill(prominence == .subtle ? .ultraThinMaterial : .regularMaterial)
                        .saturation(1.7)
                }
                .overlay { rim.allowsHitTesting(false) }
                .scaleEffect(interactive ? (pressed ? 0.96 : (hovered ? 1.03 : 1)) : 1)
                .animation(.spring(response: 0.3, dampingFraction: 0.75), value: hovered)
                .animation(.spring(response: 0.2, dampingFraction: 0.8), value: pressed)
                .onHover { if interactive { hovered = $0 } }
                .simultaneousGesture(DragGesture(minimumDistance: 0).updating($pressed) { _, state, _ in
                    if interactive { state = true }
                })
        }
    }

    @available(macOS 26.0, *)
    private var glass: Glass {
        var value: Glass = .regular
        if let tint { value = value.tint(tint) }
        else if prominence == .subtle { value = value.tint(Color.white.opacity(scheme == .dark ? 0.04 : 0.12)) }
        return value.interactive(interactive)
    }

    /// One-point light rim top-left, a soft shade bottom-right.
    private var rim: some View {
        ZStack {
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.32 : 0.7), .white.opacity(0)],
                               startPoint: .topLeading, endPoint: .center),
                lineWidth: 1)
            shape.strokeBorder(
                LinearGradient(colors: [.black.opacity(0), .black.opacity(scheme == .dark ? 0.35 : 0.12)],
                               startPoint: .center, endPoint: .bottomTrailing),
                lineWidth: 1)
        }
    }
}

extension View {
    func glassMaterial<S: InsettableShape>(_ shape: S, prominence: GlassMaterial<S>.Prominence = .regular,
                                           interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(GlassMaterial(shape: shape, prominence: prominence, interactive: interactive, tint: tint))
    }
}
