// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

struct Account: Codable {
    let accountId: UUID
    let deviceId: UUID
    let token: String
    var nickname: String? = nil
    var avatarVersion: String? = nil
}

enum ContactAccess: Error {
    case available, blocked, identityChanged, missing
}

struct Contact: Codable, Identifiable, Equatable {
    let accountId: UUID
    let deviceId: UUID
    let identityKey: Data
    var blocked: Bool
    var nickname: String? = nil
    var avatarVersion: String? = nil
    var displayName: String { nickname.flatMap(Nickname.normalize) ?? "未设置昵称" }
    var id: UUID { accountId }
}

struct Outgoing: Codable, Equatable {
    let recipientAccountId: UUID
    let recipientDeviceId: UUID
    let messageId: UUID
    let expiresAtMs: Int64
    let ciphertext: Data
    var groupId: UUID? = nil

    func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(recipientAccountId.wire, forKey: .recipientAccountId)
        try body.encode(recipientDeviceId.wire, forKey: .recipientDeviceId)
        try body.encode(messageId.wire, forKey: .messageId)
        try body.encode(expiresAtMs, forKey: .expiresAtMs)
        try body.encode(ciphertext, forKey: .ciphertext)
        try body.encodeIfPresent(groupId?.wire, forKey: .groupId)
    }
}

struct Incoming: Codable {
    let sequence: Int64
    let reference: UUID
    let messageId: UUID
    let senderAccountId: UUID
    let senderDeviceId: UUID
    let expiresAtMs: Int64
    let ciphertext: Data
    var groupId: UUID? = nil
}

enum Delivery: String, Codable {
    case pending, accepted, received, unreadable, expired, unconfirmed
}
enum RecallState: String, Codable {
    case requested, processed, recalled
}
struct ChatMessage: Codable, Identifiable {
    let id: UUID
    let peer: UUID
    let outgoing: Bool
    private var ordinaryText: String?
    private var burnText: String?
    var text: String? {
        get { burnDuration == nil ? ordinaryText : burnText }
        set {
            ordinaryText = burnDuration == nil ? newValue : nil
            burnText = burnDuration == nil ? nil : newValue
        }
    }
    var status: Delivery
    var reference: UUID?
    var recallState: RecallState?
    var activityAtMs: Int64?
    let burnDuration: BurnDuration?
    var burnDeadlineMs: Int64?
    var attachment: ChatAttachment?

    private enum CodingKeys: String, CodingKey {
        case id, peer, outgoing, status, reference, recallState, activityAtMs, burnDuration, burnDeadlineMs, burnText, attachment
        case ordinaryText = "text"
    }

    init(id: UUID, peer: UUID, outgoing: Bool, text: String?, status: Delivery, reference: UUID? = nil,
         recallState: RecallState? = nil, activityAtMs: Int64? = nil,
         burnDuration: BurnDuration? = nil, burnDeadlineMs: Int64? = nil, attachment: ChatAttachment? = nil) {
        self.id = id
        self.peer = peer
        self.outgoing = outgoing
        self.status = status
        self.reference = reference
        self.recallState = recallState
        self.activityAtMs = activityAtMs
        self.burnDuration = burnDuration
        self.burnDeadlineMs = burnDeadlineMs
        self.text = text
        self.attachment = attachment
    }
}

struct Settings: Codable {
    var showBody = false
    var burnDefaults: [String: BurnDuration]?
}
struct Profile: Codable {
    var crypto: ClientState
    var account: Account?
    var server: URL?
    var contacts: [Contact] = []
    // The first session pins both the service device and the locally authenticated identity.
    private var devices: [UUID: UUID] = [:]
    var settings = Settings()
    var messages: [ChatMessage] = []
    var groups: [GroupConversation]?
    var outbox: [Outgoing] = []
    var attachmentUploads: [AttachmentUpload]?
    var historyDeletions: [HistoryDeletionState]?
    var acks: Set<UUID> = []
    var cursor: Int64 = 0
    // Older clients advanced past envelopes requiring the group-capable mailbox protocol.
    var groupMailboxVersion: Int? = 1
    var deferredGroupEnvelopes: [Incoming]? = nil

    init() throws { crypto = try ClientState() }

