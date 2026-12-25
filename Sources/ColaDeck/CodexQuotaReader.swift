import Foundation
import os
import Security

/// Asks the local, signed Codex CLI for the usage of its active ChatGPT account.
/// Server messages and account values never leave this file except as an opaque digest.
enum CodexQuotaReader {
    private static let timeout: TimeInterval = 20

    static func read(home: URL) async throws -> MacQuotaSample {
        let paths = [
            home.appending(path: ".local/bin/codex"),
            URL(filePath: "/opt/homebrew/bin/codex"),
            URL(filePath: "/usr/local/bin/codex")
        ]
        return try await cancellable { isCancelled in
            let executable = try locate(paths, isTrusted: isTrusted)
            guard !isCancelled() else { throw MacQuotaError.cancelled }
            let process = try CodexQuotaProcess(executable: executable, home: home)
            defer { process.stop() }
            let link = try process.link(timeout: timeout, isCancelled: isCancelled)
            return try exchange(link, now: { Date() })
        }
    }

    /// Runs blocking work off the caller's thread and exposes task cancellation as a flag.
    static func cancellable<T: Sendable>(
        _ work: @escaping @Sendable (@escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await DiscordRPC.background { try work { cancelled.withLock { $0 } } }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// Returns the first trusted executable with its symlinks resolved.
    static func locate(_ paths: [URL], isTrusted: (URL) -> Bool) throws -> URL {
        var found = false
        for path in paths {
            let url = path.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  FileManager.default.isExecutableFile(atPath: url.path) else { continue }
            found = true
            if isTrusted(url) { return url }
        }
        throw found ? MacQuotaError.untrusted : MacQuotaError.notInstalled
    }

    /// Developer ID signature of the official Codex CLI.
    static func isTrusted(_ url: URL) -> Bool {
        let text = "anchor apple generic and identifier \"codex\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"2DC432GLL2\""
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &rule) == errSecSuccess, let rule
        else { return false }
        return SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
    }

    static func exchange(_ link: any CodexQuotaLink, now: () -> Date) throws -> MacQuotaSample {
        var rpc = CodexQuotaRPC(link: link)
        let _: Ignored = try rpc.request("initialize", [
            "clientInfo": ["name": "coladeck", "title": "ColaDeck", "version": "1.0.0"],
            "capabilities": ["experimentalApi": true]
        ])
        try rpc.notify("initialized")

        let before = try userID(&rpc)
        let usage: Usage = try rpc.request("account/rateLimits/read", ["excludeResetCreditDetails": true])
        let measuredAt = now()
        guard try userID(&rpc) == before else { throw MacQuotaError.wrongAccount }

        // The backend sets this flag, true or false, only after matching the active account.
        guard usage.ordinaryUsageAllowed != nil, let accountID = usage.accountId, !accountID.isBlank
        else { throw MacQuotaError.unavailable }
        return MacQuotaSample(
            account: .codex,
            identity: macQuotaIdentity(["openai", before, accountID]),
            measuredAt: measuredAt,
            windows: try windows(usage.codex)
        )
    }

    private static func userID(_ rpc: inout CodexQuotaRPC) throws -> String {
        let reply: AccountReply = try rpc.request("account/read", ["refreshToken": false])
        guard let account = reply.account else { throw MacQuotaError.signedOut }
        guard account.type == "chatgpt" else { throw MacQuotaError.wrongAccount }
        guard let id = reply.userId, !id.isBlank else { throw MacQuotaError.unavailable }
        return id
    }

    private static func windows(_ snapshot: Snapshot?) throws -> [MacQuotaWindow] {
        guard let snapshot else { throw MacQuotaError.unavailable }
        guard snapshot.limitId == nil || snapshot.limitId == "codex" else { throw MacQuotaError.invalidData }
        let windows = try [snapshot.primary, snapshot.secondary].compactMap { $0 }.map { window in
            guard let minutes = window.windowDurationMins, minutes > 0,
                  (0...100).contains(window.usedPercent),
                  window.resetsAt.map({ $0 > 0 }) ?? true else { throw MacQuotaError.invalidData }
            return MacQuotaWindow(
                minutes: minutes,
                usedPercent: window.usedPercent,
                resetAt: window.resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            )
        }
        guard !windows.isEmpty else { throw MacQuotaError.unavailable }
        guard Set(windows.map(\.minutes)).count == windows.count else { throw MacQuotaError.invalidData }
        return windows.sorted { $0.minutes < $1.minutes }
    }
}

/// One newline-delimited message at a time. Implementations bound size and time.
protocol CodexQuotaLink: AnyObject {
    func send(_ line: Data) throws
    func receive() throws -> Data
}

/// Codex app-server framing: JSON-RPC without the `jsonrpc` member, one request in flight.
private struct CodexQuotaRPC {
    let link: any CodexQuotaLink
    private var lastID = 0

    init(link: any CodexQuotaLink) { self.link = link }

    func notify(_ method: String) throws {
        try send(["method": method])
    }

    mutating func request<T: Decodable>(_ method: String, _ params: [String: Any]) throws -> T {
        lastID += 1
        try send(["id": lastID, "method": method, "params": params])
        while true {
            let line = try link.receive()
            // Notifications and server requests carry a method; neither can answer us.
            if try decode(Header.self, line).method != nil { continue }
            let reply = try decode(Reply<T>.self, line)
            guard reply.id == lastID else { throw MacQuotaError.invalidData }
            guard reply.error == nil else { throw MacQuotaError.unavailable }
            guard let result = reply.result else { throw MacQuotaError.invalidData }
            return result
        }
    }

    private func send(_ message: [String: Any]) throws {
        try link.send(JSONSerialization.data(withJSONObject: message, options: .sortedKeys))
    }

    /// Decoding errors can quote the payload, so they are never passed on.
    private func decode<T: Decodable>(_ type: T.Type, _ line: Data) throws -> T {
        guard let value = try? JSONDecoder().decode(type, from: line) else { throw MacQuotaError.invalidData }
        return value
    }
}

private struct Ignored: Decodable {}

private struct Header: Decodable { let method: String? }

private struct Reply<Result: Decodable>: Decodable {
    let id: Int
    let result: Result?
    let error: Ignored?
}

private struct AccountReply: Decodable {
    struct Account: Decodable { let type: String }
    let account: Account?
    let userId: String?
}

private struct Snapshot: Decodable {
    struct Window: Decodable {
        let usedPercent: Double
        let windowDurationMins: Int?
        let resetsAt: Int64?
    }
    let limitId: String?
    let primary: Window?
    let secondary: Window?
}

private struct Usage: Decodable {
    private enum CodingKeys: String, CodingKey {
        case accountId, ordinaryUsageAllowed, rateLimits, rateLimitsByLimitId
    }
    private struct Buckets: Decodable { let codex: Snapshot? }

    let accountId: String?
    let ordinaryUsageAllowed: Bool?
    let codex: Snapshot?

    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try box.decodeIfPresent(String.self, forKey: .accountId)
        ordinaryUsageAllowed = try box.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed)
        if let buckets = try box.decodeIfPresent(Buckets.self, forKey: .rateLimitsByLimitId) {
            codex = buckets.codex
        } else {
            // The single-bucket view may describe another limit, so it must name itself.
            let only = try box.decode(Snapshot.self, forKey: .rateLimits)
            codex = only.limitId == "codex" ? only : nil
        }
    }
}

private extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
