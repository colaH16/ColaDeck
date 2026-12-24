import Foundation
import Security

struct OBSLogin: Codable, Sendable {
    let port: UInt16
    let password: String
}

// Keep the password out of logs, dumps, and string interpolation.
extension OBSLogin: CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "OBSLogin(port: \(port), password: <redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["port": port, "password": "<redacted>"], displayStyle: .struct)
    }
}

protocol OBSCredentialStore: Sendable {
    func read() async throws -> OBSLogin
    func save(_ login: OBSLogin) async throws
    func remove() async throws
}

enum OBSVaultError: LocalizedError, Sendable {
    case notFound
    case denied
    case invalidData
    case unavailable

    var errorDescription: String? {
        switch self {
        case .notFound: "저장된 OBS 로그인이 없습니다."
        case .denied: "키체인 접근이 허용되지 않았습니다."
        case .invalidData: "OBS 로그인 정보가 올바르지 않습니다."
        case .unavailable: "키체인을 사용할 수 없습니다."
        }
    }
}

/// Stores a single OBS login in the file-based login keychain, which needs no entitlements.
actor OBSVault: OBSCredentialStore {
    private static let service = "com.github.colaH16.ColaDeck.obs"
    private static let account = "local"

    // Security calls can block on a system prompt, so keep them off the cooperative thread pool.
    private let queue = DispatchSerialQueue(label: "com.github.colaH16.ColaDeck.obs.vault")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init() {}

    func read() throws -> OBSLogin {
        var query = baseQuery()
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        guard let data = result as? Data,
              let login = try? JSONDecoder().decode(OBSLogin.self, from: data),
              isValid(login) else { throw OBSVaultError.invalidData }
        return login
    }

    func save(_ login: OBSLogin) throws {
        guard isValid(login), let data = try? JSONEncoder().encode(login) else {
            throw OBSVaultError.invalidData
        }
        let status = update(data)
        guard status == errSecItemNotFound else { return try check(status) }

        var item = baseQuery()
        item[kSecAttrLabel] = "ColaDeck OBS"
        item[kSecValueData] = data
        let added = SecItemAdd(item as CFDictionary, nil)
        // Another process may have created the item between the update and the add.
        try check(added == errSecDuplicateItem ? update(data) : added)
    }

    func remove() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func baseQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: Self.account,
            kSecUseDataProtectionKeychain: false
        ]
    }

    private func update(_ data: Data) -> OSStatus {
        let changes: [CFString: Any] = [kSecValueData: data]
        return SecItemUpdate(baseQuery() as CFDictionary, changes as CFDictionary)
    }

    private func isValid(_ login: OBSLogin) -> Bool {
        login.port > 0 && !login.password.isEmpty
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw OBSVaultError.notFound
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed: throw OBSVaultError.denied
        default: throw OBSVaultError.unavailable
        }
    }
}
