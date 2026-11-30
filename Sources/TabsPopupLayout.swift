import SwiftUI

struct TabsPopupAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

extension View {
    /// Native bounds of the real root, compiled only in the layout regression.
    @ViewBuilder func inspectTabsLayout(_ name: String) -> some View {
        #if AER_LAYOUT_TESTING
        background(TabsLayoutProbe(name: name))
        #else
        self
        #endif
    }
}

#if AER_LAYOUT_TESTING
import AppKit

private struct TabsLayoutProbe: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = NSUserInterfaceItemIdentifier("aer-layout-" + name)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        view.identifier = NSUserInterfaceItemIdentifier("aer-layout-" + name)
    }
}
#endif
