import Foundation
import Security

/// Machine passwords in the login Keychain, one item per machine.
public enum Secrets {
    private static let service = "io.tembo.voxl"

    private static func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString]
    }

    public static func password(for id: UUID) -> String? {
        var q = query(id)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Saves the password, or removes it when it's empty. False if the Keychain refused.
    @discardableResult
    public static func setPassword(_ password: String, for id: UUID) -> Bool {
        guard !password.isEmpty else {
            let status = SecItemDelete(query(id) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let value = [kSecValueData: Data(password.utf8)] as CFDictionary
        var status = SecItemUpdate(query(id) as CFDictionary, value)
        if status == errSecItemNotFound {
            var q = query(id)
            q[kSecValueData] = Data(password.utf8)
            q[kSecAttrLabel] = "voxl Desktop"
            status = SecItemAdd(q as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
}