    func access(to peer: Contact?) -> ContactAccess {
        guard let peer else { return .missing }
        guard !peer.blocked else { return .blocked }
        return matchesBinding(peer) ? .available : .identityChanged
    }

    func access(forSending selected: Contact) -> ContactAccess {
        let current = contacts.first { $0.id == selected.id }
        let permission = access(to: current)
        guard permission == .available else { return permission }
        return current?.identityKey == selected.identityKey && current?.deviceId == selected.deviceId ? .available : .identityChanged
    }

    func allows(_ peer: Contact) -> Bool { access(to: peer) == .available }

    private func matchesBinding(_ peer: Contact) -> Bool {
        let key = crypto.peerIdentity(peer.id)
        return (key == nil || key == peer.identityKey) && (devices[peer.id] == nil || devices[peer.id] == peer.deviceId)
    }

    func retryAccess(for outgoing: Outgoing) -> ContactAccess {
        if let group = outgoing.groupId {
            do {
                let peers = try groupRecipients(group)
                guard let peer = peers.first(where: { $0.id == outgoing.recipientAccountId }) else { return .missing }
                return peer.deviceId == outgoing.recipientDeviceId ? .available : .identityChanged
            } catch let permission as ContactAccess { return permission }
            catch { return .missing }
        }
        let peer = contacts.first { $0.id == outgoing.recipientAccountId }
        let permission = access(to: peer)
        guard permission == .available else { return permission }
        return peer?.deviceId == outgoing.recipientDeviceId ? .available : .identityChanged
    }

    func canRetry(_ outgoing: Outgoing) -> Bool { retryAccess(for: outgoing) == .available }

    mutating func queue(_ text: String, for peer: Contact, bundle: PublicBundle?, now: Int64,
                        burnDuration: BurnDuration? = nil) throws -> Outgoing {
        guard let account else { throw ClientError.missingAccount }
        guard access(forSending: peer) == .available, bundle == nil || bundle?.identity == peer.identityKey else {
            throw ClientError.changedContact
        }
        let body = burnDuration.map { MessageBody.burnText(text, $0) } ?? .text(text)
        let packet = try crypto.prepare(body, from: account.accountId, to: peer.id, bundle: bundle,
                                        historyVersion: historyVersion(for: .direct(peer.id)))
        bind(peer)
        messages.append(ChatMessage(id: packet.id, peer: peer.id, outgoing: true, text: text, status: .pending,
                                    activityAtMs: now, burnDuration: burnDuration))
        return enqueue(packet, for: peer, now: now)
    }

    mutating func bind(_ peer: Contact) { devices[peer.id] = peer.deviceId }

    @discardableResult
    mutating func enqueue(_ packet: Packet, for peer: Contact, now: Int64, groupID: UUID? = nil) -> Outgoing {
        let item = Outgoing(recipientAccountId: peer.id, recipientDeviceId: peer.deviceId, messageId: packet.id,
                            expiresAtMs: now + 6 * 86_400_000, ciphertext: packet.ciphertext, groupId: groupID)
        outbox.append(item)
        return item
    }

    mutating func recall(_ message: ChatMessage, for peer: Contact, now: Int64) throws {
        guard let account else { throw ClientError.missingAccount }
        let access = access(forSending: peer)
        guard access == .available else { throw access }
        guard message.outgoing, message.peer == peer.id,
              let index = messages.firstIndex(where: { $0.outgoing && $0.peer == peer.id && $0.id == message.id })
        else { throw ClientError.invalidEnvelope }
        guard messages[index].recallState == nil else { return }
        let packet = try crypto.prepare(.recall(message.id), from: account.accountId, to: peer.id,
                                        historyVersion: historyVersion(for: .direct(peer.id)))
        // A timed-out submission may already be on the server. Always send the control.
        outbox.removeAll { $0.messageId == message.id && $0.recipientAccountId == peer.id }
        enqueue(packet, for: peer, now: now)
        messages[index].text = nil
        messages[index].attachment = nil
        attachmentUploads?.removeAll { $0.packets.contains(message.id) }
        messages[index].recallState = .requested
    }

