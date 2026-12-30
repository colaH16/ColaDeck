import Foundation
import Security

internal enum HASecretsError: Error, Equatable, Sendable, LocalizedError {
    case invalidAddress, invalidToken, notFound, corruptItem, encodingFailed
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Enter an https:// address, or an explicitly allowed http:// private IPv4 address, with only a host and optional port."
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

    /// True when the connection is unencrypted (ws://) to a private IPv4 address.
    var isLocalHTTP: Bool { endpoint.scheme == Transport.localHTTP.socketScheme }

    private enum CodingKeys: String, CodingKey { case id, endpoint, token, allowLocalHTTP }

    private enum Transport {
        case secure, localHTTP

        var addressScheme: String { self == .secure ? "https" : "http" }
        var socketScheme: String { self == .secure ? "wss" : "ws" }
    }

    private static let socketPath = "/api/websocket"
    private static let addressPaths: Set<String> = ["", "/"]

    /// `allowLocalHTTP` permits http:// for RFC 1918 IPv4 literals; https:// is always accepted.
    init(id: UUID = UUID(), address: String, token: String, allowLocalHTTP: Bool = false) throws {
        let transport: Transport = address.lowercased().hasPrefix("http://") ? .localHTTP : .secure
        guard transport == .secure || allowLocalHTTP else { throw HASecretsError.invalidAddress }
        self.id = id
        self.endpoint = try Self.makeEndpoint(
            address, scheme: transport.addressScheme, paths: Self.addressPaths, transport: transport)
        self.token = try Self.cleanToken(token)
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        let stored = try values.decode(URL.self, forKey: .endpoint).absoluteString
        // The opt-in selects exactly one scheme: true requires ws, false or missing requires wss.
        let optedIn = try values.decodeIfPresent(Bool.self, forKey: .allowLocalHTTP) ?? false
        let transport: Transport = optedIn ? .localHTTP : .secure
        endpoint = try Self.makeEndpoint(
            stored, scheme: transport.socketScheme, paths: [Self.socketPath], transport: transport)
        guard endpoint.absoluteString == stored else { throw HASecretsError.invalidAddress }
        token = try Self.cleanToken(values.decode(String.self, forKey: .token))
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(endpoint, forKey: .endpoint)
        try values.encode(token, forKey: .token)
        // Omitted for wss so the stored format stays identical to earlier versions.
        if isLocalHTTP { try values.encode(true, forKey: .allowLocalHTTP) }
    }

    /// Whether `address` is an http:// address that `allowLocalHTTP: true` would accept.
    static func canAllowLocalHTTP(_ address: String) -> Bool {
        let transport = Transport.localHTTP
        return (try? makeEndpoint(
            address, scheme: transport.addressScheme, paths: addressPaths, transport: transport)) != nil
    }

    /// The web page where the user creates a token, on the same scheme, host and port that `init` would accept.
    /// Built from the address alone, so it never carries a token.
    static func profileSecurityURL(address: String, allowLocalHTTP: Bool) -> URL? {
        let transport: Transport = address.lowercased().hasPrefix("http://") ? .localHTTP : .secure
        guard transport == .secure || allowLocalHTTP,
              let endpoint = try? makeEndpoint(
                address, scheme: transport.addressScheme, paths: addressPaths, transport: transport)
        else { return nil }
        guard var page = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        page.scheme = transport.addressScheme
        page.path = "/profile/security"
        return page.url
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

    private static func makeEndpoint(
        _ raw: String, scheme: String, paths: Set<String>, transport: Transport
    ) throws -> URL {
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
        guard transport == .secure || isPrivateIPv4(host) else { throw HASecretsError.invalidAddress }

        var port = ""
        if !tail.isEmpty {
            let digits = tail.dropFirst()
            guard tail.first == ":", digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let number = UInt16(digits), number > 0 else { throw HASecretsError.invalidAddress }
            port = ":\(number)"
        }
        guard let url = URL(string: "\(transport.socketScheme)://\(host)\(port)\(socketPath)"),
              url.host != nil else {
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
        return canonicalIPv4(host) != nil
    }

    /// Parses exactly four decimal octets, rejecting signs, leading zeros and short forms.
    private static func canonicalIPv4(_ host: Substring) -> [UInt8]? {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 4 else { return nil }
        let octets = labels.compactMap { label -> UInt8? in
            guard let value = UInt8(label), String(value) == String(label) else { return nil }
            return value
        }
        return octets.count == 4 ? octets : nil
    }

    /// RFC 1918 only: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16.
    private static func isPrivateIPv4(_ host: Substring) -> Bool {
        guard let octets = canonicalIPv4(host) else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (172, 16...31), (192, 168): return true
        default: return false
        }
    }
}

internal protocol HACredentialStore: Sendable {
    func read() async throws -> HACredentials
    func save(_ credentials: HACredentials) async throws
    func remove() async throws
}

internal actor HAVault: HACredentialStore {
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
