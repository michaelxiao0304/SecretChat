// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation
import Security

struct Vault {
    let file: URL
    private let key: SymmetricKey

    init(directory: URL, key: SymmetricKey) throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        self.file = folder.appending(path: "device.sealed")
        self.key = key
    }

    private init(file: URL, key: SymmetricKey) {
        self.file = file
        self.key = key
    }

    static func shared(createKey: Bool) throws -> Vault {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "SecretChatGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw ClientError.unavailableStorage
        }
        let directory = container.appending(path: "Device", directoryHint: .isDirectory)
        let file = directory.appending(path: "device.sealed")
        let mayCreate = createKey && !FileManager.default.fileExists(atPath: file.path)
            && !FileManager.default.fileExists(atPath: directory.appending(path: "servers.sealed").path)
        let key = try deviceKey(group: group, create: mayCreate)
        if createKey { return try Vault(directory: directory, key: key) }
        return Vault(file: file, key: key)
    }

    private static func deviceKey(group: String, create: Bool) throws -> SymmetricKey {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "SecretChat.DeviceVault", kSecAttrAccount as String: "v1",
            kSecAttrAccessGroup as String: group]
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, create else {
            Diagnostics.event(.storage, "keychain.read", .failed, reason: .unavailable, code: Int(status))
            throw ClientError.unavailableStorage
        }
        let key = SymmetricKey(size: .bits256)
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let added = SecItemAdd(item as CFDictionary, nil)
        switch added {
        case errSecSuccess: return key
        case errSecDuplicateItem: return try deviceKey(group: group, create: false)
        default:
            Diagnostics.event(.storage, "keychain.create", .failed, reason: .unavailable, code: Int(added))
            throw ClientError.unavailableStorage
        }
    }

    func load() throws -> Profile? {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
        return try JSONDecoder().decode(Profile.self, from: bytes)
    }

    private func avatarFile(for accountID: UUID) -> URL {
        let digest = HMAC<SHA256>.authenticationCode(for: Data(accountID.wire.utf8), using: key)
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return file.deletingLastPathComponent().appending(path: name + ".avatar")
    }

    func cachedAvatar(for id: UUID, version: String) -> Data? {
        do {
            let data = try Data(contentsOf: avatarFile(for: id))
            let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
            guard Avatar.version(of: bytes) == version else { return nil }
            return bytes
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            Diagnostics.failure(.storage, "avatar.cache.read", error)
            return nil
        }
    }

    func cacheAvatar(_ bytes: Data?, for id: UUID) {
        let url = avatarFile(for: id)
        do {
            if let bytes {
                guard let sealed = try AES.GCM.seal(bytes, using: key).combined else { throw ClientError.unavailableStorage }
                try sealed.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            Diagnostics.failure(.storage, "avatar.cache.write", error)
        }
    }

    func save(_ profile: Profile) throws {
        do {
            try write(profile)
            pruneAttachments(in: profile)
        } catch {
            Diagnostics.failure(.storage, "vault.commit", error)
            throw error
        }
    }

    private func write(_ profile: Profile) throws {
        let sealed = try AES.GCM.seal(JSONEncoder().encode(profile), using: key)
        guard let data = sealed.combined else { throw ClientError.unavailableStorage }
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension Vault {
    private struct Catalog: Codable {
        var active: URL
        var servers: [URL]
        var legacy: URL?
    }

    struct Selection {
        let vault: Vault
        let profile: Profile?
        let servers: [URL]
    }

    private var catalogFile: URL { file.deletingLastPathComponent().appending(path: "servers.sealed") }

    private func catalog() throws -> Catalog? {
        let data: Data
        do { data = try Data(contentsOf: catalogFile) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
        let value = try JSONDecoder().decode(Catalog.self, from: bytes)
        guard value.servers.contains(value.active) else { throw ClientError.unavailableStorage }
        return value
    }

    private func workspace(_ url: URL, legacy: URL?, create: Bool = false) throws -> Vault {
        if legacy == url { return self }
        let digest = HMAC<SHA256>.authenticationCode(for: Data(url.absoluteString.utf8), using: key)
        let name = digest.map { String(format: "%02x", $0) }.joined()
        let directory = file.deletingLastPathComponent().appending(path: "services", directoryHint: .isDirectory)
            .appending(path: name, directoryHint: .isDirectory)
        if create { return try Vault(directory: directory, key: key) }
        return Vault(file: directory.appending(path: "device.sealed"), key: key)
    }

    private func checkedProfile(in vault: Vault, for server: URL) throws -> Profile {
        guard let profile = try vault.load(), let address = profile.server,
              try ServerAddress.parse(address.absoluteString) == server else { throw ClientError.unavailableStorage }
        return profile
    }

    func selection() throws -> Selection {
        if let catalog = try catalog() {
            let chosen = try workspace(catalog.active, legacy: catalog.legacy)
            return try Selection(vault: chosen, profile: checkedProfile(in: chosen, for: catalog.active), servers: catalog.servers)
        }
        let original = try load()
        let known = try original?.server.map { try ServerAddress.parse($0.absoluteString) }
        return Selection(vault: self, profile: original, servers: known.map { [$0] } ?? [])
    }

    func select(_ server: URL, now: Int64 = milliseconds()) throws -> Selection {
        let current = try selection()
        var index: Catalog
        if let saved = try catalog() { index = saved }
        else { index = Catalog(active: server, servers: current.servers, legacy: current.servers.first) }
        let isNew = !index.servers.contains(server)
        let chosen = try workspace(server, legacy: index.legacy, create: isNew)
        var state: Profile
        if isNew {
            // Publish the new selection only after its independently generated identity is durable.
            var fresh = try Profile()
            fresh.server = server
            try chosen.save(fresh)
            state = fresh
            index.servers.append(server)
        } else {
            state = try checkedProfile(in: chosen, for: server)
            if state.purgeBurnMessages(now: now) { try chosen.save(state) }
        }
        index.active = server
        let sealed = try AES.GCM.seal(JSONEncoder().encode(index), using: key)
        guard let data = sealed.combined else { throw ClientError.unavailableStorage }
        try data.write(to: catalogFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return Selection(vault: chosen, profile: state, servers: index.servers)
    }

    func purgeInactiveBurnMessages(now: Int64) throws -> Int64? {
        guard let index = try catalog() else { return nil }
        var deadlines: [Int64] = []
        for server in index.servers where server != index.active {
            do {
                let vault = try workspace(server, legacy: index.legacy)
                var state = try checkedProfile(in: vault, for: server)
                if state.purgeBurnMessages(now: now) { try vault.save(state) }
                if let next = state.nextBurnDeadlineMs { deadlines.append(next) }
            } catch {
                Diagnostics.failure(.storage, "burn.inactiveProfile", error, phase: .retry)
                deadlines.append(now + 60_000)
            }
        }
        return deadlines.min()
    }

    func notificationProfile(reference: UUID, route: String?) throws -> Profile? {
        let selection = try selection()
        guard let profile = selection.profile, let account = profile.account else { return nil }
        guard let route else { return selection.servers.count <= 1 ? profile : nil }
        return PushRoute.matches(route, reference: reference, token: account.token) ? profile : nil
    }
}

enum PushRoute {
    static func matches(_ route: String, reference: UUID, token: String) -> Bool {
        let hex = Array(route.utf8)
        guard hex.count == 64 else { return false }
        func digit(_ value: UInt8) -> UInt8? {
            switch value {
            case 48...57: return value - 48
            case 97...102: return value - 87
            default: return nil
            }
        }
        var mac = Data()
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let high = digit(hex[index]), let low = digit(hex[index + 1]) else { return false }
            mac.append((high << 4) | low)
        }
        let key = SymmetricKey(data: SHA256.hash(data: Data(token.utf8)))
        let message = Data(("SecretChat push v1\n" + reference.wire).utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: key)
    }
}
