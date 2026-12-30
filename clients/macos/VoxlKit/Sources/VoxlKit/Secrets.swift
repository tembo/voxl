import Foundation
import Security

/// Where machine passwords are kept.
public protocol SecretStore: Sendable {
    /// Nil if there's none. Throws if it can't be read, which says nothing about whether there is.
    func password(for id: UUID) throws -> String?
    /// Saves the password, or removes it when it's empty.
    func setPassword(_ password: String, for id: UUID) throws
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
        return "The Keychain didn’t \(action.rawValue) the password. \(reason)"
    }
}

/// Machine passwords in the login Keychain, one item per machine.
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

    public func password(for id: UUID) throws -> String? {
        var q = query(id)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        let status = calls.copy(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(.read, status) }
        guard let data = out as? Data, let password = String(data: data, encoding: .utf8) else {
            throw KeychainError(.read, errSecDecode)
        }
        return password
    }

    public func setPassword(_ password: String, for id: UUID) throws {
        guard !password.isEmpty else {
            let status = calls.delete(query(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(.delete, status) }
            return
        }
        var status = calls.update(query(id) as CFDictionary, [kSecValueData: Data(password.utf8)] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(id)
            q[kSecValueData] = Data(password.utf8)
            q[kSecAttrLabel] = "voxl Desktop"
            status = calls.add(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(.save, status) }
    }
}
