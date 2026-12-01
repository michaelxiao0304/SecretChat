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
                    Color.clear.frame(height: 1).id("history-end")
                }
                .coordinateSpace(name: "history")
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(HistoryLayoutKey.self) { layout in
                    guard let layout, layout.viewport > 0 else { return }
                    let shouldScroll = layout.shouldScroll(after: memory.previous)
                    memory.previous = layout
                    if shouldScroll { scroll.scrollTo("history-end", anchor: .bottom) }
                }
            }
        }
    }
}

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

    func shouldScroll(after previous: Self?) -> Bool {
        guard lastID != nil, height > viewport else { return false }
        guard let previous, previous.lastID != nil else { return true }
        let wasAtBottom = previous.bottom - previous.viewport <= 16
        if previous.lastID != lastID { return outgoing || wasAtBottom }
        return previous.viewport != viewport && wasAtBottom
    }
}

// Keep scroll samples without invalidating the conversation on every scroll offset change.
private final class HistoryScrollMemory { var previous: HistoryLayout? }

private struct HistoryLayoutKey: PreferenceKey {
    static var defaultValue: HistoryLayout? { nil }
    static func reduce(value: inout HistoryLayout?, nextValue: () -> HistoryLayout?) {
        if let next = nextValue() { value = next }
    }
}
