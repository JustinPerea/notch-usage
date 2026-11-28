import SwiftUI
import AppKit

// MARK: - pure reorder math (unit-tested)

/// Long-press threshold: under it the release is a click, at/over it's a drag.
let holdToDragDuration: TimeInterval = 0.35
func isDragPress(_ duration: TimeInterval) -> Bool { duration >= holdToDragDuration }

/// The sequenced gesture's .second phase starts only once the long press has
/// completed — that's when a drag may begin (and only if none is running).
func shouldBeginDrag(secondPhaseStarted: Bool, dragActive: Bool) -> Bool {
    secondPhaseStarted && !dragActive
}

/// Row spacing in the rows stack, for slot math.
let rowGap: CGFloat = 10

/// Rubber-band: 1:1 inside the bounds, 0.3x beyond them.
func rubberBanded(_ offset: CGFloat, min minOff: CGFloat, max maxOff: CGFloat) -> CGFloat {
    if offset < minOff { return minOff + (offset - minOff) * 0.3 }
    if offset > maxOff { return maxOff + (offset - maxOff) * 0.3 }
    return offset
}

/// The drag slot: the position the dragged item occupies among the OTHER items
/// — how many of their centers sit above the dragged item's displaced center.
func dragSlot(offset: CGFloat, origin: Int, heights: [CGFloat], gap: CGFloat) -> Int {
    guard !heights.isEmpty else { return 0 }
    var center = CGFloat(origin) * 0
    var cum: CGFloat = 0
    var centers: [CGFloat] = []
    for h in heights { centers.append(cum + h / 2); cum += h + gap }
    let displaced = centers[origin] + offset
    center = 0
    var slot = 0
    for (i, c) in centers.enumerated() where i != origin {
        if displaced > c { slot += 1 }
    }
    return slot
}

/// Visual offset of a non-dragged item while a drag is open: it slides aside to
/// open the slot. `extent` = the dragged item's height + gap.
func itemShift(index: Int, origin: Int, slot: Int, extent: CGFloat) -> CGFloat {
    let p = index > origin ? index - 1 : index   // position among the others
    if index > origin, p < slot { return -extent }
    if index < origin, p >= slot { return extent }
    return 0
}

/// The offset the dragged item springs to on drop so it lands exactly at the
/// slot's start (then the real reorder puts it there with no visual jump).
func dropTargetOffset(origin: Int, slot: Int, heights: [CGFloat], gap: CGFloat) -> CGFloat {
    var startOrigin: CGFloat = 0
    for i in 0..<origin { startOrigin += heights[i] + gap }
    var startSlot: CGFloat = 0
    var p = 0
    for (i, h) in heights.enumerated() where i != origin {
        if p >= slot { break }
        startSlot += h + gap; p += 1
    }
    return startSlot - startOrigin
}

/// Drag offset bounds: the dragged item's top can't pass the scope's first
/// item's top, nor its bottom past the last item's bottom.
func dragBounds(origin: Int, heights: [CGFloat], gap: CGFloat) -> (min: CGFloat, max: CGFloat) {
    var startOrigin: CGFloat = 0
    var total: CGFloat = 0
    for (i, h) in heights.enumerated() {
        if i < origin { startOrigin += h + gap }
        total += h + gap
    }
    total -= gap
    return (-startOrigin, total - heights[origin] - startOrigin)
}

// MARK: - pure account reordering (persisted via `order`)

/// Move one account within its provider group to `toIndexInGroup` (a position
/// among the OTHER members, matching the drag slot). Returns nil for a missing
/// id; the index clamps inside the group so a drag can never cross providers.
func moveRow(_ accounts: [Account], id: UUID, toIndexInGroup: Int) -> [Account]? {
    var sorted = accounts.sorted { $0.order < $1.order }
    guard let from = sorted.firstIndex(where: { $0.id == id }) else { return nil }
    let kind = sorted[from].provider
    let a = sorted.remove(at: from)
    let members = sorted.indices.filter { sorted[$0].provider == kind }
    let clamped = max(0, min(toIndexInGroup, members.count))
    let insertAt = clamped == members.count ? (members.last ?? -1) + 1 : members[clamped]
    sorted.insert(a, at: insertAt)
    for i in sorted.indices { sorted[i].order = i }
    return sorted
}

/// Move a whole provider group among the group sequence.
func moveGroup(_ accounts: [Account], kind: String, toGroupIndex: Int) -> [Account] {
    let sorted = accounts.sorted { $0.order < $1.order }
    var order: [String] = []
    for a in sorted where !order.contains(a.provider) { order.append(a.provider) }
    guard let from = order.firstIndex(of: kind) else { return sorted }
    order.remove(at: from)
    let clamped = max(0, min(toGroupIndex, order.count))
    order.insert(kind, at: clamped)
    // Rebuild: blocks of accounts in the new group sequence.
    var out: [Account] = []
    for k in order { out += sorted.filter { $0.provider == k } }
    for i in out.indices { out[i].order = i }
    return out
}

// MARK: - drag state

/// What's being held: a row within its provider group, or a whole group.
struct RowDrag: Equatable {
    var key: String              // row id, or "group:<kind>"
    var kind: String             // provider kind the drag is scoped to
    var isGroup: Bool
    var origin: Int
    var slot: Int
    var offset: CGFloat = 0      // visual translation (1:1 + rubber band)
    var settling = false         // drop spring in flight
    var cancelled = false
}

