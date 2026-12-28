import Foundation
import Security

struct KeychainFailure: LocalizedError {
    let operation: String
    let status: OSStatus

    var errorDescription: String? {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown error"
        return "Could not \(operation) the password in the macOS Keychain (\(status)): \(detail)"
    }
}

class KeychainHelper {
    static let shared = KeychainHelper()
    private let service = "com.smbmounter.passwords"
    
    func savePassword(_ password: String, for shareID: UUID) throws {
        let account = shareID.uuidString
        let data = Data(password.utf8)
        
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        
        let attributes: [String: Any] = [kSecValueData as String: data]
        
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        
        if status == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainFailure(operation: "save", status: addStatus) }
        } else if status != errSecSuccess {
            throw KeychainFailure(operation: "save", status: status)
        }
        var verification = query
        verification[kSecReturnData as String] = true
        verification[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let verificationStatus = SecItemCopyMatching(verification as CFDictionary, &result)
        guard verificationStatus == errSecSuccess, result as? Data == data else {
            throw KeychainFailure(operation: "verify", status: verificationStatus == errSecSuccess ? errSecDecode : verificationStatus)
        }
    }
    
    func getPassword(for shareID: UUID) -> String? {
        try? readPassword(for: shareID, migrate: true)
    }

    func readPassword(for shareID: UUID, migrate: Bool = false) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: shareID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        if status == errSecItemNotFound {
            var legacyQuery = query
            legacyQuery[kSecUseDataProtectionKeychain as String] = false
            var legacyResult: AnyObject?
            let legacyStatus = SecItemCopyMatching(legacyQuery as CFDictionary, &legacyResult)
            if legacyStatus == errSecItemNotFound { return nil }
            guard legacyStatus == errSecSuccess else { throw KeychainFailure(operation: "read", status: legacyStatus) }
            guard let data = legacyResult as? Data, let password = String(data: data, encoding: .utf8) else {
                throw KeychainFailure(operation: "read", status: errSecDecode)
            }
            if migrate, (try? savePassword(password, for: shareID)) != nil {
                var verificationQuery = query
                verificationQuery[kSecReturnData as String] = true
                var verified: AnyObject?
                if SecItemCopyMatching(verificationQuery as CFDictionary, &verified) == errSecSuccess,
                   verified as? Data == data {
                    legacyQuery.removeValue(forKey: kSecReturnData as String)
                    legacyQuery.removeValue(forKey: kSecMatchLimit as String)
                    SecItemDelete(legacyQuery as CFDictionary)
                }
            }
            return password
        }
        guard status == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else {
            throw KeychainFailure(operation: "read", status: status == errSecSuccess ? errSecDecode : status)
        }
        return password
    }
    
    func deletePassword(for shareID: UUID) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: shareID.uuidString,
            kSecUseDataProtectionKeychain as String: true
        ]
        for protected in [false, true] {
            query[kSecUseDataProtectionKeychain as String] = protected
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainFailure(operation: "delete", status: status)
            }
        }
    }
}
