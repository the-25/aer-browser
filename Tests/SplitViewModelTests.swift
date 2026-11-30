import AppKit
import Foundation
import WebKit

@main struct SplitViewModelTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-split-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await multiplePanesPreserveNeighbours(in: folder)
        try await mixedAxesAndRepositioning(in: folder)
        try await closingMultiplePanes(in: folder)
        try await recursiveGeometryFitsSmallBounds(in: folder)
        try await placementAndFocus(in: folder)
        try await closingAndSession(in: folder)
        print("PASS: recursive split placement preserves live documents, targets and resizes either axis, collapses closed leaves and fits twelve panes inside small bounds")
    }

    @MainActor private static func multiplePanesPreserveNeighbours(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "multiple")
        try require(model.placePage("b", on: .right, fraction: 0.5))
        try require(model.placePage("c", on: .left, fraction: 0.5))
        try require(model.visiblePageIDs == ["c", "a", "b"] && model.activeID == "a" && model.livePageCount == 3,
                    "Adding a third pane must split the focused pane and preserve its visible neighbour")
    }

    @MainActor private static func fixture(_ folder: URL, _ name: String, extraPageIDs: [String] = []) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: folder.appendingPathComponent(name + ".sqlite3"))
        let pages = [
            PageRecord(id: "a", title: "A", url: "about:blank"),
            PageRecord(id: "b", title: "B", url: "about:blank"),
            PageRecord(id: "c", title: "C", url: "about:blank"),
            PageRecord(id: "empty", title: "New Tab", url: "")
        ] + extraPageIDs.map { PageRecord(id: $0, title: $0.uppercased(), url: "about:blank") }
        let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pages))
        _ = try await store.execute(["op": "save_session", "pages": value, "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        return (store, model)
    }

    @MainActor private static func mixedAxesAndRepositioning(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "mixed", extraPageIDs: ["d", "e", "hidden"])
        let bounds = CGRect(x: 10, y: 20, width: 900, height: 600)
        try require(model.splitGeometry(in: bounds).pages.map(\.frame) == [bounds],
                    "An ordinary page must use the complete content rectangle")
        try require(model.placePage("b", on: .right, fraction: 1.0 / 3))
        try require(model.placePage("c", on: .bottom, fraction: 0.5, relativeTo: "a"))
        try require(model.placePage("d", on: .top, fraction: 1.0 / 3, relativeTo: "b"))
        try require(model.visiblePageIDs == ["a", "c", "d", "b"] && model.activeID == "a" && model.livePageCount == 4,
                    "Mixed-axis insertion must retain every neighbour and keep the focused page")
        let geometry = model.splitGeometry(in: bounds)
        let expectedFrames = [
            CGRect(x: 10, y: 20, width: 596, height: 297),
            CGRect(x: 10, y: 323, width: 596, height: 297),
            CGRect(x: 612, y: 20, width: 298, height: 198),
            CGRect(x: 612, y: 224, width: 298, height: 396)
        ]
        for (page, expected) in zip(geometry.pages, expectedFrames) {
            try require(abs(page.frame.minX - expected.minX) < 0.000001 && abs(page.frame.minY - expected.minY) < 0.000001 &&
                        abs(page.frame.width - expected.width) < 0.000001 && abs(page.frame.height - expected.height) < 0.000001,
                        "Each branch must reserve the requested fraction along its own axis and a six-point divider")
        }
        try require(geometry.dividers.map(\.axis) == [.horizontal, .vertical, .vertical])
        try require(Set(geometry.dividers.map(\.id)).count == 3)
        let views = Dictionary(uniqueKeysWithValues: model.visiblePageIDs.map { ($0, model.webView(for: $0)!) })
        for (id, view) in views {
            try await waitForDocument(view)
            _ = try await view.evaluateJavaScript("window.aerSplitMarker = '\(id)-retained'; document.body.textContent = '\(id)'")
        }
        let leftDivider = geometry.dividers[1]
        model.resizeSplit(0.9, dividerID: leftDivider.id)
        let resized = model.splitGeometry(in: bounds)
        try require(resized.dividers[1].fraction == 0.75 && abs((model.splitLayout?.rootFraction ?? 0) - 2.0 / 3) < 0.000001,
                    "Resizing a nested divider must clamp that branch without changing the outer split")
        try require(resized.pages[2].frame == geometry.pages[2].frame && resized.pages[3].frame == geometry.pages[3].frame,
                    "Resizing one branch must leave its neighbour branch in place")
        try require(resized.dividers.map(\.id) == geometry.dividers.map(\.id),
                    "Branch identities must remain stable through resizing")
        let beforeInvalid = model.splitLayout
        model.resizeSplit(.nan, dividerID: leftDivider.id)
        model.resizeSplit(0.4, dividerID: "stale-divider")
        try require(model.splitLayout == beforeInvalid, "Invalid or stale divider edits must preserve the tree")
        try require(model.canPlacePage("a", relativeTo: "d") && !model.canPlacePage("a", relativeTo: "a") &&
                    !model.canPlacePage("e", relativeTo: "hidden") && !model.canPlacePage("e", relativeTo: "missing") &&
                    !model.canPlacePage("empty", relativeTo: "a"),
                    "Drops must allow moving a focused pane to a different visible target and reject blank, self or hidden targets")
        try require(model.placePage("e", on: .left, fraction: 0.5, relativeTo: "c") && model.livePageCount == 5,
                    "Adding a fifth pane must remain available without a fixed pane limit")
        try require(Set(model.splitGeometry(in: bounds).dividers.map(\.id)).isSuperset(of: geometry.dividers.map(\.id)),
                    "Inserting a leaf must preserve the existing branch identities")
        try require(model.placePage("a", on: .right, fraction: 1.0 / 3, relativeTo: "d"))
        try require(model.visiblePageIDs == ["e", "c", "d", "a", "b"] && model.activeID == "a" && model.livePageCount == 5,
                    "Moving a visible page must remove its former leaf, retain other panes and keep focus")
        try require(Set(model.visiblePageIDs).count == 5 && model.splitGeometry(in: bounds).dividers.count == 4,
                    "Repositioning must never duplicate a page or leave an empty branch")
        for (id, view) in views {
            try require(model.webView(for: id) === view, "Every retained pane must keep its native view")
            let marker = try await view.evaluateJavaScript("window.aerSplitMarker") as? String
            try require(marker == id + "-retained", "Insertion, branch resizing and repositioning must keep each live document")
        }
        try require(model.webView(for: "hidden") == nil, "Unrelated tabs must remain lazy after several insertions")
        let beforeBlocked = model.splitLayout
        model.welcomePresented = true
        try require(!model.canPlacePage("hidden", relativeTo: "a") &&
                    !model.placePage("hidden", on: .bottom, fraction: 0.5, relativeTo: "a"))
        model.resizeSplit(0.4, dividerID: leftDivider.id)
        model.welcomePresented = false
        try require(model.splitLayout == beforeBlocked && model.livePageCount == 5,
                    "A blocked browsing state must preserve every pane without allocating another document")
    }

    @MainActor private static func closingMultiplePanes(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "close-multiple", extraPageIDs: ["d", "unrelated"])
        try require(model.placePage("b", on: .right, fraction: 0.5))
        try require(model.placePage("c", on: .bottom, fraction: 0.5, relativeTo: "a"))
        try require(model.placePage("d", on: .top, fraction: 0.5, relativeTo: "b"))
        let retainedIDs = model.splitGeometry(in: CGRect(x: 0, y: 0, width: 700, height: 404)).dividers.map(\.id)
        model.closePage("unrelated")
        try require(model.visiblePageIDs == ["a", "c", "d", "b"] && model.activeID == "a")
        model.closePage("a")
        try require(model.visiblePageIDs == ["c", "d", "b"] && model.activeID == "c" && model.livePageCount == 3,
                    "Closing an active leaf must select its adjacent visible survivor and keep the remaining three panes")
        try require(model.splitGeometry(in: .zero).dividers.map(\.id) == [retainedIDs[0], retainedIDs[2]],
                    "Closing one leaf must collapse only its empty branch")
        model.closePage("d")
        try require(model.visiblePageIDs == ["c", "b"] && model.activeID == "c" && model.livePageCount == 2,
                    "Closing an inactive leaf must preserve focus and the remaining pair")
        model.closePage("c")
        try require(model.splitLayout == nil && model.visiblePageIDs == ["b"] && model.activeID == "b" && model.livePageCount == 1,
                    "Closing a two-pane participant must return to its surviving page")
    }

    @MainActor private static func recursiveGeometryFitsSmallBounds(in folder: URL) async throws {
        let extras = (3..<12).map { "p\($0)" }
        for mixed in [false, true] {
            let (_, model) = try await fixture(folder, "geometry-\(mixed)", extraPageIDs: extras)
            let sources = ["b", "c"] + extras
            for (index, id) in sources.enumerated() {
                let sides: [SplitSide] = [.left, .bottom, .right, .top]
                let side: SplitSide = mixed ? sides[index % 4] : .right
                try require(model.placePage(id, on: side, fraction: index % 2 == 0 ? 0.5 : 1.0 / 3, relativeTo: "a"),
                            "Repeated recursive placements must remain available")
            }
            try require(model.visiblePageIDs.count == 12 && Set(model.visiblePageIDs).count == 12 && model.livePageCount == 12)
            for bounds in [CGRect(x: 0, y: 0, width: 700, height: 404), CGRect(x: 11, y: 23, width: 100, height: 80)] {
                let geometry = model.splitGeometry(in: bounds)
                try require(geometry.pages.count == 12 && geometry.dividers.count == 11)
                try geometryFits(geometry, inside: bounds)
                try require(model.splitGeometry(in: bounds).dividers.map(\.id) == geometry.dividers.map(\.id),
                            "Geometry reads must preserve branch identities")
            }
            let degenerate = model.splitGeometry(in: CGRect(x: CGFloat.nan, y: CGFloat.infinity, width: CGFloat.infinity, height: -8))
            try geometryFits(degenerate, inside: .zero, requiresPositiveSize: false)
        }
    }

    private static func geometryFits(_ geometry: SplitGeometry, inside bounds: CGRect, requiresPositiveSize: Bool = true) throws {
        let frames = geometry.pages.map(\.frame) + geometry.dividers.map(\.frame)
        for frame in frames {
            try require([frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) && frame.width >= 0 && frame.height >= 0,
                        "Every geometry rectangle must have finite, nonnegative dimensions")
            try require(frame.minX >= bounds.minX - 0.000001 && frame.minY >= bounds.minY - 0.000001 &&
                        frame.maxX <= bounds.maxX + 0.000001 && frame.maxY <= bounds.maxY + 0.000001,
                        "Every pane and divider must fit inside its content bounds")
            if requiresPositiveSize { try require(frame.width > 0 && frame.height > 0, "Deep branches must keep positive sizes in small bounds") }
        }
        for first in frames.indices {
            for second in frames.indices where second > first {
                let intersection = frames[first].intersection(frames[second])
                try require(intersection.isNull || intersection.width * intersection.height < 0.000001,
                            "Pages and dividers must never overlap")
            }
        }
        let totalArea = frames.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
        try require(abs(totalArea - bounds.width * bounds.height) < 0.001,
                    "Recursive panes and dividers must exactly fill the content area")
    }

    @MainActor private static func placementAndFocus(in folder: URL) async throws {
        let (_, model) = try await fixture(folder, "placement")
        let firstView = model.webView(for: "a")!
        try require(model.visiblePageIDs == ["a"] && model.livePageCount == 1,
                    "An ordinary session must expose only its active page and keep other pages lazy")
        try require(model.webView(for: "b") == nil && model.webView(for: "c") == nil,
                    "An unrelated inactive page must not allocate a WebView")
        model.openSearch()
        model.searchText = "an unfinished search"
        model.searchEdited = true
        try require(model.placePage("b", on: .left, fraction: 1.0 / 3),
                    "Dropping a different nonblank tab must place it beside the active page")
        try require(!model.searchExpanded && model.searchText == "an unfinished search" && model.searchEdited,
                    "Committing a placement must close Search while keeping its unfinished draft")
        try require(model.visiblePageIDs == ["b", "a"] && model.activeID == "a" && model.livePageCount == 2,
                    "A left placement must retain the current page, allocate only its visible neighbour and keep focus")
        try require(abs((model.splitLayout?.rootFraction ?? 0) - 1.0 / 3) < 0.0001,
                    "One-third placement must reserve one-third for the dragged left page")
        let secondView = model.webView(for: "b")!
        try require(model.webView(for: "a") === firstView && model.webView(for: "c") == nil,
                    "Placement must reuse the active native view and keep hidden pages lazy")
        let pair = model.splitLayout
        for id in ["a", "empty", "missing"] {
            try require(!model.canPlacePage(id) && !model.placePage(id, on: .right, fraction: 0.5),
                        "Self, blank and stale page drops must be rejected")
        }
        for invalid in [Double.nan, .infinity, -.infinity] {
            try require(!model.placePage("b", on: .right, fraction: invalid),
                        "A nonfinite drop width must not enter the layout")
        }
        model.welcomePresented = true
        try require(!model.canPlacePage("b") && !model.placePage("b", on: .right, fraction: 0.5),
                    "Welcome must block split drops")
        model.welcomePresented = false
        model.dataImportBusy = true
        try require(!model.canPlacePage("b") && !model.placePage("b", on: .right, fraction: 0.5),
                    "An import must block split drops")
        model.dataImportBusy = false
        try require(model.splitLayout == pair && model.livePageCount == 2,
                    "Rejected drops must preserve the pair and must not allocate pages")
        model.toggleTabs()
        try require(model.tabsPresented && model.tabsPinned, "The fixture must show the tabs overlay before committing another placement")
        try require(model.placePage("b", on: .right, fraction: 1.0 / 3), "Existing panes must be repositionable")
        try require(!model.tabsPresented && !model.tabsPinned && model.searchText == "an unfinished search" && model.searchEdited,
                    "Committing a placement must dismiss tabs without restoring Search or clearing its draft")
        try require(model.visiblePageIDs == ["a", "b"] && abs((model.splitLayout?.rootFraction ?? 0) - 2.0 / 3) < 0.0001,
                    "A one-third right placement must reserve two-thirds for the current left page")
        try require(model.placePage("b", on: .left, fraction: 0.49) && model.splitLayout?.rootFraction == 0.5,
                    "Placement must normalize a near-half proposal to the half-width preset")
        try await waitForDocument(firstView)
        try await waitForDocument(secondView)
        _ = try await firstView.evaluateJavaScript("window.aerSplitMarker = 'left-kept'; document.body.textContent = 'first pane'")
        _ = try await secondView.evaluateJavaScript("window.aerSplitMarker = 'right-kept'; document.body.textContent = 'second pane'")
        model.navigationFailed("b", message: "This page took too long to respond. Try again.")
        model.focusSplitPage("b")
        try require(model.activeID == "b" && model.splitLayout != nil && model.pageError != nil,
                    "Focusing a pane must retain its pair and expose that page's navigation state")
        model.focusSplitPage("missing")
        model.focusSplitPage("c")
        try require(model.activeID == "b" && model.livePageCount == 2,
                    "Pane focus must reject an unrelated or missing tab without loading it")
        model.pages[0].url = "https://left.invalid/path"
        model.pages[1].url = "https://right.invalid/path"
        model.focusSplitPage("a")
        try require(model.activeID == "a" && model.pageError == nil && model.currentPageLink == "https://left.invalid/path",
                    "Navigation status and Copy link must follow the focused pane")
        model.resizeSplit(0.1)
        try require(model.splitLayout?.rootFraction == 0.25, "A divider must keep both panes usable at its left limit")
        model.resizeSplit(0.9)
        try require(model.splitLayout?.rootFraction == 0.75, "A divider must keep both panes usable at its right limit")
        model.resizeSplit(0.42)
        let resized = model.splitLayout
        model.resizeSplit(.nan)
        model.resizeSplit(.infinity)
        try require(model.splitLayout == resized && model.splitLayout?.rootFraction == 0.42,
                    "Invalid divider values must leave the previous usable width intact")
        model.togglePagePin("b")
        try require(model.canPlacePage("b") && model.splitLayout == resized,
                    "Pinned pages must remain placeable without changing the current split")
        model.togglePagePin("b")
        try require(model.movePage("b", relativeTo: "c", after: true) && model.splitLayout == resized,
                    "Pinning and reordering must not disturb a visible split")
        try require(model.webView(for: "a") === firstView && model.webView(for: "b") === secondView,
                    "Focus and resizing must retain both native navigation histories")
        let leftMarker = try await firstView.evaluateJavaScript("window.aerSplitMarker") as? String
        let rightMarker = try await secondView.evaluateJavaScript("window.aerSplitMarker") as? String
        try require(leftMarker == "left-kept" && rightMarker == "right-kept",
                    "Focus, resize, pin and reorder must not reload either document")
        model.exitSplit()
        try require(model.splitLayout == nil && model.visiblePageIDs == ["a"] && model.activeID == "a" && model.livePageCount == 2,
                    "Exiting split must retain focus and cached native pages")
        try require(model.placePage("b", on: .right, fraction: 0.5), "Cached pages must be splittable again")
        model.activatePage("c")
        try require(model.splitLayout == nil && model.activeID == "c" && model.livePageCount == 3,
                    "Choosing a different tab must leave split and lazily open just that selected tab")
        try require(model.placePage("a", on: .left, fraction: 0.5), "Any two loaded pages must form a pair")
        model.newPage()
        try require(model.splitLayout == nil && model.isNewPage && model.livePageCount == 3 && !model.canPlacePage("a"),
                    "A new tab must leave split without discarding cached pages or accepting a blank target")
    }

    @MainActor private static func closingAndSession(in folder: URL) async throws {
        let (store, model) = try await fixture(folder, "closing")
        try require(model.placePage("b", on: .left, fraction: 0.5))
        model.closePage("c")
        try require(model.visiblePageIDs == ["b", "a"] && model.activeID == "a",
                    "Closing a background tab must leave the pair and focus alone")
        model.closePage("b")
        try require(model.splitLayout == nil && model.activeID == "a" && model.livePageCount == 1,
                    "Closing an inactive pane must collapse to its surviving page")
        model.activatePage("empty")
        model.pages[model.pages.firstIndex(where: { $0.id == "empty" })!].url = "about:blank"
        _ = model.webView(for: "empty")
        try require(model.placePage("a", on: .left, fraction: 0.5))
        model.closePage("empty")
        try require(model.splitLayout == nil && model.activeID == "a" && model.pages.map(\.id) == ["a"],
                    "Closing the active pane must focus its partner rather than an unrelated neighbour")
        let (_, partnerModel) = try await fixture(folder, "partner")
        try require(partnerModel.placePage("c", on: .right, fraction: 0.5))
        partnerModel.closePage("a")
        try require(partnerModel.splitLayout == nil && partnerModel.activeID == "c",
                    "Closing the active left pane must select its partner even when an unrelated tab is its array neighbour")
        let (persistedStore, persisted) = try await fixture(folder, "persisted")
        try require(persisted.placePage("b", on: .right, fraction: 0.5))
        persisted.focusSplitPage("b")
        let saved = try await persistedStore.execute(["op": "snapshot"])
        try require(saved.activeID == "b" && saved.pages.count == 4,
                    "Pane focus must save the selected tab without changing its records")
        let reopened = BrowserModel(store: persistedStore, websiteDataStore: .nonPersistent())
        await reopened.restore()
        try require(reopened.splitLayout == persisted.splitLayout && reopened.activeID == "b" &&
                    reopened.visiblePageIDs == ["a", "b"] && reopened.livePageCount == 2,
                    "Restoring a saved split must load its two panes and preserve focus while other tabs stay lazy")
        _ = try await store.execute(["op": "snapshot"])
    }

    @MainActor private static func waitForDocument(_ view: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Local split fixture document did not become ready")
    }
}
