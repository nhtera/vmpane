import Foundation
import OSLog
import Security
import VMPaneRemote

/// The paired Macs and their keys, in this iPhone's keychain: never in a backup or on another device.
enum MacKeychain {
    private static var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "app.vmpane.phone.macs", kSecAttrAccount: "macs",
        ]
    }

    static func load() -> [PairedMac] {
        var query = query
        query[kSecReturnData] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return [] }
        return (try? JSONDecoder().decode([PairedMac].self, from: data)) ?? []
    }

    static func save(_ macs: [PairedMac]) {
        guard let data = try? JSONEncoder().encode(macs) else { return }
        let values: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        if status != errSecSuccess {
            Logger(subsystem: "app.vmpane.phone", category: "keychain").error("cannot save the paired Macs: \(status, privacy: .public)")
        }
    }
}
