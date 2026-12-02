// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct ChatHistory<Item, Empty: View, Row: View>: View {
    let rows: [Item]
    let id: KeyPath<Item, String>
    let outgoing: (Item) -> Bool
    let deadline: KeyPath<Item, Int64?>
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let row: (Item, Bool) -> Row
    @State private var firstIndex: Int
    @State private var memory = HistoryScrollMemory()

    init(rows: [Item], id: KeyPath<Item, String>, deadline: KeyPath<Item, Int64?>, outgoing: @escaping (Item) -> Bool,
         @ViewBuilder empty: @escaping () -> Empty, @ViewBuilder row: @escaping (Item, Bool) -> Row) {
        self.rows = rows
        self.id = id
        self.deadline = deadline
        self.outgoing = outgoing
        self.empty = empty
        self.row = row
        _firstIndex = State(initialValue: HistoryPage.start(total: rows.count))
    }

    var body: some View {
        let dates = rows.compactMap { $0[keyPath: deadline] }.map(BurnMessageDisplay.date(milliseconds:))
        // Remove whole rows on their exact deadline, even while a storage operation is waiting.
        TimelineView(.explicit([Date.distantPast] + Set(dates).sorted())) { context in
            let now = max(context.date, Date.now)
            let visible = rows.filter { item in
                guard let expiry = item[keyPath: deadline] else { return true }
                return BurnMessageDisplay.date(milliseconds: expiry) > now
            }
            history(rows: visible)
        }
    }

    private func history(rows: [Item]) -> some View {
        let last = rows.last?[keyPath: id]
        let start = HistoryPage.start(total: rows.count, requested: firstIndex)
        return GeometryReader { viewport in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 16) {
                        if rows.isEmpty { empty() }
                        if start > 0 { Button("查看更早消息") { firstIndex = max(0, start - HistoryPage.size) } }
                        ForEach(rows.dropFirst(start), id: id) { item in row(item, item[keyPath: id] == last) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background {
                        GeometryReader { content in
                            Color.clear.preference(key: HistoryLayoutKey.self, value: HistoryLayout(
                                lastID: last, outgoing: rows.last.map(outgoing) == true,
                                height: content.size.height, viewport: viewport.size.height,
                                bottom: content.frame(in: .named("history")).maxY))
                        }
                    }
                    .id(HistoryAnchor.content)
                }
                .coordinateSpace(name: "history")
                .scrollDismissesKeyboard(.interactively)
                .scrollTargetBehavior(HistoryFlickTarget(memory: memory))
                .modifier(HistoryScrollGesture(memory: memory, reachedEnd: {
                    Diagnostics.event(.lifecycle, "history.follow.landing", .ok)
                    scroll.scrollTo(HistoryAnchor.content, anchor: .bottom)
                }))
                .onPreferenceChange(HistoryLayoutKey.self) { layout in
                    guard let layout, layout.viewport > 0 else { return }
                    let previous = memory.previous
                    if memory.update(layout) {
                        Diagnostics.event(.lifecycle, previous?.lastID == layout.lastID ? "history.follow.resize" : "history.follow.message", .ok)
                        scroll.scrollTo(HistoryAnchor.content, anchor: .bottom)
                    }
                }
            }
        }
    }
}

private enum HistoryAnchor: Hashable { case content }

enum HistoryPage {
    static let size = 80

    static func start(total: Int, requested: Int = .max) -> Int {
        min(requested, max(0, total - size))
    }
}

struct HistoryLayout: Equatable {
    let lastID: String?
    let outgoing: Bool
    let height: CGFloat
    let viewport: CGFloat
    let bottom: CGFloat

    fileprivate var range: CGFloat { max(0, height - viewport) }

    // Compare positions within the scrollable range so rubber-band travel at either end
    // cannot masquerade as a deliberate move towards older messages.
    fileprivate var offset: CGFloat { min(range, max(0, height - bottom)) }

    func shouldScroll(after previous: Self?) -> Bool {
        guard lastID != nil, range > 0, bottom - viewport > 1 else { return false }
        guard let previous, previous.lastID != nil else { return true }
        if previous.lastID != lastID && outgoing { return true }
        guard previous.bottom - previous.viewport <= 16, offset >= previous.offset - 1 else { return false }
        return previous.lastID != lastID || range > previous.range
    }
}

// The native deceleration target is based on the file row's height at finger lift.
// If the row grows in flight, finish the trip only when it reaches that old end.
final class HistoryScrollMemory {
    private(set) var previous: HistoryLayout?
    private var projectedEnd: CGFloat?
    private var decelerating = false

    func recordTarget(velocity: CGFloat, targetBottom: CGFloat, contentHeight: CGFloat, viewport: CGFloat) {
        guard velocity != 0 else { return } // SwiftUI also asks for a target during layout.
        projectedEnd = velocity > 0 && targetBottom >= contentHeight - 1 ? max(0, contentHeight - viewport) : nil
    }

    func cancelTarget() {
        projectedEnd = nil
        decelerating = false
    }

    func beginDeceleration() { decelerating = true }

    func finishDeceleration(hiddenBelow: CGFloat) -> Bool {
        defer { cancelTarget() }
        return decelerating && projectedEnd != nil && hiddenBelow > 1
    }

    func update(_ layout: HistoryLayout) -> Bool {
        defer { previous = layout }
        if let end = projectedEnd, let previous {
            if decelerating {
                // On iOS 18+ the final native geometry is authoritative, even after an overshoot.
                if previous.lastID != layout.lastID && layout.outgoing {
                    cancelTarget()
                    return layout.shouldScroll(after: previous)
                }
                return false
            }
            if layout.range < end || layout.offset < previous.offset - 1 {
                cancelTarget()
            } else if layout.offset >= end - 1 {
                cancelTarget()
                if layout.range > end + 1, layout.bottom - layout.viewport > 1 { return true }
            }
        }
        return layout.shouldScroll(after: previous)
    }
}

private struct HistoryFlickTarget: ScrollTargetBehavior {
    let memory: HistoryScrollMemory

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        memory.recordTarget(velocity: context.velocity.dy, targetBottom: target.rect.minY + context.containerSize.height,
                            contentHeight: context.contentSize.height, viewport: context.containerSize.height)
    }
}

private struct HistoryScrollGesture: ViewModifier {
    let memory: HistoryScrollMemory
    let reachedEnd: () -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollPhaseChange { _, phase, context in
                switch phase {
                case .tracking, .interacting, .animating: memory.cancelTarget()
                case .decelerating: memory.beginDeceleration()
                case .idle:
                    let hidden = context.geometry.contentSize.height - context.geometry.visibleRect.maxY
                    if memory.finishDeceleration(hiddenBelow: hidden) { reachedEnd() }
                @unknown default: memory.cancelTarget()
                }
            }
        } else {
            content.simultaneousGesture(DragGesture().onChanged { _ in memory.cancelTarget() })
        }
    }
}

private struct HistoryLayoutKey: PreferenceKey {
    static var defaultValue: HistoryLayout? { nil }
    static func reduce(value: inout HistoryLayout?, nextValue: () -> HistoryLayout?) {
        if let next = nextValue() { value = next }
    }
}
