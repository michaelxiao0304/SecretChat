// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

enum BurnDuration: Int, Codable, CaseIterable {
    case thirtySeconds = 30, fiveMinutes = 300, oneHour = 3600, oneDay = 86400

    func deadline(after now: Int64) -> Int64 {
        let (deadline, overflow) = now.addingReportingOverflow(Int64(rawValue) * 1000)
        return overflow ? .max : deadline
    }
}

struct BurnedGroupMessage: Hashable, Codable {
    let sender: UUID
    let id: UUID
}

extension Profile {
    @discardableResult
    mutating func openBurnMessage(id: UUID, sender: UUID, group: UUID?, now: Int64) -> Bool {
        if let group {
            guard sender != account?.accountId, let index = groups?.firstIndex(where: { $0.id == group }) else { return false }
            return groups?[index].openMessage(id: id, sender: sender, now: now) == true
        }
        guard let index = messages.firstIndex(where: { $0.id == id && $0.peer == sender && !$0.outgoing }),
              let duration = messages[index].burnDuration, messages[index].text != nil || messages[index].attachment != nil,
              messages[index].burnDeadlineMs == nil else { return false }
        messages[index].burnDeadlineMs = duration.deadline(after: now)
        return true
    }

    var nextBurnDeadlineMs: Int64? {
        var earliest = messages.lazy.compactMap(\.burnDeadlineMs).min()
        for group in groups ?? [] {
            if let deadline = group.messages.lazy.compactMap(\.burnDeadlineMs).min() {
                earliest = min(earliest ?? deadline, deadline)
            }
        }
        return earliest
    }

    @discardableResult
    mutating func purgeBurnMessages(now: Int64) -> Bool {
        let count = messages.count
        messages.removeAll { $0.burnDeadlineMs.map { $0 <= now } == true }
        var removed = count - messages.count
        for index in (groups ?? []).indices {
            removed += groups?[index].purgeExpired(now: now, ownID: account?.accountId) ?? 0
        }
        if removed > 0 { Diagnostics.event(.storage, "burn.expired", .ok, count: removed) }
        return removed > 0
    }
}

private extension GroupConversation {
    mutating func openMessage(id: UUID, sender: UUID, now: Int64) -> Bool {
        guard let index = messages.firstIndex(where: { $0.id == id && $0.sender == sender }),
              let duration = messages[index].burnDuration, messages[index].burnDeadlineMs == nil else { return false }
        messages[index].burnDeadlineMs = duration.deadline(after: now)
        return true
    }

    mutating func purgeExpired(now: Int64, ownID: UUID?) -> Int {
        let count = messages.count
        var received = Set<BurnedGroupMessage>()
        messages.removeAll { message in
            guard let deadline = message.burnDeadlineMs, deadline <= now else { return false }
            // A sender can encrypt a logical group message in another valid Signal packet.
            if message.sender != ownID { received.insert(BurnedGroupMessage(sender: message.sender, id: message.id)) }
            return true
        }
        if !received.isEmpty { burnedMessages = (burnedMessages ?? []).union(received) }
        return count - messages.count
    }
}
