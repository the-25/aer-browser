import Foundation

@main enum ExtensionToolbarTests {
    static func main() {
        do {
            typealias Phase = ExtensionToolbarPhase
            let add = Phase.resolve(privateWindow: false, count: 0, detailInstalled: false, checking: false)
            let loading = Phase.resolve(privateWindow: false, count: 0, detailInstalled: false, checking: true)
            let installed = Phase.resolve(privateWindow: false, count: 1, detailInstalled: true, checking: false)
            try require(add == .offer && loading == .checking && installed == .library)
            try require(loading.captionWidth(75) == 0 && installed.captionWidth(75) == 0,
                        "Loading and installed must share one 30 pt slot without any caption")
            try require(Phase.resolve(privateWindow:false, count:0, detailInstalled:false, checking:false).captionWidth(75) == 75,
                        "Cancellation or failure restores the original offer")
            try require(Phase.resolve(privateWindow:false, count:1, detailInstalled:true, checking:true) == .library,
                        "A verified installation goes directly from activity to the icon")
            try require(Phase.resolve(privateWindow:false, count:0, detailInstalled:nil, checking:false) == .hidden)
            try require(Phase.resolve(privateWindow:false, count:1, detailInstalled:nil, checking:false) == .library)
            try require(Phase.resolve(privateWindow:true, count:1, detailInstalled:true, checking:true) == .hidden)
            print("PASS: one offer, fixed loading and installed slot, cancellation, new tab, private exclusion")
        } catch { reportTestFailure(error) }
    }
}
