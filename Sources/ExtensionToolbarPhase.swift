import Foundation

/// The toolbar never expands a second time on success. Only a cancelled or
/// failed request goes back to the full-width, actionable Store offer.
enum ExtensionToolbarPhase: Equatable {
    case hidden, offer, checking, library

    static func resolve(privateWindow: Bool, count: Int, detailInstalled: Bool?, checking: Bool) -> Self {
        guard !privateWindow else { return .hidden }
        if detailInstalled == false { return checking ? .checking : .offer }
        return count == 0 ? .hidden : .library
    }

    func captionWidth(_ measured: CGFloat) -> CGFloat { self == .offer ? measured : 0 }
}
