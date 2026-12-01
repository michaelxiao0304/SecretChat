// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

extension Profile {
    mutating func installGroup(_ descriptor: GroupDescriptor) throws {
        guard let me = account?.accountId, descriptor.isValid(for: me) else { throw GroupMessagingError.unavailable }
        let prior = groups?.first { $0.id == descriptor.id }
        if let owner = prior?.ownerId, let members = prior?.members,
           owner != descriptor.ownerId || Set(members) != Set(descriptor.members) {
            throw GroupMessagingError.membershipChanged
        }
        var group = prior ?? GroupConversation(id: descriptor.id, title: descriptor.title, messages: [])
        group.ownerId = descriptor.ownerId
        group.members = descriptor.members.sorted { $0.wire < $1.wire }
        group.title = descriptor.title
        group.directoryActive = true
        if let index = groups?.firstIndex(where: { $0.id == descriptor.id }) { groups?[index] = group }
        else { groups = (groups ?? []) + [group] }
    }

    mutating func mergeGroups(_ list: [GroupDescriptor]) throws {
        guard account != nil else { throw ClientError.missingAccount }
        let records = Dictionary(grouping: list, by: \.id)
        for index in (groups ?? []).indices {
            guard let group = groups?[index] else { continue }
            if records[group.id]?.count != 1 { groups?[index].directoryActive = false; groups?[index].contacts = nil }
        }
        for (id, entries) in records where entries.count == 1 {
            do { try installGroup(entries[0]) }
            catch {
                if let index = groups?.firstIndex(where: { $0.id == id }) {
                    groups?[index].directoryActive = false
                    groups?[index].contacts = nil
                }
                Diagnostics.failure(.mailbox, "group.membership", error, phase: .skip)
            }
        }
    }

    mutating func setGroupContacts(_ directory: [Contact], for id: UUID) throws {
        guard let me = account?.accountId, let index = groups?.firstIndex(where: { $0.id == id }),
              let roster = groups?[index].descriptor else { throw GroupMessagingError.unavailable }
        let members = Set(roster.members)
        let ids = Set(directory.map(\.id))
        guard ids.count == directory.count, ids.isSubset(of: members) else { throw ClientError.invalidEnvelope }
        groups?[index].contacts = directory.filter { $0.id != me }.sorted { $0.id.wire < $1.id.wire }
    }

    func groupRecipients(_ id: UUID) throws -> [Contact] {
        guard let me = account?.accountId, let group = groups?.first(where: { $0.id == id }),
              let descriptor = group.descriptor else { throw GroupMessagingError.unavailable }
        guard let peers = group.contacts, Set(peers.map(\.id)) == Set(descriptor.members).subtracting([me]) else {
            throw GroupMessagingError.incompleteDirectory
        }
        for peer in peers {
            let permission = groupAccess(to: peer)
            guard permission == .available else { throw permission }
        }
        return peers
    }

    func groupAccess(to peer: Contact) -> ContactAccess {
        if let direct = contacts.first(where: { $0.id == peer.id }) {
            if direct.blocked { return .blocked }
            if direct.deviceId != peer.deviceId || direct.identityKey != peer.identityKey { return .identityChanged }
        }
        return access(to: peer)
    }

    func groupPeer(_ id: UUID, accountID: UUID) -> Contact? {
        guard let me = account?.accountId, let group = groups?.first(where: { $0.id == id }),
              let roster = group.descriptor, roster.isValid(for: me), roster.members.contains(accountID),
              accountID != me else { return nil }
        return group.contacts?.first { $0.id == accountID }
    }

    mutating func queueGroup(_ text: String, groupID: UUID, bundles: [UUID: PublicBundle], now: Int64,
                             burnDuration: BurnDuration? = nil) throws {
        guard let me = account?.accountId, let index = groups?.firstIndex(where: { $0.id == groupID }),
              let roster = groups?[index].descriptor else { throw GroupMessagingError.unavailable }
        let peers = try groupRecipients(groupID)
        var next = self
        let id = UUID()
        let payload = GroupText(groupId: groupID, groupMessageId: id, rosterHash: roster.rosterHash, text: text,
                                burnDuration: burnDuration)
        var deliveries: [GroupDelivery] = []
        for peer in peers {
            let bundle = bundles[peer.id]
            if let bundle, bundle.identity != peer.identityKey { throw ClientError.changedContact }
            let packet = try next.crypto.prepare(.groupText(payload), from: me, to: peer.id, bundle: bundle)
            next.bind(peer)
            next.enqueue(packet, for: peer, now: now, groupID: groupID)
            deliveries.append(GroupDelivery(recipient: peer.id, packetId: packet.id, status: .pending))
        }
        next.groups?[index].messages.append(GroupChatMessage(id: id, sender: me, text: text, activityAtMs: now,
                                                              deliveries: deliveries, burnDuration: burnDuration))
        self = next
        Diagnostics.event(.mailbox, "group.queue", .ok, count: deliveries.count)
    }

    mutating func recordGroupText(_ content: GroupText, from sender: UUID, now: Int64) {
        guard let index = groups?.firstIndex(where: { $0.id == content.groupId }) else { return }
        let key = BurnedGroupMessage(sender: sender, id: content.groupMessageId)
        guard groups?[index].burnedMessages?.contains(key) != true else { return }
        if groups?[index].messages.contains(where: { $0.sender == sender && $0.id == content.groupMessageId }) == true {
            Diagnostics.event(.mailbox, "group.message", .skip, reason: .duplicate)
            return
        }
        groups?[index].messages.append(GroupChatMessage(id: content.groupMessageId, sender: sender, text: content.text,
                                                          activityAtMs: now, burnDuration: content.burnDuration))
        Diagnostics.event(.mailbox, "group.message", .ok)
    }

    mutating func recordGroupDelivery(_ packet: UUID, in group: UUID, status: Delivery, reference: UUID? = nil,
                                      now: Int64 = milliseconds()) {
        guard let g = groups?.firstIndex(where: { $0.id == group }) else { return }
        for (m, chat) in (groups?[g].messages ?? []).enumerated() {
            guard let d = chat.deliveries?.firstIndex(where: { $0.packetId == packet }) else { continue }
            groups?[g].messages[m].deliveries?[d].status = status
            if status == .accepted, let duration = chat.burnDuration, chat.burnDeadlineMs == nil {
                groups?[g].messages[m].burnDeadlineMs = duration.deadline(after: now)
            }
            if let reference { groups?[g].messages[m].deliveries?[d].reference = reference }
            Diagnostics.event(.mailbox, "group.delivery", .ok)
            return
        }
    }
}
