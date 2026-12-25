import Foundation
import Security
import MatrixCrypto

/// This device's key, which paired Macs know it by. It stays in this device's keychain: it is not
/// in backups and does not move to a new device, which pairs for itself.
enum Identity {
    struct Unreadable: Error { let status: OSStatus }
    private static let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "online.able.matrix.identity", kSecAttrAccount: "device"]

    /// The key, made the first time. One that is there but cannot be read is an error, never a
    /// reason to become another device: that would quietly unpair this one from every Mac.
    static func load() throws -> DeviceIdentity {
        var q = query; q[kSecReturnData] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecSuccess {
            guard let data = out as? Data, let id = DeviceIdentity(fileRepresentation: data) else { throw Unreadable(status: errSecDecode) }
            return id
        }
        guard status == errSecItemNotFound else { throw Unreadable(status: status) }
        let id = DeviceIdentity.generate()
        var new = query
        new[kSecValueData] = id.fileRepresentation
        new[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(new as CFDictionary, nil)
        guard added == errSecSuccess else { throw Unreadable(status: added) }
        return id
    }
}
