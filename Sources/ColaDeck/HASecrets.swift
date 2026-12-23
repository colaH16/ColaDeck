import Foundation
import Security

internal enum HASecretsError: Error, Equatable, Sendable, LocalizedError {
    case invalidAddress, invalidToken, notFound, corruptItem, encodingFailed
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "Enter an https:// address with only a host and optional port."
        case .invalidToken: return "The access token is empty or contains invalid characters."
        case .notFound: return "No Home Assistant credentials are saved."
        case .corruptItem: return "The saved Home Assistant credentials are invalid."
        case .encodingFailed: return "The credentials could not be encoded."
        case .keychain(let status): return "Keychain operation failed (status \(status))."
        }
    }
}

internal struct HACredentials: Codable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    let id: UUID
    let endpoint: URL
    let token: String

    private enum CodingKeys: String, CodingKey { case id, endpoint, token }
    private static let socketPath = "/api/websocket"

    init(id: UUID = UUID(), address: String, token: String) throws {
        self.id = id
        self.endpoint = try Self.makeEndpoint(address, scheme: "https", paths: ["", "/"])
        self.token = try Self.cleanToken(token)
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        let stored = try values.decode(URL.self, forKey: .endpoint).absoluteString
        endpoint = try Self.makeEndpoint(stored, scheme: "wss", paths: [Self.socketPath])
        guard endpoint.absoluteString == stored else { throw HASecretsError.invalidAddress }
        token = try Self.cleanToken(values.decode(String.self, forKey: .token))
    }

    var description: String { "HACredentials(id: \(id), endpoint: \(endpoint), token: <redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["id": id, "endpoint": endpoint, "token": "<redacted>"])
    }

    private static func cleanToken(_ raw: String) throws -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !token.isEmpty, !token.unicodeScalars.contains(where: forbidden.contains) else {
            throw HASecretsError.invalidToken
        }
        return token
    }

    private static func makeEndpoint(_ raw: String, scheme: String, paths: Set<String>) throws -> URL {
        let banned = Set("\\%?#@".utf8)
        let prefix = scheme + "://"
        let text = raw.lowercased()
        guard raw.utf8.allSatisfy({ (0x21...0x7E).contains($0) && !banned.contains($0) }),
              text.hasPrefix(prefix) else { throw HASecretsError.invalidAddress }
        let rest = text.dropFirst(prefix.count)
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let authority = rest[..<slash]
        guard paths.contains(String(rest[slash...])) else { throw HASecretsError.invalidAddress }

        let host: Substring, tail: Substring
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { throw HASecretsError.invalidAddress }
            host = authority[...close]
            tail = authority[authority.index(after: close)...]
            var parsed = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &parsed) == 1 else {
                throw HASecretsError.invalidAddress
            }
        } else {
            let colon = authority.firstIndex(of: ":") ?? authority.endIndex
            host = authority[..<colon]
            tail = authority[colon...]
            guard isValidHost(host) else { throw HASecretsError.invalidAddress }
        }

        var port = ""
        if !tail.isEmpty {
            let digits = tail.dropFirst()
            guard tail.first == ":", digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let number = UInt16(digits), number > 0 else { throw HASecretsError.invalidAddress }
            port = ":\(number)"
        }
        guard let url = URL(string: "wss://\(host)\(port)\(socketPath)"), url.host != nil else {
            throw HASecretsError.invalidAddress
        }
        return url
    }

    /// Expects lowercase ASCII. Numeric-looking hosts must be canonical dotted-quad IPv4.
    private static func isValidHost(_ host: Substring) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, let last = labels.last, labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
        }) else { return false }
        guard last.hasPrefix("0x") || last.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return true }
        return labels.count == 4 && labels.allSatisfy { label in
            UInt8(label).map { String($0) == String(label) } ?? false
        }
    }
}

internal actor HAVault {
    // Omitting kSecUseDataProtectionKeychain selects the file-based keychain (no entitlements).
    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "com.github.colaH16.ColaDeck.homeassistant",
         kSecAttrAccount: "primary"]
    }

    func read() throws -> HACredentials {
        var request = query
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { throw HASecretsError.notFound }
        guard status == errSecSuccess else { throw HASecretsError.keychain(status) }
        guard let data = result as? Data,
              let credentials = try? JSONDecoder().decode(HACredentials.self, from: data)
        else { throw HASecretsError.corruptItem }
        return credentials
    }

    func save(_ credentials: HACredentials) throws {
        guard let data = try? JSONEncoder().encode(credentials) else { throw HASecretsError.encodingFailed }
        let changes = [kSecValueData: data] as CFDictionary
        // Update in place, never delete first, so a failure preserves the existing item.
        var status = SecItemUpdate(query as CFDictionary, changes)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging([kSecValueData: data]) { $1 } as CFDictionary, nil)
            if status == errSecDuplicateItem { status = SecItemUpdate(query as CFDictionary, changes) }
        }
        guard status == errSecSuccess else { throw HASecretsError.keychain(status) }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HASecretsError.keychain(status)
        }
    }
}
