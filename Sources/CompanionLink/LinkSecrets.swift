import Foundation
import Security

/// Where the link keeps its secrets. The app uses the Keychain; tests use memory.
public protocol LinkSecretStore: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, account: String) throws
    func delete(_ account: String) throws
}

public final class MemorySecretStore: LinkSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items = [String: Data]()
    public init() {}
    public func read(_ account: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return items[account] }
    public func write(_ data: Data, account: String) throws { lock.lock(); items[account] = data; lock.unlock() }
    public func delete(_ account: String) throws { lock.lock(); items[account] = nil; lock.unlock() }
}

/// Generic passwords readable after the first unlock, on this device only: never synced and never in a backup
/// that another device can read.
public struct KeychainSecretStore: LinkSecretStore {
    public let service: String
    public init(service: String) { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func read(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw LinkError("The Keychain could not be read (\(status)).") }
        return data
    }

    public func write(_ data: Data, account: String) throws {
        var item = query(account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw LinkError("The Keychain could not be written (\(status)).") }
    }

    public func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkError("The Keychain item could not be removed (\(status)).") }
    }
}

/// A Mac the phone has paired with: the certificate hash it will accept.
public struct TrustedMac: Codable, Equatable, Sendable, Identifiable {
    public var leafSHA256: String
    public var instance: String
    public var name: String
    public var studio: String
    public var pairedAt: Date
    public var id: String { leafSHA256 }

    public init(leafSHA256: String, instance: String, name: String, studio: String, pairedAt: Date) {
        self.leafSHA256 = leafSHA256
        self.instance = instance
        self.name = name
        self.studio = studio
        self.pairedAt = pairedAt
    }
}

/// The phone's list of trusted Macs, kept as one secret.
public struct TrustedMacs: Sendable {
    private let store: any LinkSecretStore
    private static let account = "trusted-macs"
    public init(store: any LinkSecretStore) { self.store = store }

    public func all() throws -> [TrustedMac] {
        guard let data = try store.read(Self.account) else { return [] }
        return ((try? JSONDecoder().decode([TrustedMac].self, from: data)) ?? []).sorted { $0.pairedAt > $1.pairedAt }
    }

    /// Records the Mac a valid code names. A Mac that shows a new certificate replaces its old entry.
    @discardableResult public func trust(_ code: PairingCode, now: Date = Date()) throws -> TrustedMac {
        try code.validate(now: now)
        let mac = TrustedMac(leafSHA256: code.leafSHA256, instance: code.instance ?? "", name: code.name ?? "Mac",
                             studio: code.studio ?? "", pairedAt: now)
        var list = try all().filter { $0.leafSHA256 != mac.leafSHA256 && ($0.instance.isEmpty || $0.instance != mac.instance) }
        list.append(mac)
        try store.write(try JSONEncoder().encode(list), account: Self.account)
        return mac
    }

    public func isTrusted(_ leafSHA256: String) throws -> Bool { try all().contains { $0.leafSHA256 == leafSHA256 } }

    public func revoke(_ leafSHA256: String) throws {
        let list = try all().filter { $0.leafSHA256 != leafSHA256 }
        if list.isEmpty { try store.delete(Self.account) } else { try store.write(try JSONEncoder().encode(list), account: Self.account) }
    }

    public func revokeAll() throws { try store.delete(Self.account) }
}
