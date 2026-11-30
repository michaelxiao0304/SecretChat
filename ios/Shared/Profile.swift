// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

struct Account: Codable {
    let accountId: UUID
    let deviceId: UUID
    let token: String
    var nickname: String? = nil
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
    var displayName: String { nickname.flatMap(Nickname.normalize) ?? "未设置昵称" }
    var id: UUID { accountId }
}

struct Outgoing: Codable, Equatable {
    let recipientAccountId: UUID
    let recipientDeviceId: UUID
    let messageId: UUID
    let expiresAtMs: Int64
    let ciphertext: Data

    func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(recipientAccountId.wire, forKey: .recipientAccountId)
        try body.encode(recipientDeviceId.wire, forKey: .recipientDeviceId)
        try body.encode(messageId.wire, forKey: .messageId)
        try body.encode(expiresAtMs, forKey: .expiresAtMs)
        try body.encode(ciphertext, forKey: .ciphertext)
    }
}

struct Incoming: Decodable {
    let sequence: Int64
    let reference: UUID
    let messageId: UUID
    let senderAccountId: UUID
    let senderDeviceId: UUID
    let expiresAtMs: Int64
    let ciphertext: Data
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
    var text: String?
    var status: Delivery
    var reference: UUID?
    var recallState: RecallState?
}

struct Settings: Codable {
    var showBody = false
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
    var outbox: [Outgoing] = []
    var acks: Set<UUID> = []
    var cursor: Int64 = 0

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
        let peer = contacts.first { $0.id == outgoing.recipientAccountId }
        let permission = access(to: peer)
        guard permission == .available else { return permission }
        return peer?.deviceId == outgoing.recipientDeviceId ? .available : .identityChanged
    }

    func canRetry(_ outgoing: Outgoing) -> Bool { retryAccess(for: outgoing) == .available }

    mutating func queue(_ text: String, for peer: Contact, bundle: PublicBundle?, now: Int64) throws -> Outgoing {
        guard let account else { throw ClientError.missingAccount }
        guard access(forSending: peer) == .available, bundle == nil || bundle?.identity == peer.identityKey else {
            throw ClientError.changedContact
        }
        let packet = try crypto.prepare(text, from: account.accountId, to: peer.id, bundle: bundle)
        devices[peer.id] = peer.deviceId
        messages.append(ChatMessage(id: packet.id, peer: peer.id, outgoing: true, text: text, status: .pending))
        return enqueue(packet, for: peer, now: now)
    }

    @discardableResult
    private mutating func enqueue(_ packet: Packet, for peer: Contact, now: Int64) -> Outgoing {
        let item = Outgoing(recipientAccountId: peer.id, recipientDeviceId: peer.deviceId, messageId: packet.id,
                            expiresAtMs: now + 6 * 86_400_000, ciphertext: packet.ciphertext)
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
        let packet = try crypto.prepare(.recall(message.id), from: account.accountId, to: peer.id)
        // A timed-out submission may already be on the server. Always send the control.
        outbox.removeAll { $0.messageId == message.id && $0.recipientAccountId == peer.id }
        enqueue(packet, for: peer, now: now)
        messages[index].text = nil
        messages[index].recallState = .requested
    }

    mutating func accept(_ outgoing: Outgoing, reference: UUID) {
        outbox.removeAll { $0.messageId == outgoing.messageId }
        guard let index = messages.firstIndex(where: { $0.outgoing && $0.peer == outgoing.recipientAccountId && $0.id == outgoing.messageId }) else { return }
        messages[index].status = .accepted
        messages[index].reference = reference
    }

    private func sender(of envelope: Incoming, now: Int64) -> Contact? {
        func discard(_ reason: DiagnosticReason) -> Contact? {
            Diagnostics.event(.mailbox, "inbox.discard", .skip, reason: reason)
            return nil
        }
        guard envelope.expiresAtMs > now else { return discard(.expired) }
        guard let peer = contacts.first(where: { $0.id == envelope.senderAccountId }) else { return discard(.unknownSender) }
        guard !peer.blocked else { return discard(.blocked) }
        guard peer.deviceId == envelope.senderDeviceId else { return discard(.deviceChanged) }
        guard matchesBinding(peer) else { return discard(.identityChanged) }
        return peer
    }

    private func opened(_ envelope: Incoming, from peer: Contact) throws -> (ClientState, MessageBody)? {
        guard let account else { throw ClientError.missingAccount }
        var copy = crypto
        let packet = Packet(id: envelope.messageId, ciphertext: envelope.ciphertext)
        guard let body = try copy.receive(packet, from: peer.id, to: account.accountId) else { return nil }
        guard copy.peerIdentity(peer.id) == peer.identityKey else { throw ClientError.changedContact }
        return (copy, body)
    }

    func notificationBody(for envelope: Incoming, now: Int64) throws -> MessageBody? {
        guard !acks.contains(envelope.reference), let peer = sender(of: envelope, now: now) else { return nil }
        guard !messages.contains(where: { !$0.outgoing && $0.peer == peer.id && $0.id == envelope.messageId }) else { return nil }
        return try opened(envelope, from: peer)?.1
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
        let opened: (ClientState, MessageBody)?
        do {
            opened = try self.opened(envelope, from: peer)
        } catch {
            Diagnostics.failure(.protocolState, "inbox.decrypt", error)
            if existing == nil {
                messages.append(ChatMessage(id: envelope.messageId, peer: peer.id, outgoing: false, text: nil, status: .unreadable))
            }
            acks.insert(envelope.reference)
            return
        }
        if let (newState, body) = opened {
            var session = newState
            try apply(body, messageID: envelope.messageId, from: peer, existing: existing, session: &session, now: now)
            crypto = session
            devices[peer.id] = peer.deviceId
        }
        acks.insert(envelope.reference)
    }

    private mutating func apply(_ body: MessageBody, messageID: UUID, from peer: Contact, existing: Int?,
                                session: inout ClientState, now: Int64) throws {
        switch body {
        case .text(let text):
            if existing == nil {
                messages.append(ChatMessage(id: messageID, peer: peer.id, outgoing: false, text: text, status: .received))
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
        let ack = try session.prepare(.recallAck(target), from: account.accountId, to: peer.id)
        if let index {
            messages[index].text = nil
            messages[index].recallState = .recalled
        } else {
            messages.append(ChatMessage(id: target, peer: peer.id, outgoing: false, text: nil,
                                        status: .received, recallState: .recalled))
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