enum ReorderMode { case full, gestureOnly, visualsOnly }

/// The hold + drag as a view modifier. Sequenced long-press → drag on plain
/// mouse events (NSItemProvider drags are flaky in a non-activating panel).
/// `.gestureOnly` goes on an expanded group's header (it starts the group drag)
/// while `.visualsOnly` on the group container carries the lift + offset, so
/// the gesture never nests inside the row gestures.
struct ReorderGesture: ViewModifier {
    let key: String
    let kind: String
    let index: Int
    let isGroup: Bool
    let heights: [CGFloat]       // ordered heights of the items in this scope
    let reduceMotion: Bool
    let mode: ReorderMode
    @ObservedObject var store: Store

    private var drag: RowDrag? { store.drag }
    private var isDragged: Bool { drag?.key == key && drag?.isGroup == isGroup }

    /// This item's visual offset while a drag is open.
    private var yOffset: CGFloat {
        guard let d = drag, d.kind == kind else { return 0 }
        if isDragged { return d.offset }
        let extent = heights[safe: d.origin].map { $0 + rowGap } ?? 0
        return itemShift(index: index, origin: d.origin, slot: d.slot, extent: extent)
    }

    private func haptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func beginDrag() {
        // At offset 0 the slot equals the item's own index.
        store.drag = RowDrag(key: key, kind: kind, isGroup: isGroup,
                             origin: index, slot: index)
        store.clickSuppressed = true
        NSCursor.closedHand.push()
        haptic()
    }

    private func updateDrag(_ v: DragGesture.Value) {
        guard var d = store.drag, d.key == key, !d.settling else { return }
        let (lo, hi) = dragBounds(origin: d.origin, heights: heights, gap: rowGap)
        d.offset = rubberBanded(v.translation.height, min: lo, max: hi)
        let slot = dragSlot(offset: d.offset, origin: d.origin, heights: heights, gap: rowGap)
        if slot != d.slot { d.slot = slot; haptic() }
        store.drag = d
        store.autoScrollRows(pointerY: v.location.y)
    }

    private func endDrag() {
        // A press that never reached the drag phase leaves suppression off.
        if store.drag == nil { store.clickSuppressed = false }
        guard let d = store.drag, d.key == key, !d.settling else {
            if store.drag?.key == key { store.drag = nil; NSCursor.pop() }
            return
        }
        store.drag?.settling = true
        let target = dropTargetOffset(origin: d.origin, slot: d.slot,
                                      heights: heights, gap: rowGap)
        withAnimation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 1.0)) {
            store.drag?.offset = target
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            store.drag = nil
            NSCursor.pop()
            if !d.cancelled {
                if d.isGroup { store.moveGroupToSlot(d.kind, toGroupIndex: d.slot) }
                else { store.moveRowToSlot(key: d.key, kind: d.kind, toIndexInGroup: d.slot) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak store] in
                store?.clickSuppressed = false
            }
        }
    }

    private var lift: Bool { isDragged && !(drag?.settling ?? false) }

    @ViewBuilder
    private func visuals<V: View>(_ v: V) -> some View {
        if mode == .gestureOnly {
            v
        } else {
            v
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(.white.opacity(lift ? 0.06 : 0))
            )
            .scaleEffect(!reduceMotion && lift ? 1.02 : 1)
            .shadow(color: .black.opacity(lift ? 0.5 : 0), radius: 8, y: 4)
            .offset(y: yOffset)
            .zIndex(lift ? 1 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 1.0),
                       value: lift)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 1.0),
                       value: itemShift(index: index, origin: drag?.origin ?? -1,
                                        slot: drag?.slot ?? -1,
                                        extent: heights[safe: drag?.origin ?? -1].map { $0 + rowGap } ?? 0))
        }
    }

    func body(content: Content) -> some View {
        visuals(content)
            .accessibilityAction(named: "Move up") {
                guard index > 0 else { return }
                if isGroup { store.moveGroupToSlot(kind, toGroupIndex: index - 1) }
                else { store.moveRowToSlot(key: key, kind: kind, toIndexInGroup: index - 1) }
            }
            .accessibilityAction(named: "Move down") {
                if isGroup { store.moveGroupToSlot(kind, toGroupIndex: index + 1) }
                else { store.moveRowToSlot(key: key, kind: kind, toIndexInGroup: index + 1) }
            }
            .reorderGesture(enabled: mode != .visualsOnly) { v in
                v.gesture(
                    LongPressGesture(minimumDuration: holdToDragDuration)
                        .sequenced(before: DragGesture(minimumDistance: 0,
                                                       coordinateSpace: .named("rows")))
                        .onChanged { seq in
                            switch seq {
                            case .first:
                                // `true` here means the press BEGAN, not that
                                // the 0.35 s hold elapsed — starting the drag
                                // now would suppress every click.
                                break
                            case .second(let started, let v):
                                if shouldBeginDrag(secondPhaseStarted: started,
                                                   dragActive: store.drag != nil) {
                                    beginDrag()
                                }
                                if started, let v = v { updateDrag(v) }
                            }
                        }
                        .onEnded { _ in endDrag() }
                )
            }
    }
}

extension View {
    /// Conditional view transform that keeps the type-checker happy.
    @ViewBuilder
    func reorderGesture<V: View>(enabled: Bool,
                                 _ transform: (Self) -> V) -> some View {
        if enabled { transform(self) } else { self }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
