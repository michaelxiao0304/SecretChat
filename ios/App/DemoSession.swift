// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation

/// Each participant owns an independent Signal identity and vault. Only the in-process relay is shared.
@MainActor
final class DemoSession {
    let model: DeviceModel
    private struct Phone {
        let id: UUID
        let model: DeviceModel
    }

    private let relay: DemoRelay
    private let directory: URL
    private var peers: [Phone] = []
    private var answered: Set<UUID> = []
    private var syncing = false
    private var synchronizedRevision: UInt64?
    private var closed = false

    private init(model: DeviceModel, relay: DemoRelay, directory: URL) {
        self.model = model
        self.relay = relay
        self.directory = directory
    }

    static func start() async throws -> DemoSession {
        let directory = FileManager.default.temporaryDirectory.appending(path: "SecretChatDemoSession-" + UUID().wire,
                                                                         directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        let relay = DemoRelay()
        do {
            let owner = try await makePhone("体验用户", in: directory, relay: relay) { account, bundle in
                try relay.add(account, bundle: bundle, autoAcceptRequests: false)
            }
            let session = DemoSession(model: owner.model, relay: relay, directory: directory)
            try await session.seed(owner: owner.id)
            try Task.checkCancellation()
            return session
        } catch {
            relay.close()
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    nonisolated private static func initialProfile(_ account: Account, base: String) async throws -> Profile {
        try Task.checkCancellation()
        var state = try Profile()
        state.account = account
        state.server = try ServerAddress.parse(base)
        return state
    }

    private static func makePhone(_ name: String, in root: URL, relay: DemoRelay,
                                  register: (Account, PublicBundle) throws -> Void) async throws -> Phone {
        let account = Account(accountId: UUID(), deviceId: UUID(), token: UUID().wire, nickname: name)
        let state = try await initialProfile(account, base: DemoRelay.base)
        let bundle = try state.crypto.publicBundle()
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: root.path) else { throw CancellationError() }
        let folder = root.appending(path: account.accountId.wire, directoryHint: .isDirectory)
        do {
            let vault = try Vault(directory: folder, key: SymmetricKey(size: .bits256))
            try vault.save(state)
            var unopened: Vault? = vault
            let device = DeviceModel(isDemo: true, openVault: {
                guard let storage = unopened else { throw ClientError.unavailableStorage }
                unopened = nil
                return storage
            }, makeService: relay.service)
            device.open()
            guard device.profile?.account?.accountId == account.accountId else { throw ClientError.unavailableStorage }
            try register(account, bundle)
            return Phone(id: account.accountId, model: device)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func redeemInvite(_ code: String, nickname: String) async throws -> DirectoryUser {
        guard !closed, let owner = model.profile?.account?.accountId else { throw CancellationError() }
        guard let name = Nickname.normalize(nickname) else { throw Nickname.invalid }
        let phone = try await Self.makePhone(name, in: directory, relay: relay) { account, bundle in
            try relay.directory.consumeInvite(code, issuer: owner)
            try relay.add(account, bundle: bundle)
        }
        guard !closed else { phone.model.closeDemo(); throw CancellationError() }
        peers.append(phone)
        return DirectoryUser(accountId: phone.id, nickname: name)
    }

    private func seed(owner: UUID) async throws {
        for name in ["林夏", "陈舟", "许宁", "周遥"] {
            let phone = try await Self.makePhone(name, in: directory, relay: relay) { account, bundle in
                try relay.add(account, bundle: bundle)
            }
            peers.append(phone)
        }
        let lin = peers[0], chen = peers[1]
        relay.directory.befriend(owner, lin.id)
        relay.directory.befriend(owner, chen.id)
        relay.directory.requestFriendship(from: peers[3].id, to: owner)
        await model.refresh()
        await lin.model.refresh()
        await chen.model.refresh()
        guard let linContact = model.profile?.contacts.first(where: { $0.id == lin.id }),
              let ownerForLin = lin.model.profile?.contacts.first(where: { $0.id == owner }),
              let ownerForChen = chen.model.profile?.contacts.first(where: { $0.id == owner }) else { throw ContactAccess.missing }

        let draft = GroupDraft(title: "周末徒步", invited: [lin.id, chen.id])
        try await run(model) { _ = try await self.model.createGroup(draft) }
        try await run(lin.model) { try await lin.model.send("周六上午十点，在山脚的游客中心见。", to: ownerForLin) }
        try await run(chen.model) { try await chen.model.send("我带了路线图，周六见！", to: ownerForChen) }
        await model.refresh()
        try await run(model) { try await self.model.send("好，我会提前五分钟到。", to: linContact) }
        try await run(model) { try await self.model.sendGroup("周六十点在游客中心集合，大家记得带水。", id: draft.id) }
        await chen.model.refresh()
        let list = try AttachmentDraft(kind: .file, name: "徒步清单.txt",
                                       bytes: Data("周末徒步清单\n集合时间：周六上午十点\n集合地点：山脚游客中心\n随身携带：饮用水、雨具和路线图。".utf8))
        try await run(chen.model) { try await chen.model.sendAttachments([list], to: .group(draft.id), burnDuration: nil) }
        guard let state = model.profile else { throw ClientError.missingAccount }
        answered.formUnion(state.messages.filter(\.outgoing).map(\.id))
        answered.formUnion((state.groups ?? []).flatMap { $0.messages.filter { $0.sender == owner }.map(\.id) })
        await synchronize()
        guard model.profile?.groups?.first(where: { $0.id == draft.id })?.messages.contains(where: { $0.attachment != nil }) == true
        else { throw ClientError.invalidEnvelope }
    }

    /// User-visible DeviceModel operations serialize both the state mutation and any subsequent mailbox pass.
    private func run(_ device: DeviceModel, _ body: () async throws -> Void) async throws {
        try Task.checkCancellation()
        await device.perform(body)
        try Task.checkCancellation()
        if device.issue != nil { throw ClientError.invalidEnvelope }
    }

    func synchronize() async {
        guard !closed, !syncing, !Task.isCancelled, let owner = model.profile?.account?.accountId else { return }
        let devices = [model] + peers.map(\.model)
        for device in devices where device.burnCleanupDeadlineMs.map({ $0 <= device.burnClock() }) == true {
            device.purgeExpiredMessages()
        }
        let revision = relay.revision
        guard synchronizedRevision != revision || devices.contains(where: {
            guard let state = $0.profile else { return false }
            return state.outbox.contains(where: state.canRetry)
        }) else { return }
        syncing = true
        defer { syncing = false }
        await model.refresh()
        for peer in peers {
            guard !closed, !Task.isCancelled else { return }
            await peer.model.refresh()
            guard let state = peer.model.profile else { continue }
            for row in state.messages where !row.outgoing && row.peer == owner && row.status == .received && row.recallState == nil {
                await answer(row.id, group: nil, duration: row.burnDuration, attachment: row.attachment,
                             on: peer, owner: owner)
            }
            for group in state.groups ?? [] where group.directoryActive == true {
                for row in group.messages where row.sender == owner {
                    await answer(row.id, group: group.id, duration: row.burnDuration, attachment: row.attachment,
                                 on: peer, owner: owner)
                }
            }
        }
        guard !closed, !Task.isCancelled else { return }
        await model.refresh()
        // An envelope may arrive after its recipient's turn. Revisit any newer revision next time.
        if !closed, !Task.isCancelled, devices.allSatisfy({ $0.issue == nil && !$0.busy }) {
            synchronizedRevision = revision
        }
    }

    private func answer(_ id: UUID, group: UUID?, duration: BurnDuration?, attachment: ChatAttachment?,
                        on peer: Phone, owner: UUID) async {
        guard !closed, !Task.isCancelled, !answered.contains(id), current(id, group: group, peer: peer.id) else { return }
        // A timer starts only for a simulated reader of text. A receipt for a sealed file never opens its contents.
        if duration != nil && attachment == nil {
            await peer.model.openBurnMessage(id: id, sender: owner, group: group)
        }
        await peer.model.perform {
            guard !self.closed, self.current(id, group: group, peer: peer.id) else { return }
            let reply: String
            switch attachment?.kind {
            case .image: reply = "图片收到了，谢谢！"
            case .file: reply = "文件收到了，我稍后看。"
            case nil: reply = group == nil ? "收到你的消息了，我们保持联系。" : "收到，我也在群里。"
            }
            if let group {
                try await peer.model.sendGroup(reply, id: group, burnDuration: duration)
            } else {
                guard let recipient = peer.model.profile?.contacts.first(where: { $0.id == owner }) else { return }
                try await peer.model.send(reply, to: recipient, burnDuration: duration)
            }
            // Queuing committed. A transport retry must reuse the existing real packet.
            self.answered.insert(id)
        }
    }

    private func current(_ id: UUID, group: UUID?, peer: UUID) -> Bool {
        guard let state = model.profile else { return false }
        let now = model.burnClock()
        if let group {
            guard let chat = state.groups?.first(where: { $0.id == group }), chat.directoryActive == true,
                  let row = chat.messages.first(where: { $0.id == id && $0.sender == state.account?.accountId }),
                  let recipient = state.groupPeer(group, accountID: peer), state.groupAccess(to: recipient) == .available
            else { return false }
            return row.burnDeadlineMs.map { $0 > now } ?? true
        }
        guard let row = state.messages.first(where: { $0.id == id && $0.outgoing && $0.peer == peer }),
              row.recallState == nil, state.access(to: state.contacts.first { $0.id == peer }) == .available else { return false }
        return row.burnDeadlineMs.map { $0 > now } ?? true
    }

    func close() {
        guard !closed else { return }
        closed = true
        model.closeDemo()
        for peer in peers { peer.model.closeDemo() }
        peers.removeAll()
        answered.removeAll()
        relay.close()
        do { try FileManager.default.removeItem(at: directory) }
        catch { Diagnostics.failure(.storage, "demo.cleanup", error) }
    }
}
