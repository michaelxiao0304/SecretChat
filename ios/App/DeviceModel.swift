// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import SwiftUI
import UserNotifications
import UIKit

@MainActor
final class DeviceModel: ObservableObject {
    @Published private(set) var profile: Profile?
    @Published private(set) var busy = false
    @Published var issue: String?
    @Published private(set) var knownServers: [URL] = []
    @Published private(set) var workspaceID = UUID()
    @Published private var inactiveBurnDeadlineMs: Int64?
    private var rootVault: Vault?
    private(set) var vault: Vault?
    private(set) var attachmentDownloads = AttachmentDownloads()
    private var pendingRefresh = false
    private var waitingOperations: [CheckedContinuation<Void, Never>] = []
    private var apnsToken: Data?
    private var boundToken: Data?
    let isDemo: Bool
    private var demoClosed = false

    private let openVault: () throws -> Vault
    let burnClock: () -> Int64
    private let makeService: (String, String?) throws -> Service

    init(isDemo: Bool = false, burnClock: @escaping () -> Int64 = { milliseconds() },
         openVault: @escaping () throws -> Vault = { try Vault.shared(createKey: true) },
         makeService: @escaping (String, String?) throws -> Service = { try Service(base: $0, token: $1) }) {
        self.isDemo = isDemo
        self.openVault = openVault
        self.burnClock = burnClock
        self.makeService = makeService
    }

    func open() {
        guard vault == nil, !demoClosed else { return }
        Diagnostics.$traceID.withValue(UUID()) { openStorage() }
    }

    func closeDemo() {
        guard isDemo, !demoClosed else { return }
        demoClosed = true
        workspaceID = UUID()
        attachmentDownloads.cancelAll()
        pendingRefresh = false
        rootVault = nil
        vault = nil
        inactiveBurnDeadlineMs = nil
        profile = nil
    }

    private func openStorage() {
        Diagnostics.event(.lifecycle, "app.open", .begin)
        do {
            let storage = try openVault()
            let selection = try storage.selection()
            var initial = try selection.profile ?? Profile()
            let purged = initial.purgeBurnMessages(now: burnClock())
            if purged || selection.profile == nil { try selection.vault.save(initial) }
            else { selection.vault.pruneAttachments(in: initial) }
            rootVault = storage
            vault = selection.vault
            knownServers = selection.servers
            profile = initial
            checkInactiveDeadlines()
            removeDeletedHistoryPreviews(in: initial, previous: nil)
            removeRecalledPreviews(in: initial)
            issue = nil
            Diagnostics.event(.lifecycle, "app.open", .ok)
        } catch {
            Diagnostics.failure(.storage, "app.open", error)
            issue = error.localizedDescription
        }
    }

    func save(_ snapshot: Profile) throws {
        guard let vault else { throw ClientError.unavailableStorage }
        // A mailbox write can resume after the expiry timer fired.
        var next = snapshot
        _ = next.purgeBurnMessages(now: burnClock())
        if let active = profile?.server {
            guard let destination = next.server,
                  try ServerAddress.parse(destination.absoluteString) == ServerAddress.parse(active.absoluteString)
            else { throw ClientError.invalidServer }
        }
        try vault.save(next)
        if let previous = profile {
            if previous.contacts != next.contacts {
                let retained = Set(next.contacts.filter { !$0.blocked && $0.avatarVersion != nil }.map(\.id))
                for peer in previous.contacts where peer.avatarVersion != nil && !retained.contains(peer.id) {
                    vault.cacheAvatar(nil, for: peer.id)
                }
            }
            if let old = previous.account, old.avatarVersion != nil,
               next.account?.accountId != old.accountId || next.account?.avatarVersion != old.avatarVersion {
                vault.cacheAvatar(nil, for: old.accountId)
            }
        }
        if !isDemo {
            removeDeletedHistoryPreviews(in: next, previous: profile)
            if next.cursor != profile?.cursor { removeRecalledPreviews(in: next) }
        }
        profile = next
    }

    private func removeDeletedHistoryPreviews(in state: Profile, previous: Profile?) {
        guard state.historyDeletions != previous?.historyDeletions else { return }
        for entry in state.historyDeletions ?? [] where previous?.historyVersion(for: entry.destination) != entry.version {
            Task { await NotificationPreview.removeHistory(peer: entry.peerID, before: entry.version) }
        }
    }

    private func removeRecalledPreviews(in state: Profile) {
        let identifiers = Set(state.messages.lazy.filter { $0.recallState == .recalled }.map {
            NotificationPreview.identifier(peer: $0.peer, message: $0.id)
        })
        guard !identifiers.isEmpty else { return }
        Task { await NotificationPreview.removeDelivered(identifiers) }
    }

