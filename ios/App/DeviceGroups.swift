// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

extension DeviceModel {
    /// Called from a serialized user operation. Commit the confirmed group before fetching prekeys.
    func createGroup(_ draft: GroupDraft) async throws -> UUID {
        guard var state = profile, let owner = state.account?.accountId,
              let members = draft.members(in: state), let title = draft.name else { throw GroupActionError.invalidSelection }
        let api = try service()
        let group: GroupDescriptor
        do {
            group = try await api.createGroup(id: draft.id, title: title, members: members)
        } catch let error as Service.Failure where error.status == 404 {
            throw GroupActionError.directoryUnavailable
        }
        guard group.id == draft.id, group.title == title, group.ownerId == owner,
              group.members.count == members.count, Set(group.members) == Set(members) else { throw ClientError.invalidEnvelope }
        try state.installGroup(group)
        try save(state)
        Diagnostics.event(.mailbox, "group.created", .ok, count: members.count)
        return group.id
    }

    func refreshGroupDirectory() async {
        guard profile?.account != nil else { return }
        await perform {
            guard var state = profile else { return }
            do {
                let directory = try await service().groups()
                let previous = state.groups
                try state.mergeGroups(directory)
                if state.groups != previous { try save(state) }
                Diagnostics.event(.mailbox, "group.directory", .ok, count: directory.count)
            } catch let error as Service.Failure where error.status == 404 {
                Diagnostics.failure(.mailbox, "group.directory", error, phase: .skip)
            }
        }
    }

    func loadGroupMembers(_ id: UUID) async throws {
        guard var state = profile else { throw ClientError.missingAccount }
        let peers = try await service().groupContacts(id)
        try state.setGroupContacts(peers, for: id)
        try save(state)
    }

    func sendGroup(_ text: String, id: UUID, burnDuration: BurnDuration? = nil) async throws {
        guard var state = profile, let group = state.groups?.first(where: { $0.id == id }) else { throw GroupActionError.missing }
        let api = try service()
        if group.contacts == nil {
            try state.setGroupContacts(try await api.groupContacts(id), for: id)
        }
        let recipients = try state.groupRecipients(id)
        var bundles: [UUID: PublicBundle] = [:]
        for peer in recipients where !state.crypto.hasSession(with: peer.id) {
            bundles[peer.id] = try await api.bundle(for: peer, groupID: id)
        }
        try state.queueGroup(text, groupID: id, bundles: bundles, now: milliseconds(), burnDuration: burnDuration)
        try save(state)
        Diagnostics.event(.mailbox, "group.outbox.committed", .ok, count: recipients.count)
        // perform() will run a fresh mailbox pass after releasing the write lock.
        await refresh()
    }
}
