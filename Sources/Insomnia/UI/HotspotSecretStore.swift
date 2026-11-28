import Foundation

/// Where the fallback networks' passwords live, one per SSID. The system
/// layer ships the Keychain implementation (`insomnia-hotspot` in the
/// login keychain, account = SSID); the settings window only ever talks to
/// this protocol. A save may wait on a keychain dialog until the user
/// answers it, so every call is async and the keychain work runs off the
/// main actor.
@MainActor
protocol HotspotSecretStore: AnyObject, Sendable {
    /// The saved password for `ssid`, read without a keychain prompt.
    func peek(_ ssid: String) async throws -> String?
    /// Saves `password` for `ssid`, replacing any saved one.
    func save(_ password: String, for ssid: String) async throws
    /// Removes the saved password for `ssid`, if there is one.
    func delete(_ ssid: String) async throws
}

/// Login-keychain implementation. The keychain calls run on
/// `KeychainQueue`, behind or ahead of the failover's reads.
@MainActor
final class KeychainHotspotSecretStore: HotspotSecretStore {
    private let keychain: any KeychainStoring
    private let queue: KeychainQueue

    init(keychain: any KeychainStoring = KeychainStore(), queue: KeychainQueue = .shared) {
        self.keychain = keychain
        self.queue = queue
    }

    func peek(_ ssid: String) async throws -> String? {
        let keychain = self.keychain
        let account = HotspotSSID.normalized(ssid)
        return try await queue.run { try keychain.get(service: KeychainStore.service, account: account) }
    }

    func save(_ password: String, for ssid: String) async throws {
        let keychain = self.keychain
        let account = HotspotSSID.normalized(ssid)
        try await queue.run { try keychain.set(service: KeychainStore.service, account: account, value: password) }
    }

    func delete(_ ssid: String) async throws {
        let keychain = self.keychain
        let account = HotspotSSID.normalized(ssid)
        try await queue.run { try keychain.delete(service: KeychainStore.service, account: account) }
    }
}

/// Test store that forgets the passwords when the process exits.
@MainActor
final class InMemoryHotspotSecretStore: HotspotSecretStore {
    private var passwords: [String: String] = [:]

    init() {}

    func peek(_ ssid: String) async throws -> String? { passwords[HotspotSSID.normalized(ssid)] }
    func save(_ password: String, for ssid: String) async throws { passwords[HotspotSSID.normalized(ssid)] = password }
    func delete(_ ssid: String) async throws { passwords[HotspotSSID.normalized(ssid)] = nil }
}
