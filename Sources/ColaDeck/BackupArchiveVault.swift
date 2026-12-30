import DeckCore
import Foundation
import LocalAuthentication
import Security

protocol BackupVault: Sendable {
    func load() throws -> String
    func store(_ password: String) throws
    func delete() throws
}

/// One non-synchronizing login keychain item, independent of OBS and service logins.
struct BackupKeychain: BackupVault {
    var grid: DeckGrid = .mk2
    var account: String { grid == .mk2 ? "local" : "local.d200" }

    private var query: [CFString: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.github.colaH16.ColaDeck.backup",
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: false,
            kSecUseAuthenticationContext: context
        ]
    }

    func load() throws -> String {
        var request = query
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let string = String(data: data, encoding: .utf8), !string.isEmpty
        else { throw BackupArchiveError.keychain }
        return string
    }

    func store(_ password: String) throws {
        guard !password.isEmpty else { throw BackupArchiveError.password }
        let changes = [kSecValueData: Data(password.utf8)]
        var request = query
        var status = SecItemUpdate(request as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecAttrLabel] = "ColaDeck \(grid.backupName) 백업"
            request[kSecValueData] = Data(password.utf8)
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw BackupArchiveError.keychain }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BackupArchiveError.keychain }
    }
}