    func service() throws -> Service {
        guard let server = profile?.server, let account = profile?.account else { throw ClientError.missingAccount }
        return try makeService(server.absoluteString, account.token)
    }

    func switchService(to input: String) async {
        guard !isDemo else { return }
        await perform {
            guard let rootVault else { throw ClientError.unavailableStorage }
            let destination = try ServerAddress.parse(input)
            if let current = profile?.server, try ServerAddress.parse(current.absoluteString) == destination { return }
            let selection = try rootVault.select(destination, now: burnClock())
            vault = selection.vault
            knownServers = selection.servers
            pendingRefresh = false
            boundToken = nil
            issue = nil
            attachmentDownloads.cancelAll()
            attachmentDownloads = AttachmentDownloads()
            workspaceID = UUID()
            profile = selection.profile
            if let state = selection.profile { selection.vault.pruneAttachments(in: state) }
            checkInactiveDeadlines()
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
            Diagnostics.event(.account, "service.switched", .ok)
        }
    }

    // All app writes run here. A wakeup during another operation schedules one further pass.
    func perform(_ action: () async throws -> Void) async {
        guard !demoClosed else { return }
        let origin = workspaceID
        if busy {
            await withCheckedContinuation { waitingOperations.append($0) }
        } else {
            busy = true
        }
        if !Task.isCancelled && workspaceID == origin {
            issue = nil
            do { try await Diagnostics.span(.lifecycle, "device.operation", action) } catch { issue = error.localizedDescription }
        }
        if !waitingOperations.isEmpty {
            waitingOperations.removeFirst().resume()
            return
        }
        busy = false
        if pendingRefresh {
            pendingRefresh = false
            await refresh()
        }
    }

    func refresh() async {
        guard profile?.account != nil else { return }
        guard !busy else { pendingRefresh = true; return }
        await perform { try await synchronize() }
    }

    private func synchronize() async throws {
        guard let current = profile else { throw ClientError.missingAccount }
        let api = try service()
        try await Diagnostics.span(.mailbox, "sync") {
            try await MailboxSync(service: api, clock: burnClock, readAttachment: { [vault] tag in
                try vault?.attachmentCiphertext(tag: tag)
            }).run(from: current, persist: save)
        }
        try await replenish(using: api)
        if let token = apnsToken, token != boundToken {
            try await api.bind(token: token)
            boundToken = token
        }
    }

    private func replenish(using api: Service) async throws {
        guard var state = profile else { throw ClientError.missingAccount }
        if state.crypto.pendingPrekeys.isEmpty {
            guard try await api.remainingPrekeys() < 4 else { return }
        }
        let keys = try state.crypto.preparePrekeys()
        try save(state)
        try await api.upload(prekeys: keys)
        state.crypto.didUploadPrekeys()
        try save(state)
        Diagnostics.event(.protocolState, "prekeys.replenished", .ok, count: keys.count)
    }

    func requestCode(server: String, email: String) async throws -> UUID {
        try await Diagnostics.span(.account, "registration.challenge") {
            try await makeService(server, nil).challenge(email: email)
        }
    }

    func issueInvite() async throws -> String {
        try await Diagnostics.span(.account, "invite.issue") { try await service().invite() }
    }

    func register(server: String, email: String, invite: String, challenge: UUID?, code: String, nickname: String) async throws {
        guard var next = profile, next.account == nil else { throw ClientError.unavailableStorage }
        let destination = try ServerAddress.parse(server)
        if let bound = next.server, try ServerAddress.parse(bound.absoluteString) != destination { throw ClientError.invalidServer }
        let api = try makeService(destination.absoluteString, nil)
        next.account = try await api.register(email: email, invite: invite, challenge: challenge, code: code,
                                              bundle: next.crypto.publicBundle(), nickname: nickname)
        next.server = api.base
        try save(next)
        if !knownServers.contains(destination) { knownServers.append(destination) }
        Diagnostics.event(.account, "device.registered", .ok)
        pendingRefresh = true
    }

    func updateNickname(_ input: String) async throws {
        guard let name = Nickname.normalize(input) else { throw Nickname.invalid }
        try await service().setNickname(name)
        guard var next = profile, next.account != nil else { throw ClientError.missingAccount }
        next.account?.nickname = name
        try save(next)
    }

    func reloadOwnNickname() async throws {
        let me = try await service().myAccount()
        guard var next = profile, next.account?.accountId == me.id else { throw ClientError.invalidEnvelope }
        if next.account?.nickname != me.nickname || next.account?.avatarVersion != me.avatarVersion {
            next.account?.nickname = me.nickname
            next.account?.avatarVersion = me.avatarVersion
            try save(next)
        }
    }

