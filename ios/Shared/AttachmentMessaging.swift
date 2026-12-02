// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

struct AttachmentGroupRoute: Codable, Equatable {
    let id: UUID
    let messageID: UUID
    let rosterHash: String
}

struct AttachmentOffer: Codable, Equatable {
    let attachment: ChatAttachment
    let burnDuration: BurnDuration?
    let group: AttachmentGroupRoute?

    var isValid: Bool {
        if burnDuration != nil && attachment.original != nil { return false }
        return group.map { GroupDescriptor.isRosterHash($0.rosterHash) } ?? true
    }

    func matches(envelope: Incoming, in profile: Profile) -> Bool {
        guard let group else { return envelope.groupId == nil }
        return group.id == envelope.groupId &&
            profile.groups?.first(where: { $0.id == group.id })?.descriptor?.rosterHash == group.rosterHash
    }
}

extension Profile {
    mutating func queueAttachment(_ attachment: ChatAttachment, to peer: Contact, bundle: PublicBundle?,
                                  now: Int64, burn: BurnDuration?) throws {
        guard let me = account?.accountId else { throw ClientError.missingAccount }
        guard access(forSending: peer) == .available, bundle == nil || bundle?.identity == peer.identityKey else {
            throw ClientError.changedContact
        }
        let offer = AttachmentOffer(attachment: attachment, burnDuration: burn, group: nil)
        let packet = try crypto.prepare(.attachment(offer), from: me, to: peer.id, bundle: bundle,
                                        historyVersion: historyVersion(for: .direct(peer.id)))
        bind(peer)
        enqueue(packet, for: peer, now: now)
        messages.append(ChatMessage(id: packet.id, peer: peer.id, outgoing: true, text: nil, status: .pending,
                                    activityAtMs: now, burnDuration: burn, attachment: attachment))
        addUpload(attachment, recipient: peer.id, group: nil, packets: [packet.id])
    }

    mutating func queueGroupAttachment(_ attachment: ChatAttachment, groupID: UUID, bundles: [UUID: PublicBundle],
                                       now: Int64, burn: BurnDuration?) throws {
        let peers = try groupRecipients(groupID)
        guard let me = account?.accountId, let index = groups?.firstIndex(where: { $0.id == groupID }),
              let descriptor = groups?[index].descriptor else { throw GroupMessagingError.unavailable }
        let route = AttachmentGroupRoute(id: groupID, messageID: UUID(), rosterHash: descriptor.rosterHash)
        let offer = AttachmentOffer(attachment: attachment, burnDuration: burn, group: route)
        var next = self
        var deliveries: [GroupDelivery] = []
        for peer in peers {
            let bundle = bundles[peer.id]
            if let bundle, bundle.identity != peer.identityKey { throw ClientError.changedContact }
            let packet = try next.crypto.prepare(.attachment(offer), from: me, to: peer.id, bundle: bundle)
            next.bind(peer)
            next.enqueue(packet, for: peer, now: now, groupID: groupID)
            deliveries.append(GroupDelivery(recipient: peer.id, packetId: packet.id, status: .pending))
        }
        next.groups?[index].messages.append(GroupChatMessage(id: route.messageID, sender: me, text: "", activityAtMs: now,
                                                             deliveries: deliveries, burnDuration: burn, attachment: attachment))
        next.addUpload(attachment, recipient: nil, group: groupID, packets: Set(deliveries.map(\.packetId)))
        self = next
    }

    private mutating func addUpload(_ ref: ChatAttachment, recipient: UUID?, group: UUID?, packets: Set<UUID>) {
        let uploads = ref.resources.map { resource in
            AttachmentUpload(id: resource.id, cacheTag: resource.cacheTag, sealedCount: resource.sealedCount,
                             recipientAccountId: recipient, groupId: group, packets: packets)
        }
        if attachmentUploads == nil { attachmentUploads = [] }
        attachmentUploads?.append(contentsOf: uploads)
    }

    mutating func recordAttachment(_ offer: AttachmentOffer, packetID: UUID, sender: UUID, existing: Int?, now: Int64) {
        if let route = offer.group {
            guard let i = groups?.firstIndex(where: { $0.id == route.id }),
                  groups?[i].burnedMessages?.contains(.init(sender: sender, id: route.messageID)) != true,
                  groups?[i].messages.contains(where: { $0.sender == sender && $0.id == route.messageID }) == false else { return }
            groups?[i].messages.append(GroupChatMessage(id: route.messageID, sender: sender, text: "", activityAtMs: now,
                                                        burnDuration: offer.burnDuration, attachment: offer.attachment))
        } else if existing == nil {
            messages.append(ChatMessage(id: packetID, peer: sender, outgoing: false, text: nil, status: .received,
                                        activityAtMs: now, burnDuration: offer.burnDuration, attachment: offer.attachment))
        }
    }

    func readableAttachment(_ ref: ChatAttachment, now: Int64) -> Bool {
        permitsAttachment(ref, now: now, includeUnopened: false)
    }

    func permitsAttachment(_ ref: ChatAttachment, now: Int64, includeUnopened: Bool, original: Bool = false) -> Bool {
        guard let me = account?.accountId, !original || ref.original != nil else { return false }
        func visible(own: Bool, duration: BurnDuration?, deadline: Int64?) -> Bool {
            if original && duration != nil { return false }
            if let deadline { return deadline > now }
            return own || duration == nil || includeUnopened
        }
        for row in messages where row.attachment == ref && row.recallState == nil {
            if visible(own: row.outgoing, duration: row.burnDuration, deadline: row.burnDeadlineMs),
               row.outgoing || access(to: contacts.first { $0.id == row.peer }) == .available { return true }
        }
        for group in groups ?? [] {
            for row in group.messages where row.attachment == ref {
                guard visible(own: row.sender == me, duration: row.burnDuration, deadline: row.burnDeadlineMs) else { continue }
                if row.sender == me { return true }
                if let sender = groupPeer(group.id, accountID: row.sender), groupAccess(to: sender) == .available { return true }
            }
        }
        return false
    }
}