    mutating func accept(_ outgoing: Outgoing, reference: UUID, now: Int64 = milliseconds()) {
        outbox.removeAll { $0 == outgoing }
        if let group = outgoing.groupId {
            recordGroupDelivery(outgoing.messageId, in: group, status: .accepted, reference: reference, now: now)
            return
        }
        guard let index = messages.firstIndex(where: { $0.outgoing && $0.peer == outgoing.recipientAccountId && $0.id == outgoing.messageId }) else { return }
        messages[index].status = .accepted
        messages[index].reference = reference
        if let duration = messages[index].burnDuration, messages[index].burnDeadlineMs == nil {
            messages[index].burnDeadlineMs = duration.deadline(after: now)
        }
    }

    private func sender(of envelope: Incoming, now: Int64) -> Contact? {
        func discard(_ reason: DiagnosticReason) -> Contact? {
            Diagnostics.event(.mailbox, "inbox.discard", .skip, reason: reason)
            return nil
        }
        guard envelope.expiresAtMs > now else { return discard(.expired) }
        let sender: Contact?
        if let group = envelope.groupId {
            sender = groupPeer(group, accountID: envelope.senderAccountId)
        } else {
            sender = contacts.first(where: { $0.id == envelope.senderAccountId })
        }
        guard let peer = sender else { return discard(.unknownSender) }
        guard !peer.blocked else { return discard(.blocked) }
        guard peer.deviceId == envelope.senderDeviceId else { return discard(.deviceChanged) }
        if let reason = groupAccess(to: peer).diagnosticReason { return discard(reason) }
        return peer
    }

    private func opened(_ envelope: Incoming, from peer: Contact) throws -> (ClientState, MessageContent)? {
        guard let account else { throw ClientError.missingAccount }
        var copy = crypto
        let packet = Packet(id: envelope.messageId, ciphertext: envelope.ciphertext)
        guard let content = try copy.receiveContent(packet, from: peer.id, to: account.accountId) else { return nil }
        guard copy.peerIdentity(peer.id) == peer.identityKey else { throw ClientError.changedContact }
        let matches: Bool
        switch content.body {
        case .attachment(let offer):
            matches = offer.matches(envelope: envelope, in: self)
        case .groupText(let content):
            let pinned = groups?.first { $0.id == content.groupId }?.descriptor
            matches = envelope.groupId == content.groupId && pinned?.rosterHash == content.rosterHash
        default: matches = envelope.groupId == nil
        }
        guard matches else {
            Diagnostics.event(.protocolState, "inbox.routeMismatch", .skip, reason: .ineligible)
            return nil
        }
        return (copy, content)
    }

    func notificationBody(for envelope: Incoming, now: Int64) throws -> MessageBody? {
        try notificationContent(for: envelope, now: now)?.body
    }

    func notificationContent(for envelope: Incoming, now: Int64) throws -> MessageContent? {
        guard !acks.contains(envelope.reference), let peer = sender(of: envelope, now: now) else { return nil }
        guard !messages.contains(where: { !$0.outgoing && $0.peer == peer.id && $0.id == envelope.messageId }) else { return nil }
        guard let content = try opened(envelope, from: peer)?.1, content.body.burnDuration == nil else { return nil }
        if envelope.groupId == nil, (content.historyVersion ?? 0) < (historyVersion(for: .direct(peer.id)) ?? 0) { return nil }
        return content
    }

    mutating func consume(_ envelope: Incoming, now: Int64) throws {
        guard !acks.contains(envelope.reference) else {
            Diagnostics.event(.mailbox, "inbox.replay", .skip, reason: .duplicate)
            return
        }
        guard let peer = sender(of: envelope, now: now) else {
            acks.insert(envelope.reference)
            return
        }
        let existing = messages.firstIndex { !$0.outgoing && $0.peer == peer.id && $0.id == envelope.messageId }
        let opened: (ClientState, MessageContent)?
        do {
            opened = try self.opened(envelope, from: peer)
        } catch {
            Diagnostics.failure(.protocolState, "inbox.decrypt", error)
            if existing == nil, envelope.groupId == nil, historyVersion(for: .direct(peer.id)) == nil {
                messages.append(ChatMessage(id: envelope.messageId, peer: peer.id, outgoing: false, text: nil, status: .unreadable, activityAtMs: now))
            }
            acks.insert(envelope.reference)
            return
        }
        if let (newState, content) = opened {
            var session = newState
            if envelope.groupId != nil {
                try apply(content.body, messageID: envelope.messageId, from: peer, existing: nil, session: &session, now: now)
            } else {
                try applyDirect(content, from: peer, existing: existing, session: &session, now: now)
            }
            crypto = session
            bind(peer)
        }
        acks.insert(envelope.reference)
    }

