import CryptoKit
import Foundation
import Security

enum DiscordAuthError: Error {
    case rejected
    case transport
    case storage
}

struct DiscordGrant: Codable, Sendable {
    let appID: String
    let access: String
    let refresh: String?
    let expires: Date

    fileprivate var isValid: Bool {
        DiscordCheck.appID(appID) && DiscordCheck.token(access)
            && (refresh.map(DiscordCheck.token) ?? true)
            && expires.timeIntervalSinceReferenceDate.isFinite
    }
}

extension DiscordGrant: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "DiscordGrant(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["grant": "redacted"]) }
}

struct DiscordPKCE: Sendable {
    let verifier: String
    let challenge: String

    init() throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DiscordAuthError.storage
        }
        verifier = Self.base64URL(Data(bytes))
        challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private enum DiscordCheck {
    static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func appID(_ value: String) -> Bool {
        (16...20).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func token(_ value: String) -> Bool {
        (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func verifier(_ value: String) -> Bool {
        (43...128).contains(value.utf8.count)
            && value.unicodeScalars.allSatisfy { unreserved.contains($0) }
    }
}

private final class DiscordNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

enum DiscordAuth {
    private struct Reply: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let refresh_token: String?
    }

    static func exchange(appID: String, code: String, verifier: String) async throws -> DiscordGrant {
        guard DiscordCheck.appID(appID), DiscordCheck.token(code), DiscordCheck.verifier(verifier) else {
            throw DiscordAuthError.rejected
        }
        let data = try await post([
            ("client_id", appID), ("grant_type", "authorization_code"), ("code", code),
            ("code_verifier", verifier), ("redirect_uri", "http://localhost"),
        ])
        return try parse(data, appID: appID, previousRefresh: nil)
    }

    static func renew(_ old: DiscordGrant) async throws -> DiscordGrant {
        guard old.isValid, let refresh = old.refresh else { throw DiscordAuthError.rejected }
        let data = try await post([
            ("client_id", old.appID), ("grant_type", "refresh_token"), ("refresh_token", refresh),
        ])
        return try parse(data, appID: old.appID, previousRefresh: refresh)
    }

    static func parse(_ data: Data, appID: String, previousRefresh: String?) throws -> DiscordGrant {
        guard data.count <= 65_536,
              let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.token_type.lowercased() == "bearer",
              (1...31_536_000).contains(reply.expires_in) else { throw DiscordAuthError.rejected }
        let grant = DiscordGrant(
            appID: appID, access: reply.access_token,
            refresh: reply.refresh_token ?? previousRefresh,
            expires: Date().addingTimeInterval(TimeInterval(reply.expires_in)))
        guard grant.isValid else { throw DiscordAuthError.rejected }
        return grant
    }

    private static func post(_ fields: [(String, String)]) async throws -> Data {
        guard let url = URL(string: "https://discord.com/api/oauth2/token") else {
            throw DiscordAuthError.transport
        }
        let pairs = try fields.map { name, value in
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: DiscordCheck.unreserved)
            else { throw DiscordAuthError.rejected }
            return "\(name)=\(encoded)"
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(pairs.joined(separator: "&").utf8)

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: DiscordNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { throw DiscordAuthError.transport }
        switch http.statusCode {
        case 200: return data
        case 408, 425, 429: throw DiscordAuthError.transport
        case 400..<500: throw DiscordAuthError.rejected
        default: throw DiscordAuthError.transport
        }
    }
}

enum DiscordVault {
    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "ColaDeck.discord.v1",
         kSecAttrAccount: "oauth"]
    }

    static func load() throws -> DiscordGrant {
        var lookup = query
        lookup[kSecReturnData] = true
        lookup[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let grant = try? JSONDecoder().decode(DiscordGrant.self, from: data),
              grant.isValid else { throw DiscordAuthError.storage }
        return grant
    }

    static func save(_ grant: DiscordGrant) throws {
        guard grant.isValid, let data = try? JSONEncoder().encode(grant) else {
            throw DiscordAuthError.storage
        }
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw DiscordAuthError.storage }
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DiscordAuthError.storage
        }
    }
}
