import Foundation
import Security

/// The Anthropic Console API key used for opt-in credit overflow. It lives only in the Keychain.
public enum ConsoleKeychain {
    private static var query: [CFString: Any] { [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "dev.tarmac.console-api-key",
        kSecAttrAccount: "anthropic"
    ] }

    public static func apiKey() -> String? {
        var result: CFTypeRef?
        let lookup = query.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, !data.isEmpty
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Stores the key, or removes it when `key` is empty.
    public static func setApiKey(_ key: String) throws {
        let status: OSStatus
        if key.isEmpty {
            status = SecItemDelete(query as CFDictionary)
        } else {
            let value = [kSecValueData: Data(key.utf8)]
            let updated = SecItemUpdate(query as CFDictionary, value as CFDictionary)
            status = updated == errSecItemNotFound
                ? SecItemAdd(query.merging(value) { $1 } as CFDictionary, nil)
                : updated
        }
        guard status == errSecSuccess || (key.isEmpty && status == errSecItemNotFound) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
