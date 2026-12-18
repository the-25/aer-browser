#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
import SwiftUI

/// The overview has its own in-memory ordering for each Space. It never
/// changes the browser's tabs or their order in the toolbar.
@MainActor final class TabOverviewArrangement: ObservableObject {
    private struct Presentation: Equatable {
        var slots: [String: Int] = [:]
        var draggingID: String?
        var floatingFrame: CGRect?
    }

    private struct DragSession {
        let id: String
        let startSlot: Int
        let startFrame: CGRect
        var targetSlot: Int
    }

    @Published private var presentation = Presentation()
    private var scope: String?
    private var ordersByScope: [String: [String]] = [:]
    private var session: DragSession?
    var reduceMotion = false

    var draggingID: String? { presentation.draggingID }

    func sync(ids: [String], scope: String) {
        var remaining = Set(ids)
        let previous = ordersByScope[scope] ?? []
        let known = previous.filter { remaining.remove($0) != nil }
        let added = ids.filter { remaining.remove($0) != nil }
        let order = known + added
        guard self.scope != scope || previous != order else { return }
        self.scope = scope
        ordersByScope[scope] = order
        session = nil
        publish(Presentation(slots: slotMap(order)), animated: false)
    }

    func slot(for id: String, fallback: Int) -> Int {
        presentation.slots[id] ?? fallback
    }

    func floatingFrame(for id: String) -> CGRect? {
        draggingID == id ? presentation.floatingFrame : nil
    }

    func drag(id: String, translation: CGSize, slots: [CGRect]) {
        guard let scope, let order = ordersByScope[scope], order.count == slots.count,
              translation.width.isFinite, translation.height.isFinite else { return }

        var next: DragSession
        if let session {
            guard session.id == id else { return }
            next = session
        } else {
            guard translation != .zero, let start = presentation.slots[id],
                  slots.indices.contains(start) else { return }
            next = DragSession(id: id, startSlot: start, startFrame: slots[start], targetSlot: start)
        }

        let frame = next.startFrame.offsetBy(dx: translation.width, dy: translation.height)
        let target = nearestSlot(to: frame, slots: slots, holding: next.targetSlot)
        let movedSlots = next.targetSlot != target
        next.targetSlot = target
        session = next

        let mapping = movedSlots ? slotMap(projectedOrder(order, during: next)) : presentation.slots
        publish(Presentation(slots: mapping, draggingID: id, floatingFrame: frame), animated: movedSlots)
    }

    func finishDrag(id: String, translation: CGSize, slots: [CGRect]) {
        guard var completed = session, completed.id == id else { return }
        guard let scope, let order = ordersByScope[scope], order.count == slots.count,
              translation.width.isFinite, translation.height.isFinite else {
            cancelDrag()
            return
        }
        let frame = completed.startFrame.offsetBy(dx: translation.width, dy: translation.height)
        completed.targetSlot = nearestSlot(to: frame, slots: slots, holding: completed.targetSlot)
        let settledOrder = projectedOrder(order, during: completed)
        ordersByScope[scope] = settledOrder
        session = nil
        publish(Presentation(slots: slotMap(settledOrder)), animated: true)
    }

    func cancelDrag() {
        guard session != nil else { return }
        session = nil
        let order = scope.flatMap { ordersByScope[$0] } ?? []
        publish(Presentation(slots: slotMap(order)), animated: true)
    }

    private func projectedOrder(_ order: [String], during drag: DragSession) -> [String] {
        guard drag.startSlot != drag.targetSlot else { return order }
        var projected = order
        let id = projected.remove(at: drag.startSlot)
        projected.insert(id, at: drag.targetSlot)
        return projected
    }

    // Prefer the already held slot until clearly past the midpoint. This
    // keeps the cards from oscillating as the hand moves around a boundary.
    private func nearestSlot(to frame: CGRect, slots: [CGRect], holding held: Int) -> Int {
        let heldFrame = slots[held]
        func distance(_ slot: CGRect) -> CGFloat {
            hypot(frame.midX - slot.midX, frame.midY - slot.midY)
        }
        let heldDistance = distance(heldFrame)
        var candidate = held
        var nearestDistance = heldDistance
        for index in slots.indices where index != held {
            let distance = distance(slots[index])
            if distance < nearestDistance {
                candidate = index
                nearestDistance = distance
            }
        }
        guard candidate != held else { return held }
        let candidateFrame = slots[candidate]
        let separation = hypot(heldFrame.midX - candidateFrame.midX, heldFrame.midY - candidateFrame.midY)
        let margin = min(12, separation * 0.05)
        return nearestDistance + margin < heldDistance ? candidate : held
    }

    private func slotMap(_ order: [String]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
    }

    private func publish(_ value: Presentation, animated: Bool) {
        guard presentation != value else { return }
        if animated && !reduceMotion {
            withAnimation(.spring(response: 0.27, dampingFraction: 0.88)) { presentation = value }
        } else {
            presentation = value
        }
    }
}
#endif
