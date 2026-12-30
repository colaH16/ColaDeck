import Foundation

/// AC-087. What a shared file may say about the sender's Mac. Prefers losing a harmless address to
/// publishing a secret. People still review everything that is left.
enum SharedLayoutPrivacy {
    static let hidden = "비공개"
    /// Stands in for a host name that itself looks like a secret. Never resolves.
    static let blockedAddress = "https://example.invalid/"

    // MARK: - Paths

    /// Replaces any user's home folder with `~`, and the account in the name of a cloud folder. Idempotent.
    static func path(_ path: String, home: String?) -> String {
        withoutAccount(homeless(path, home: home))
    }

    /// The path on the Mac that reads the file.
    static func expanded(_ path: String, home: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return home + path.dropFirst()
    }

    /// For display. Shortens only this Mac's own home folder, so another one is never disguised.
    static func abbreviated(_ path: String, home: String) -> String {
        remainder(of: path, after: home).map { "~" + $0 } ?? path
    }

    private static func remainder(of path: String, after home: String) -> String? {
        guard home.count > 1, path == home || path.hasPrefix(home + "/") else { return nil }
        return String(path.dropFirst(home.count))
    }

    private static func homeless(_ path: String, home: String?) -> String {
        if let home, let rest = remainder(of: path, after: home) { return "~" + rest }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let names = parts.map { $0.lowercased() }
        guard names.count > 2, names[0].isEmpty else { return path }
        var start = 1
        if names.count > 4, Array(names[1...3]) == ["system", "volumes", "data"] {
            start = 4
        } else if names.count > 3, names[1] == "volumes" {
            start = 3
        }
        let folders: Set<String> = start == 3 ? ["users"] : ["users", "home"]
        guard names.count > start + 1, folders.contains(names[start]),
              !names[start + 1].isEmpty, names[start + 1] != "shared" else { return path }
        let rest = parts.dropFirst(start + 2)
        // An app directly in /Users is not a home folder.
        if rest.isEmpty, names[start + 1].hasSuffix(".app") { return path }
        return (["~"] + rest).joined(separator: "/")
    }

    /// Such as `GoogleDrive-name@example.com`.
    private static func withoutAccount(_ path: String) -> String {
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let index = parts.firstIndex(where: { $0.lowercased() == "cloudstorage" }),
              parts.indices.contains(index + 1), let dash = parts[index + 1].firstIndex(of: "-"),
              parts[index + 1][dash...] != "-Personal" else { return path }
        let provider = String(parts[index + 1][..<dash])
        parts[index + 1] = provider + "-account"
        return parts.joined(separator: "/")
    }

    // MARK: - Captions

    /// A caption can hold a path or an address, too.
    static func caption(_ text: String, home: String?) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false).map { word in
            let word = String(word)
            if word.contains("://") { return isSafe(address: word) ? word : hidden }
            let clean = word.hasPrefix("/") ? path(word, home: home) : word
            let lower = clean.lowercased()
            let namesHome = lower.contains("/users/") && !lower.hasPrefix("/users/shared")
            return namesHome || (clean.contains("@") && clean.contains(".")) || clean.hasPrefix("\\\\") ? hidden : clean
        }.joined(separator: " ")
    }

    // MARK: - Web addresses

    /// Whether nothing in the address looks like a credential, a login state or a private link.
    static func isSafe(address: String) -> Bool {
        guard LocalAction.url(address).isValid, let (host, rest) = parts(of: address),
              !host.contains("@"), !host.contains("%"), !host.split(whereSeparator: { ".:[]".contains($0) }).contains(where: { looksSecret(String($0)) })
        else { return false }
        var text = rest
        for _ in 0..<4 {
            guard let decoded = text.removingPercentEncoding else { return false }
            if decoded == text { return isSafe(decoded) }
            text = decoded
        }
        return false // Encoded over and over, which hides something.
    }

    /// The address without its path, query and fragment.
    static func origin(of address: String) -> String {
        guard LocalAction.url(address).isValid, let mark = address.range(of: "://"),
              let (host, _) = parts(of: address) else { return blockedAddress }
        let origin = "\(address[..<mark.upperBound])\(host)/"
        return isSafe(address: origin) ? origin : blockedAddress
    }

    private static func parts(of address: String) -> (host: String, rest: String)? {
        guard let mark = address.range(of: "://") else { return nil }
        let tail = address[mark.upperBound...]
        let host = tail.prefix { !"/?#".contains($0) }
        return (String(host), String(tail.dropFirst(host.count)))
    }

    private static let markers = ["token", "secret", "passw", "apikey", "accesskey", "credential", "signature",
                                  "session", "jwt", "auth", "webhook", "bearer", "password", "passwd", "signed", "privatekey",
                                  "account", "userid", "username", "email", "login", "userkey", "clientid"]
    private static let names: Set<String> = [
        "auth", "authorization", "key", "pwd", "pass", "sig", "sid", "code", "otp", "pin", "ticket", "invite",
        "hash", "hmac", "nonce", "bearer", "state", "email", "mail", "user", "username", "userid", "account", "login"
    ]
    /// What follows one of these in a path is usually a capability.
    private static let folders: Set<String> = ["token", "secret", "webhook", "webhooks", "hooks", "auth", "password",
                                               "oauth", "oauth2", "authorize", "authorization", "authenticate", "authcode",
                                               "apikey", "invite", "reset", "verify", "magic"]

    /// `text` is already decoded, so an address nested in a value is checked like the outer one.
    private static func isSafe(_ text: String) -> Bool {
        // Query values and fragment routes can themselves contain capability paths.
        let components = text.split { "/?#&;=".contains($0) }
        for component in components.dropLast() {
            let name = component.lowercased()
            let words = name.split { !$0.isLetter && !$0.isNumber }
            if words.contains(where: { folders.contains(String($0)) })
                || markers.contains(where: { $0 != "auth" && name.contains($0) }) { return false }
        }
        for part in text.split(whereSeparator: { "/?#&;".contains($0) }) {
            if looksSecret(String(part)) { return false }
            if part.dropFirst().contains("@") { return false }
            // A decoded value can contain another assignment (params=access_token=value).
            for field in part.split(separator: "=", omittingEmptySubsequences: false).dropLast() {
                if isSecretName(String(field)) { return false }
            }
        }
        return true
    }

    private static func isSecretName(_ name: String) -> Bool {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let compact = words.joined()
        return markers.contains(where: { compact.contains($0) }) || names.contains(compact) || words.contains(where: names.contains)
            || compact.hasSuffix("key") || compact.hasSuffix("code") || compact.hasSuffix("signature")
    }

    private static func looksSecret(_ text: String) -> Bool {
        if text.split(separator: "=").contains(where: { UUID(uuidString: String($0)) != nil }) { return true }
        func mixes(_ part: some StringProtocol) -> Bool {
            part.contains(where: \.isNumber) && part.contains(where: \.isLetter)
        }
        let runs = text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        if runs.contains(where: { $0.count >= 20 && mixes($0) }) { return true }
        // Base64url can hold a few dashes, but the words of a title are shorter.
        return text.count >= 24 && !runs.isEmpty && text.count / runs.count >= 8 && mixes(text)
            && text.contains(where: \.isUppercase) && text.contains(where: \.isLowercase)
    }
}