    private mutating func applyDirect(_ content: MessageContent, from peer: Contact, existing: Int?,
                                      session: inout ClientState, now: Int64) throws {
        let received = content.historyVersion ?? 0
        let current = historyVersion(for: .direct(peer.id)) ?? 0
        if content.body == .historyDeleted {
            confirmHistoryDeletion(from: peer.id, version: received)
            return
        }
        // The authenticated version also travels with subsequent messages: a new text or photo
        // may arrive before the deletion command. Replaying that command then preserves the new row.
        if received > current { clearDirectHistory(with: peer.id, version: received) }
        if content.body == .deleteHistory {
            guard let me = account?.accountId else { throw ClientError.missingAccount }
            let ack = try session.prepare(.historyDeleted, from: me, to: peer.id, historyVersion: received)
            enqueue(ack, for: peer, now: now)
        } else if received >= current {
            try apply(content.body, messageID: content.id, from: peer, existing: received > current ? nil : existing,
                      session: &session, now: now)
        } else {
            Diagnostics.event(.mailbox, "history.clear.suppressed", .skip)
        }
    }

    private mutating func apply(_ body: MessageBody, messageID: UUID, from peer: Contact, existing: Int?,
                                session: inout ClientState, now: Int64) throws {
        switch body {
        case .deleteHistory, .historyDeleted: throw ClientError.invalidEnvelope
        case .attachment(let offer):
            recordAttachment(offer, packetID: messageID, sender: peer.id, existing: existing, now: now)
        case .groupText(let content):
            recordGroupText(content, from: peer.id, now: now)
        case .text(let text), .burnText(let text, _):
            if existing == nil {
                messages.append(ChatMessage(id: messageID, peer: peer.id, outgoing: false, text: text, status: .received,
                                            activityAtMs: now, burnDuration: body.burnDuration))
            }
        case .recall(let target):
            try processRecall(target, from: peer, session: &session, now: now)
        case .recallAck(let target):
            if let index = messages.firstIndex(where: { $0.id == target && $0.peer == peer.id && $0.outgoing && $0.recallState == .requested }) {
                messages[index].recallState = .processed
                Diagnostics.event(.mailbox, "recall.receipt", .ok)
            } else {
                Diagnostics.event(.mailbox, "recall.receipt", .skip, reason: .ineligible)
            }
        }
    }

    private mutating func processRecall(_ target: UUID, from peer: Contact, session: inout ClientState, now: Int64) throws {
        guard let account else { throw ClientError.missingAccount }
        let index = messages.firstIndex { $0.id == target && !$0.outgoing && $0.peer == peer.id }
        if index == nil && messages.contains(where: { $0.id == target }) {
            Diagnostics.event(.mailbox, "recall.apply", .skip, reason: .ineligible)
            return
        }
        // The deletion and its encrypted receipt are saved together before the outbox can submit.
        let ack = try session.prepare(.recallAck(target), from: account.accountId, to: peer.id,
                                        historyVersion: historyVersion(for: .direct(peer.id)))
        if let index {
            messages[index].text = nil
            messages[index].attachment = nil
            messages[index].recallState = .recalled
        } else {
            messages.append(ChatMessage(id: target, peer: peer.id, outgoing: false, text: nil,
                                        status: .received, recallState: .recalled, activityAtMs: now))
        }
        enqueue(ack, for: peer, now: now)
        Diagnostics.event(.mailbox, "recall.apply", .ok)
    }
}

func milliseconds(_ date: Date = Date()) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

extension ContactAccess {
    var diagnosticReason: DiagnosticReason? {
        switch self {
        case .available: return nil
        case .identityChanged: return .identityChanged
        case .blocked: return .blocked
        case .missing: return .missingContact
        }
    }
}
