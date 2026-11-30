// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct ChatHistory<Item, Empty: View, Row: View>: View {
    let rows: [Item]
    let id: KeyPath<Item, String>
    let outgoing: (Item) -> Bool
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let row: (Item, Bool) -> Row
    @State private var firstIndex: Int
    @State private var memory = HistoryScrollMemory()

    init(rows: [Item], id: KeyPath<Item, String>, outgoing: @escaping (Item) -> Bool,
         @ViewBuilder empty: @escaping () -> Empty, @ViewBuilder row: @escaping (Item, Bool) -> Row) {
        self.rows = rows
        self.id = id
        self.outgoing = outgoing
        self.empty = empty
        self.row = row
        _firstIndex = State(initialValue: max(0, rows.count - 80))
    }

    var body: some View {
        let last = rows.last?[keyPath: id]
        GeometryReader { viewport in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 16) {
                        if rows.isEmpty { empty() }
                        if firstIndex > 0 { Button("查看更早消息") { firstIndex = max(0, firstIndex - 80) } }
                        ForEach(rows.dropFirst(firstIndex), id: id) { item in row(item, item[keyPath: id] == last) }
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

struct ChatComposer: View {
    @Binding var draft: String
    let disabled: Bool
    let send: (String) -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("文字消息", text: $draft, axis: .vertical)
                .lineLimit(1...6).padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
            Button { send(draft) } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 34)).frame(width: 44, height: 44)
            }.accessibilityLabel("发送")
                .disabled(disabled || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.padding(.horizontal).padding(.vertical, 8)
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