    func visibleAvatarVersion(for id: UUID) -> String? {
        if let own = profile?.account, own.accountId == id { return own.avatarVersion }
        return profile?.contacts.first { $0.id == id && !$0.blocked }?.avatarVersion
    }

    func avatar(for id: UUID, version: String) async throws -> Data? {
        guard visibleAvatarVersion(for: id) == version, Avatar.isVersion(version) else { return nil }
        if let bytes = vault?.cachedAvatar(for: id, version: version) { return bytes }
        let origin = workspaceID
        let bytes = try await service().avatar(for: id, version: version)
        guard workspaceID == origin, visibleAvatarVersion(for: id) == version else { return nil }
        vault?.cacheAvatar(bytes, for: id)
        return bytes
    }

    func updateAvatar(_ bytes: Data?) async throws {
        guard let owner = profile?.account?.accountId else { throw ClientError.missingAccount }
        try await service().setAvatar(bytes)
        guard var next = profile, next.account?.accountId == owner else { throw ClientError.missingAccount }
        next.account?.avatarVersion = bytes.map { Avatar.version(of: $0) }
        try save(next)
        vault?.cacheAvatar(bytes, for: owner)
        Diagnostics.event(.account, bytes == nil ? "avatar.removed" : "avatar.updated", .ok)
    }

    func answerRequest(from id: UUID, accept: Bool) async throws {
        try await service().respond(to: id, accept: accept)
        if accept { pendingRefresh = true }
    }

    func send(_ text: String, to peer: Contact, burnDuration: BurnDuration? = nil) async throws {
        guard var next = profile else { throw ClientError.missingAccount }
        let access = next.access(forSending: peer)
        guard access == .available else {
            Diagnostics.event(.mailbox, "outbox.restricted", .skip, reason: access.diagnosticReason)
            throw access
        }
        let bundle = next.crypto.hasSession(with: peer.id) ? nil : try await service().bundle(for: peer)
        _ = try next.queue(text, for: peer, bundle: bundle, now: milliseconds(), burnDuration: burnDuration)
        try save(next)
        Diagnostics.event(.mailbox, "outbox.committed", .ok, count: next.outbox.count)
        pendingRefresh = true
    }

    func recall(_ message: ChatMessage, for peer: Contact) async throws {
        guard var next = profile else { throw ClientError.missingAccount }
        try await Diagnostics.span(.mailbox, "recall.request") {
            try next.recall(message, for: peer, now: milliseconds())
            try save(next)
        }
        pendingRefresh = true
    }

    func setPreview(_ enabled: Bool) async {
        await perform {
            guard var next = profile else { throw ClientError.unavailableStorage }
            next.settings.showBody = enabled
            try save(next)
        }
    }

    func tokenChanged(_ data: Data) async {
        guard !isDemo else { return }
        apnsToken = data
        await refresh()
    }

    func listen() async {
        guard !isDemo else { return }
        let origin = workspaceID
        while !Task.isCancelled, origin == workspaceID, let api = try? service() {
            await refresh()
            guard !Task.isCancelled, origin == workspaceID else { return }
            do {
                try await Diagnostics.span(.network, "socket.listen") {
                    try await api.listen(onGroupsChanged: {
                        guard !Task.isCancelled, self.workspaceID == origin else { return }
                        await self.refreshGroupDirectory()
                    }) {
                        guard !Task.isCancelled, self.workspaceID == origin else { return }
                        await self.refresh()
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                Diagnostics.failure(.network, "socket.reconnect", error, phase: .retry)
            }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    var burnCleanupDeadlineMs: Int64? {
        [profile?.nextBurnDeadlineMs, inactiveBurnDeadlineMs].compactMap { $0 }.min()
    }

    private func checkInactiveDeadlines() {
        guard let rootVault else { return }
        do {
            inactiveBurnDeadlineMs = try rootVault.purgeInactiveBurnMessages(now: burnClock())
        } catch {
            Diagnostics.failure(.storage, "burn.inactiveCatalog", error, phase: .retry)
            inactiveBurnDeadlineMs = burnClock() + 60_000
        }
    }

    func purgeExpiredMessages(checkAllServices: Bool = false) {
        let now = burnClock()
        if var state = profile, state.purgeBurnMessages(now: now) {
            do { try save(state) }
            catch { issue = error.localizedDescription }
        }
        if checkAllServices || inactiveBurnDeadlineMs.map({ $0 <= now }) == true {
            checkInactiveDeadlines()
        }
    }
}

final class PushDelegate: NSObject, UIApplicationDelegate, ObservableObject {
    @Published var token: Data?
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Diagnostics.event(.push, "apns.registration", .ok)
        token = deviceToken
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Diagnostics.failure(.push, "apns.registration", error)
    }
}
