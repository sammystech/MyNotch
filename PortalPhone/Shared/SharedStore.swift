import Foundation
import Security

/// Values the app, the share extension and the Shortcuts actions must agree on
/// (the device id the Mac paired with, the preferred Mac, the landing style).
/// Kept in a shared keychain group so no App Group is needed; if the keychain
/// isn't reachable, falls back to this process's UserDefaults (worst case the
/// extension pairs once on its own).
enum SharedStore {
    private static let group = "CH6CSBA54G.com.samuelmittman.MyNotchPortal.shared"
    private static let service = "MyNotchPortal"

    static func get(_ key: String) -> String? {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
           let d = out as? Data, let s = String(data: d, encoding: .utf8) { return s }
        return UserDefaults.standard.string(forKey: key)
    }

    static func set(_ key: String, _ value: String?) {
        UserDefaults.standard.set(value, forKey: key)
        let q = base(key)
        guard let value else { SecItemDelete(q as CFDictionary); return }
        let data = Data(value.utf8)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private static func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key,
         kSecAttrAccessGroup as String: group]
    }

    /// The id this phone pairs with; created once and shared by every target.
    static var deviceID: String {
        // An id from before the shared store (UserDefaults only) is copied
        // into the keychain so the extension pairs as the same phone.
        if let id = get("deviceID") { set("deviceID", id); return id }
        let id = UUID().uuidString
        set("deviceID", id)
        return id
    }
}
