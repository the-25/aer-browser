import CoreGraphics
import Foundation

enum SplitSide { case left, right, top, bottom }
enum SplitAxis { case horizontal, vertical }

struct SplitPageFrame: Identifiable {
    let id: String
    let frame: CGRect
}

struct SplitDividerFrame: Identifiable {
    let id: String
    let axis: SplitAxis
    let frame: CGRect
    let container: CGRect
    let fraction: Double
}

struct SplitGeometry {
    let pages: [SplitPageFrame]
    let dividers: [SplitDividerFrame]
}

/// An arrangement of existing pages. Branch identity survives persistence and edits to
/// its children, so a native divider can keep tracking its own split.
struct SplitLayout: Equatable {
    private indirect enum Node: Equatable {
        case page(String)
        case branch(id: String, axis: SplitAxis, fraction: Double, first: Node, second: Node)

        var pageIDs: [String] {
            switch self {
            case let .page(id): return [id]
            case let .branch(_, _, _, first, second): return first.pageIDs + second.pageIDs
            }
        }

        var dividerIDs: Set<String> {
            switch self {
            case .page: return []
            case let .branch(id, _, _, first, second): return first.dividerIDs.union(second.dividerIDs).union([id])
            }
        }

        func inserting(_ pageID: String, relativeTo targetID: String, side: SplitSide, fraction: Double) -> Node {
            inserting(.page(pageID), relativeTo: targetID, side: side, fraction: fraction)
        }

        func inserting(_ incoming: Node, relativeTo targetID: String, side: SplitSide, fraction: Double) -> Node {
            switch self {
            case let .page(id):
                guard id == targetID else { return self }
                let axis: SplitAxis = side == .left || side == .right ? .horizontal : .vertical
                if side == .left || side == .top {
                    return .branch(id: UUID().uuidString, axis: axis, fraction: fraction, first: incoming, second: self)
                }
                return .branch(id: UUID().uuidString, axis: axis, fraction: 1 - fraction, first: self, second: incoming)
            case let .branch(id, axis, value, first, second):
                return .branch(id: id, axis: axis, fraction: value,
                               first: first.inserting(incoming, relativeTo: targetID, side: side, fraction: fraction),
                               second: second.inserting(incoming, relativeTo: targetID, side: side, fraction: fraction))
            }
        }

        func remappingPages(_ ids: [String: String]) -> Node {
            switch self {
            case let .page(id): return .page(ids[id] ?? id)
            case let .branch(_, axis, fraction, first, second):
                return .branch(id: UUID().uuidString, axis: axis, fraction: fraction,
                               first: first.remappingPages(ids), second: second.remappingPages(ids))
            }
        }

        func removing(_ pageID: String) -> Node? {
            switch self {
            case let .page(id): return id == pageID ? nil : self
            case let .branch(id, axis, fraction, first, second):
                let remainingFirst = first.removing(pageID)
                let remainingSecond = second.removing(pageID)
                guard let remainingFirst else { return remainingSecond }
                guard let remainingSecond else { return remainingFirst }
                return .branch(id: id, axis: axis, fraction: fraction, first: remainingFirst, second: remainingSecond)
            }
        }

        func resizing(_ fraction: Double, dividerID: String) -> Node {
            switch self {
            case .page: return self
            case let .branch(id, axis, value, first, second):
                return .branch(id: id, axis: axis, fraction: id == dividerID ? fraction : value,
                               first: first.resizing(fraction, dividerID: dividerID),
                               second: second.resizing(fraction, dividerID: dividerID))
            }
        }

        func appendGeometry(in bounds: CGRect, pages: inout [SplitPageFrame], dividers: inout [SplitDividerFrame]) {
            switch self {
            case let .page(id):
                pages.append(SplitPageFrame(id: id, frame: bounds))
            case let .branch(id, axis, value, first, second):
                let fraction = min(0.75, max(0.25, value))
                let length = axis == .horizontal ? bounds.width : bounds.height
                // Deeply nested panes still fit when their container is smaller
                // than a normal divider. No fixed pane minimum overflows it.
                let thickness = min(6, length * 0.1)
                let available = max(0, length - thickness)
                let firstLength = available * fraction
                let secondLength = max(0, available - firstLength)
                let firstBounds: CGRect
                let dividerBounds: CGRect
                let secondBounds: CGRect
                if axis == .horizontal {
                    firstBounds = CGRect(x: bounds.minX, y: bounds.minY, width: firstLength, height: bounds.height)
                    dividerBounds = CGRect(x: bounds.minX + firstLength, y: bounds.minY, width: thickness, height: bounds.height)
                    secondBounds = CGRect(x: dividerBounds.maxX, y: bounds.minY, width: secondLength, height: bounds.height)
                } else {
                    firstBounds = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: firstLength)
                    dividerBounds = CGRect(x: bounds.minX, y: bounds.minY + firstLength, width: bounds.width, height: thickness)
                    secondBounds = CGRect(x: bounds.minX, y: dividerBounds.maxY, width: bounds.width, height: secondLength)
                }
                dividers.append(SplitDividerFrame(id: id, axis: axis, frame: dividerBounds, container: bounds, fraction: fraction))
                first.appendGeometry(in: firstBounds, pages: &pages, dividers: &dividers)
                second.appendGeometry(in: secondBounds, pages: &pages, dividers: &dividers)
            }
        }
    }

    private var root: Node

    init(pageID: String) { root = .page(pageID) }

    init?(state: SplitLayoutState, pages: [PageRecord], activeID: String) {
        guard pages.count >= 2, state.nodes.count >= 3,
              state.nodes.count <= pages.count * 2 - 1 else { return nil }
        let available = Set(pages.filter { !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(\.id))
        var leaves = Set<String>()
        var dividers = Set<String>()
        var parents = [Int](repeating: 0, count: state.nodes.count)
        var decoded: [Node] = []
        for (index, node) in state.nodes.enumerated() {
            switch node.kind {
            case "page":
                guard let pageID = node.pageID, available.contains(pageID), leaves.insert(pageID).inserted,
                      node.id == nil, node.axis == nil, node.fraction == nil,
                      node.first == nil, node.second == nil else { return nil }
                decoded.append(.page(pageID))
            case "branch":
                guard node.pageID == nil, let id = node.id, !id.isEmpty, dividers.insert(id).inserted,
                      let axis = node.axis, ["horizontal", "vertical"].contains(axis),
                      let fraction = node.fraction, fraction.isFinite, (0.25...0.75).contains(fraction),
                      let first = node.first, let second = node.second, first != second,
                      first >= 0, second >= 0, first < index, second < index else { return nil }
                parents[first] += 1
                parents[second] += 1
                guard parents[first] == 1, parents[second] == 1 else { return nil }
                decoded.append(.branch(id: id, axis: axis == "horizontal" ? .horizontal : .vertical,
                                       fraction: fraction, first: decoded[first], second: decoded[second]))
            default: return nil
            }
        }
        guard leaves.count >= 2, leaves.contains(activeID), parents.last == 0,
              parents.dropLast().allSatisfy({ $0 == 1 }), let root = decoded.last else { return nil }
        self.root = root
    }

    var persistedState: SplitLayoutState {
        var nodes: [SplitLayoutNodeState] = []
        func append(_ node: Node) -> Int {
            switch node {
            case let .page(id):
                nodes.append(SplitLayoutNodeState(kind: "page", pageID: id))
            case let .branch(id, axis, fraction, first, second):
                let firstIndex = append(first)
                let secondIndex = append(second)
                nodes.append(SplitLayoutNodeState(kind: "branch", id: id,
                    axis: axis == .horizontal ? "horizontal" : "vertical", fraction: fraction,
                    first: firstIndex, second: secondIndex))
            }
            return nodes.count - 1
        }
        _ = append(root)
        return SplitLayoutState(nodes: nodes)
    }

    var pageIDs: [String] { root.pageIDs }

    var rootFraction: Double {
        if case let .branch(_, _, fraction, _, _) = root { return fraction }
        return 0.5
    }

    @discardableResult
    mutating func insertPage(_ id: String, on side: SplitSide, fraction: Double, relativeTo targetID: String) -> Bool {
        guard fraction.isFinite, !pageIDs.contains(id), pageIDs.contains(targetID) else { return false }
        root = root.inserting(id, relativeTo: targetID, side: side, fraction: min(0.75, max(0.25, fraction)))
        return true
    }

    func removingPage(_ id: String) -> SplitLayout? {
        guard let remaining = root.removing(id) else { return nil }
        var layout = self
        layout.root = remaining
        return layout
    }

    mutating func insertLayout(_ layout: SplitLayout, on side: SplitSide, fraction: Double, relativeTo targetID: String) -> Bool {
        guard fraction.isFinite, Set(pageIDs).isDisjoint(with: layout.pageIDs), pageIDs.contains(targetID) else { return false }
        let incoming = root.dividerIDs.isDisjoint(with: layout.root.dividerIDs) ? layout.root : layout.root.remappingPages([:])
        root = root.inserting(incoming, relativeTo: targetID, side: side, fraction: min(0.75, max(0.25, fraction)))
        return true
    }

    func remappingPages(_ ids: [String: String]) -> SplitLayout {
        var layout = self
        layout.root = root.remappingPages(ids)
        return layout
    }

    mutating func resize(_ fraction: Double, dividerID: String? = nil) {
        guard fraction.isFinite, case let .branch(rootID, _, _, _, _) = root else { return }
        root = root.resizing(min(0.75, max(0.25, fraction)), dividerID: dividerID ?? rootID)
    }

    func geometry(in bounds: CGRect) -> SplitGeometry {
        let x = bounds.origin.x.isFinite ? bounds.origin.x : 0
        let y = bounds.origin.y.isFinite ? bounds.origin.y : 0
        let width = bounds.size.width.isFinite ? max(0, min(bounds.size.width, CGFloat.greatestFiniteMagnitude - max(0, x))) : 0
        let height = bounds.size.height.isFinite ? max(0, min(bounds.size.height, CGFloat.greatestFiniteMagnitude - max(0, y))) : 0
        let safeBounds = CGRect(x: x, y: y, width: width, height: height)
        var pages: [SplitPageFrame] = []
        var dividers: [SplitDividerFrame] = []
        root.appendGeometry(in: safeBounds, pages: &pages, dividers: &dividers)
        return SplitGeometry(pages: pages, dividers: dividers)
    }
}
