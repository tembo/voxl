import Foundation
import Security

/// Where each machine's password or device key is kept. It has one or the other.
public protocol SecretStore: Sendable {
    /// Nil if there's none. Throws if it can't be read, which says nothing about whether there is.
    func credential(for id: UUID) throws -> Credential?
    /// Replaces what was there. An empty password removes it.
    func setCredential(_ credential: Credential, for id: UUID) throws
}

public struct KeychainError: LocalizedError, Equatable {
    public enum Action: String, Sendable { case read, save, delete }
    public let action: Action
    public let status: OSStatus

    public init(_ action: Action, _ status: OSStatus) {
        self.action = action
        self.status = status
    }

    public var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)."
        return "The Keychain didn’t \(action.rawValue) this machine’s password or key. \(reason)"
    }
}

/// Passwords and device keys in the login Keychain, one item per machine.
public struct Keychain: SecretStore {
    /// The Keychain functions this uses, so that tests don't touch the real one.
    struct Calls: Sendable {
        var copy: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
        var add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
        var delete: @Sendable (CFDictionary) -> OSStatus = SecItemDelete
    }

    private static let service = "io.tembo.voxl"
    private let calls: Calls

    public init() { calls = Calls() }
    init(calls: Calls) { self.calls = calls }

    private func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: id.uuidString]
    }

    /// Starts an item with a device key. No password can start like this: a header, which is
    /// how they're sent, can't have a zero byte. One item holds the key and its certificate, so
    /// neither can be there without the other.
    private static let keyMark = "\0voxl-device-key\0"

    private static func encode(_ credential: Credential) throws -> String {
        switch credential {
        case .password(let password):
            guard !password.contains("\0") else { throw KeychainError(.save, errSecParam) }
            return password
        case .deviceKey(let key):
            return keyMark + key.certificate + "\0" + key.secret
        }
    }

    private static func decode(_ text: String) -> Credential? {
        guard text.hasPrefix("\0") else { return .password(text) }
        guard text.hasPrefix(keyMark) else { return nil }
        let parts = text.dropFirst(keyMark.count).split(separator: "\0", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return DeviceKey(String(parts[1]), certificate: String(parts[0])).map(Credential.deviceKey)
    }

    public func credential(for id: UUID) throws -> Credential? {
        var q = query(id)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        let status = calls.copy(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(.read, status) }
        guard let data = out as? Data, let credential = String(data: data, encoding: .utf8).flatMap(Self.decode) else {
            throw KeychainError(.read, errSecDecode)
        }
        return credential
    }

    public func setCredential(_ credential: Credential, for id: UUID) throws {
        let text = try Self.encode(credential)
        guard !text.isEmpty else {
            let status = calls.delete(query(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(.delete, status) }
            return
        }
        var status = calls.update(query(id) as CFDictionary, [kSecValueData: Data(text.utf8)] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(id)
            q[kSecValueData] = Data(text.utf8)
            q[kSecAttrLabel] = "voxl"
            status = calls.add(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(.save, status) }
    }
}
