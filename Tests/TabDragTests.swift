import AppKit
import SwiftUI
import WebKit

@main struct TabDragTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-drag-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("drag.sqlite3"))
        let original = [PageRecord(id: "one", title: "One", url: ""),
                        PageRecord(id: "pin-a", title: "First pin", url: "", pinned: true),
                        PageRecord(id: "two", title: "Two", url: ""),
                        PageRecord(id: "pin-b", title: "Second pin", url: "", pinned: true),
                        PageRecord(id: "three", title: "Three", url: "")]
        _ = try await store.execute(["op": "save_session", "pages": try jsonValue(original), "activeID": "two"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        _ = try await store.execute(["op": "snapshot"])
        model.searchText = "unfinished input"
        model.searchEdited = true
        model.searchExpanded = true
        let focusToken = model.searchFocusToken
        let state = TabDragState()
        let frames = ["pin-a": CGRect(x: 0, y: 0, width: 32, height: 32),
                      "pin-b": CGRect(x: 40, y: 0, width: 32, height: 32),
                      "one": CGRect(x: 100, y: 0, width: 100, height: 32),
                      "two": CGRect(x: 208, y: 0, width: 100, height: 32),
                      "three": CGRect(x: 316, y: 0, width: 100, height: 32)]
        state.setLayout(frames: frames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.setViewports([true: CGRect(x: 0, y: 0, width: 80, height: 38),
                            false: CGRect(x: 100, y: 0, width: 330, height: 38)])
        try require(state.draggingID == nil && state.insertion == nil && model.pages == original,
                    "Reporting row geometry must not initiate a drag or reorder tabs")

        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model)
        try require(state.draggingID == "one" && state.insertion == TabInsertion(targetID: "three", after: false),
                    "The left half of a target must preview insertion before that tab")
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: true),
                    "The right half must preview insertion after that tab")
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 313, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: false),
                    "The gap before a tab must resolve to its nearest frame")
        state.setLayout(frames: frames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        try require(model.pages == original, "Repeated pointer and layout updates must only preview a destination")
        let duringDrag = try await store.execute(["op": "snapshot"])
        try require(duringDrag.pages == original, "Dragging must not submit a session write before release")
        try require(state.finish(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model),
                    "Releasing after the last tab must commit the move")
        try require(model.pages.map(\.id) == ["two", "pin-a", "three", "pin-b", "one"] && state.insertion == nil && state.draggingID == nil,
                    "A committed drag must keep pin slots fixed and clear its preview")
        try require(!state.finish(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model),
                    "The same completed gesture must not commit a second move")
        let completed = try await store.execute(["op": "snapshot"])
        try require(completed.pages == model.pages && completed.activeID == "two", "Release must persist the reordered session")
        try require(model.activeID == "two" && model.searchText == "unfinished input" && model.searchEdited && model.searchExpanded && model.searchFocusToken == focusToken && model.livePageCount == 0,
                    "A local drag must preserve active identity, input and focus without creating native views")

        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 220, y: 16), in: model)
        try require(state.finish(sourceID: "one", location: CGPoint(x: 220, y: 16), in: model) && model.pages == original,
                    "A later drag must be able to move the last tab before the first")
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model)
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 330, y: 60), in: model)
        try require(state.insertion == nil && model.pages == original, "Leaving the row must clear the destination without committing")
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: false), "Re-entering the row must restore a valid preview")
        try require(!state.finish(sourceID: "one", location: CGPoint(x: 330, y: 60), in: model) && state.draggingID == nil && model.pages == original,
                    "Releasing outside the row must cancel the move and end the drag")

        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model)
        state.cancel()
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model)
        try require(state.insertion == nil && state.draggingID == nil,
                    "Cancellation must suppress remaining updates from the same gesture")
        try require(!state.finish(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model) && model.pages == original,
                    "A cancelled gesture must not reorder on release")
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: true), "A new gesture must work after cancellation ends")
        state.cancel()
        _ = state.finish(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model)

        for (source, location) in [("one", CGPoint(x: 116, y: 16)), ("one", CGPoint(x: 56, y: 16)),
                                   ("pin-a", CGPoint(x: 330, y: 16)), ("missing", CGPoint(x: 330, y: 16))] {
            state.beginOrUpdate(sourceID: source, location: location, in: model)
            try require(state.insertion == nil && !state.finish(sourceID: source, location: location, in: model) && model.pages == original,
                        "Self, cross-pin-group and invalid targets must not reorder tabs")
        }
        var clippedFrames = frames
        clippedFrames["pin-b"] = CGRect(x: 320, y: 0, width: 32, height: 32)
        clippedFrames["three"] = CGRect(x: 20, y: 0, width: 60, height: 32)
        state.setLayout(frames: clippedFrames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 64, y: 16), in: model)
        try require(state.insertion == nil && !state.finish(sourceID: "one", location: CGPoint(x: 64, y: 16), in: model),
                    "An offscreen ordinary tab overlapping the pins must not become a target")
        clippedFrames["three"] = frames["three"]
        state.setLayout(frames: clippedFrames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: false),
                    "An offscreen pin overlapping the ordinary viewport must not hide its visible target")
        state.cancel()
        _ = state.finish(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model)
        clippedFrames = frames
        clippedFrames["one"] = CGRect(x: 316, y: 0, width: 100, height: 32)
        clippedFrames["three"] = CGRect(x: 20, y: 0, width: 160, height: 32)
        state.setLayout(frames: clippedFrames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 120, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: true),
                    "A partially left-clipped tab must indicate its visible right edge when the pointer is past the full midpoint")
        state.cancel()
        _ = state.finish(sourceID: "one", location: CGPoint(x: 120, y: 16), in: model)
        clippedFrames = frames
        clippedFrames["three"] = CGRect(x: 380, y: 0, width: 100, height: 32)
        state.setLayout(frames: clippedFrames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 415, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: false),
                    "A partially right-clipped tab must indicate its visible left edge before the full midpoint")
        state.cancel()
        _ = state.finish(sourceID: "one", location: CGPoint(x: 415, y: 16), in: model)
        state.setLayout(frames: frames, bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.beginOrUpdate(sourceID: "pin-a", location: CGPoint(x: 64, y: 16), in: model)
        try require(state.insertion == TabInsertion(targetID: "pin-b", after: true), "Pinned tabs must use their compact frame midpoint")
        try require(state.finish(sourceID: "pin-a", location: CGPoint(x: 64, y: 16), in: model) && model.pages.map(\.id) == ["one", "pin-b", "two", "pin-a", "three"],
                    "A pinned drag must reorder pins while preserving all ordinary slots")
        state.beginOrUpdate(sourceID: "one", location: CGPoint(x: 330, y: 16), in: model)
        model.pages.removeAll { $0.id == "one" }
        let afterClose = model.pages
        try require(!state.finish(sourceID: "one", location: CGPoint(x: 400, y: 16), in: model) && model.pages == afterClose && state.draggingID == nil,
                    "Closing the dragged tab must invalidate its gesture without restoring or moving it")
        print("PASS: local coordinate previews, nearest-gap targets, release-only persistence, fixed pin groups, cancellation/re-entry and active draft/focus preservation")
        try verifyVerticalTabDrag(in: model)
        try await verifySplitPlacement(in: folder)
    }

    @MainActor private static func verifyVerticalTabDrag(in model: BrowserModel) throws {
        let state = TabDragState()
        let bounds = CGRect(x: 0, y: 60, width: 188, height: 200)
        state.setLayout(frames: [
            "pin-b": CGRect(x: 8, y: 68, width: 172, height: 32),
            "pin-a": CGRect(x: 8, y: 104, width: 172, height: 32),
            "two": CGRect(x: 8, y: 148, width: 172, height: 32),
            "three": CGRect(x: 8, y: 184, width: 172, height: 32)
        ], bounds: bounds, vertical: true)
        state.setViewports([true: CGRect(x: 0, y: 60, width: 188, height: 82),
                            false: CGRect(x: 0, y: 142, width: 188, height: 118)])
        state.beginOrUpdate(sourceID: "two", location: CGPoint(x: 30, y: 212), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: true),
                    "The lower half of a sidebar tab must insert after that tab regardless of x")
        state.beginOrUpdate(sourceID: "two", location: CGPoint(x: 165, y: 188), in: model)
        try require(state.insertion == TabInsertion(targetID: "three", after: false),
                    "The upper half of a sidebar tab must insert before that tab regardless of x")
        state.beginOrUpdate(sourceID: "two", location: CGPoint(x: 92, y: 125), in: model)
        try require(state.insertion == nil && !state.finish(sourceID: "two", location: CGPoint(x: 92, y: 125), in: model),
                    "Dragging an ordinary sidebar tab into pins must not reorder it")
        state.beginOrUpdate(sourceID: "two", location: CGPoint(x: 30, y: 212), in: model)
        try require(state.finish(sourceID: "two", location: CGPoint(x: 30, y: 212), in: model),
                    "Dropping within the sidebar must reorder the tabs")
        print("PASS: vertical drag uses y and keeps pinned tabs separate")
    }

    @MainActor private static func verifySplitPlacement(in folder: URL) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("split-drag.sqlite3"))
        let records = [PageRecord(id: "source", title: "Source", url: "about:blank"),
                       PageRecord(id: "target", title: "Target", url: "about:blank"),
                       PageRecord(id: "third", title: "Third", url: "about:blank"),
                       PageRecord(id: "fourth", title: "Fourth", url: "about:blank")]
        _ = try await store.execute(["op": "save_session", "pages": try jsonValue(records), "activeID": "target"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        model.searchText = "draft"
        let state = TabDragState()
        let bounds = CGRect(x: 0, y: 58, width: 900, height: 542)
        state.setLayout(frames: ["source": CGRect(x: 0, y: 0, width: 100, height: 32),
                                 "target": CGRect(x: 108, y: 0, width: 100, height: 32)],
                        bounds: CGRect(x: 0, y: 0, width: 900, height: 38))
        state.setViewports([false: CGRect(x: 0, y: 0, width: 900, height: 38)])
        state.setContentBounds(bounds)
        let choices: [(CGFloat, SplitDropPlacement)] = [(100, .leftThird), (330, .leftHalf), (550, .rightHalf), (800, .rightThird)]
        for (x, expected) in choices {
            state.beginOrUpdate(sourceID: "source", location: CGPoint(x: x, y: bounds.midY), in: model)
            try require(state.placement == expected && state.insertion == nil,
                        "Dragging into content must preview the side and width under the pointer")
        }
        try require(model.splitLayout == nil && model.livePageCount == 1 && model.searchText == "draft",
                    "Placement previews must not load another page, write a layout or change the draft")
        state.beginOrUpdate(sourceID: "source", location: CGPoint(x: 180, y: 16), in: model)
        try require(state.placement == nil && state.insertion == TabInsertion(targetID: "target", after: true),
                    "Returning to the tab row must restore reorder feedback and clear placement")
        state.beginOrUpdate(sourceID: "source", location: CGPoint(x: 100, y: 220), in: model)
        state.cancel()
        try require(state.placement == nil && !state.finish(sourceID: "source", location: CGPoint(x: 100, y: 220), in: model) && model.splitLayout == nil,
                    "Escape must dismiss a placement preview without splitting")
        state.beginOrUpdate(sourceID: "source", location: CGPoint(x: 800, y: bounds.midY), in: model)
        try require(state.finish(sourceID: "source", location: CGPoint(x: 800, y: bounds.midY), in: model),
                    "Releasing a valid placement must create the live pair")
        try require(model.visiblePageIDs == ["target", "source"] &&
                    abs((model.splitLayout?.rootFraction ?? 0) - 2.0 / 3) < 0.001 && model.pages == records && model.activeID == "target" && state.placement == nil,
                    "A right-third drop must preserve tab order and active page, then clear the preview")
        let targetFrame = model.splitGeometry(in: bounds).pages.first { $0.id == "target" }!.frame
        let top = CGPoint(x: targetFrame.midX, y: targetFrame.minY + 20)
        state.beginOrUpdate(sourceID: "third", location: top, in: model)
        try require(state.splitPreview?.targetID == "target" && state.splitPreview?.bounds == targetFrame &&
                    state.placement == .topThird && model.livePageCount == 2,
                    "A third-page preview must use the hovered pane without loading another site")
        try require(state.finish(sourceID: "third", location: top, in: model) &&
                    model.visiblePageIDs == ["third", "target", "source"],
                    "Top placement must add a third page without discarding the existing neighbour")
        let sourceFrame = model.splitGeometry(in: bounds).pages.first { $0.id == "source" }!.frame
        let bottom = CGPoint(x: sourceFrame.midX, y: sourceFrame.maxY - 20)
        state.beginOrUpdate(sourceID: "fourth", location: bottom, in: model)
        try require(state.splitPreview?.targetID == "source" && state.placement == .bottomThird,
                    "A drop over an inactive pane must target that pane rather than the focused page")
        try require(state.finish(sourceID: "fourth", location: bottom, in: model) &&
                    model.visiblePageIDs == ["third", "target", "source", "fourth"] && model.livePageCount == 4,
                    "Bottom placement must preserve all four native pages")
        let arrangement = model.splitLayout
        let visibleIDs = model.visiblePageIDs
        let views = visibleIDs.compactMap { model.webView(for: $0) }
        try require(model.topLevelPages.map(\.id) == ["target"],
                    "Four placed physical pages must expose only their common header")
        for sourceID in ["target", "third"] {
            for pane in model.splitGeometry(in: bounds).pages {
                let point = CGPoint(x: pane.frame.minX + 10, y: pane.frame.midY)
                state.beginOrUpdate(sourceID: sourceID, location: point, in: model)
                try require(state.splitPreview == nil && state.insertion == nil &&
                            !state.finish(sourceID: sourceID, location: point, in: model),
                            "A common header or stale member-header gesture must not offer a drop onto its own group's panes")
            }
        }
        try require(model.splitLayout == arrangement && model.visiblePageIDs == visibleIDs && model.livePageCount == 4 &&
                    visibleIDs.compactMap({ model.webView(for: $0) }).elementsEqual(views, by: { $0 === $1 }),
                    "Rejected self-group header drops must preserve geometry, leaf order and all four native documents")
        model.exitSplit()
        state.beginOrUpdate(sourceID: "target", location: CGPoint(x: 100, y: 220), in: model)
        try require(state.placement == nil && !state.finish(sourceID: "target", location: CGPoint(x: 100, y: 220), in: model),
                    "Dragging the focused page onto itself must not offer a duplicate pane")
        for point in [CGPoint(x: -1, y: 100), CGPoint(x: 400, y: 30), CGPoint(x: 400, y: CGFloat.nan)] {
            try require(SplitDropPlacement.resolve(at: point, in: bounds) == nil, "Outside and nonfinite pointers must have no placement")
        }
        print("PASS: targeted multidirectional split previews, additive panes, own-group header rejection, no eager load, cancellation and row reordering")
    }

    private static func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}

