// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

extension BurnDuration {
    var label: String {
        switch self {
        case .thirtySeconds: return "30 秒"
        case .fiveMinutes: return "5 分钟"
        case .oneHour: return "1 小时"
        case .oneDay: return "1 天"
        }
    }
}

private extension ChatDestination {
    var settingsKey: String {
        switch self {
        case .direct(let id): return "direct/" + id.wire
        case .group(let id): return "group/" + id.wire
        }
    }
}

extension DeviceModel {
    func burnDefault(for chat: ChatDestination) -> BurnDuration? {
        profile?.settings.burnDefaults?[chat.settingsKey]
    }

    func setBurnDefault(_ duration: BurnDuration?, for chat: ChatDestination) async {
        await perform {
            guard var state = profile, state.account != nil else { throw ClientError.missingAccount }
            guard duration != burnDefault(for: chat) else { return }
            var defaults = state.settings.burnDefaults ?? [:]
            defaults[chat.settingsKey] = duration
            state.settings.burnDefaults = defaults.isEmpty ? nil : defaults
            try save(state)
            Diagnostics.event(.account, "burn.preference", .ok)
        }
    }

    func openBurnMessage(id: UUID, sender: UUID, group: UUID?) async {
        await perform {
            guard var state = profile else { throw ClientError.missingAccount }
            if state.openBurnMessage(id: id, sender: sender, group: group, now: burnClock()) {
                try save(state)
                Diagnostics.event(.mailbox, "burn.open", .ok)
            }
        }
    }

    func waitForBurnDeadline(_ deadline: Int64) async {
        while !Task.isCancelled, deadline == burnCleanupDeadlineMs {
            let delay = deadline - burnClock()
            if delay <= 0 {
                purgeExpiredMessages()
                guard burnCleanupDeadlineMs == deadline else { return }
            }
            // If the vault is temporarily unavailable, retry without spinning on the overdue date.
            do { try await Task.sleep(for: .milliseconds(delay > 0 ? delay : 5_000)) }
            catch { return }
        }
    }
}
