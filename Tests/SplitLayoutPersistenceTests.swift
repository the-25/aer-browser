import Foundation
import CoreGraphics

@main struct SplitLayoutPersistenceTests {
    static func main() {
        do { try run() } catch { reportTestFailure(error) }
    }

    private static func run() throws {
        let pages = (0..<12).map { PageRecord(id: "p\($0)", title: "Page \($0)", url: "https://example.test/\($0)") }
        var layout = SplitLayout(pageID: "p0")
        for index in 1..<12 {
            try require(layout.insertPage("p\(index)", on: index.isMultiple(of: 2) ? .bottom : .right,
                                          fraction: 1.0 / 3, relativeTo: "p\(index - 1)"))
        }
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let divider = layout.geometry(in: bounds).dividers[4].id
        layout.resize(0.42, dividerID: divider)
        let state = try JSONDecoder().decode(SplitLayoutState.self, from: JSONEncoder().encode(layout.persistedState))
        guard let restored = SplitLayout(state: state, pages: pages, activeID: "p7") else {
            throw TestFailure(description: "A valid mixed-axis twelve-pane layout must restore")
        }
        try require(restored == layout && restored.pageIDs == layout.pageIDs,
                    "Persistence must preserve the complete tree and divider identities, not just visible page IDs")
        let before = layout.geometry(in: bounds)
        let after = restored.geometry(in: bounds)
        try require(before.pages.map(\.frame) == after.pages.map(\.frame) &&
                    before.dividers.map(\.fraction) == after.dividers.map(\.fraction),
                    "All pane dimensions and independently resized dividers must round-trip")

        let valid = #"{"nodes":[{"kind":"page","pageID":"p0"},{"kind":"page","pageID":"p1"},{"kind":"branch","id":"divider","axis":"vertical","fraction":0.42,"first":0,"second":1}]}"#
        let value = try JSONDecoder().decode(SplitLayoutState.self, from: Data(valid.utf8))
        try require(SplitLayout(state: value, pages: pages, activeID: "p1")?.rootFraction == 0.42)
        try require(SplitLayout(state: value, pages: pages, activeID: "p2") == nil,
                    "A hidden active page must not restore a conflicting split")
        var blank = pages
        blank[0].url = ""
        try require(SplitLayout(state: value, pages: blank, activeID: "p1") == nil,
                    "A layout referring to an empty browser placeholder must be discarded")
        for corrupted in [
            valid.replacingOccurrences(of: "\"first\":0", with: "\"first\":2"),
            valid.replacingOccurrences(of: "\"second\":1", with: "\"second\":0"),
            valid.replacingOccurrences(of: "\"pageID\":\"p1\"", with: "\"pageID\":\"p0\""),
            valid.replacingOccurrences(of: "\"pageID\":\"p1\"", with: "\"pageID\":\"missing\""),
            valid.replacingOccurrences(of: "\"vertical\"", with: "\"diagonal\""),
            valid.replacingOccurrences(of: "0.42", with: "0.99"),
            valid.replacingOccurrences(of: "\"divider\"", with: "\"\""),
            #"{"nodes":[{"kind":"page","pageID":"p0"}]}"#,
            #"{"nodes":[{"kind":"page","pageID":"p0"},{"kind":"page","pageID":"p1"},{"kind":"page","pageID":"p2"},{"kind":"branch","id":"divider","axis":"horizontal","fraction":0.5,"first":0,"second":1}]}"#
        ] {
            let decoded = try JSONDecoder().decode(SplitLayoutState.self, from: Data(corrupted.utf8))
            try require(SplitLayout(state: decoded, pages: pages, activeID: "p0") == nil,
                        "Malformed, cyclic, orphaned or stale layout data must fall back to ordinary tabs")
        }
        print("PASS: mixed twelve-pane layout and divider geometry round-trip; malformed or stale split state falls back safely")
    }
}
