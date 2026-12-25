import Foundation
import Testing
@testable import ColaDeck

/// Synthetic replies and in-process pipes only; nothing here starts or looks up the real CLI.
struct CodexQuotaTests {
    private let captured = Date(timeIntervalSince1970: 1_800_000_000)
    private static let ready = #"{"id":1,"result":{"userAgent":"synthetic"}}"#
    private static let week = #"{"limitId":"codex","primary":{"usedPercent":25,"windowDurationMins":10080,"resetsAt":1800600000},"secondary":null}"#

    private static func account(_ id: Int, user: String = "user-a") -> String {
        #"{"id":\#(id),"result":{"account":{"type":"chatgpt","email":null,"planType":"plus"},"requiresOpenaiAuth":true,"userId":"\#(user)"}}"#
    }

    private static func usage(_ codex: String, account: String = #""account-a""#, allowed: String = "true") -> String {
        #"{"id":3,"result":{"accountId":\#(account),"ordinaryUsageAllowed":\#(allowed),"rateLimits":{"limitId":"other"},"rateLimitsByLimitId":{"codex":\#(codex)}}}"#
    }

    private static func window(used: String = "10", minutes: String = "300", reset: String = "null") -> String {
        #"{"usedPercent":\#(used),"windowDurationMins":\#(minutes),"resetsAt":\#(reset)}"#
    }

    private func sample(_ replies: [String]) throws -> MacQuotaSample {
        try CodexQuotaReader.exchange(FakeLink(replies), now: { captured })
    }

    private func sample(usage: String) throws -> MacQuotaSample {
        try sample([Self.ready, Self.account(2), usage, Self.account(4)])
    }

    // MARK: Protocol

    @Test func sendsOnlyTheFixedReadSequence() throws {
        let link = FakeLink([Self.ready, Self.account(2), Self.usage(Self.week), Self.account(4)])
        _ = try CodexQuotaReader.exchange(link, now: { captured })

        #expect(link.sent.map { $0["method"] as? String } == [
            "initialize", "initialized", "account/read", "account/rateLimits/read", "account/read"
        ])
        #expect(link.sent.map { $0["id"] as? Int } == [1, nil, 2, 3, 4])
        let start = try #require(link.sent[0]["params"] as? [String: Any])
        #expect(start["clientInfo"] as? [String: String]
            == ["name": "coladeck", "title": "ColaDeck", "version": "1.0.0"])
        #expect(start["capabilities"] as? [String: Bool] == ["experimentalApi": true])
        #expect(link.sent[2]["params"] as? [String: Bool] == ["refreshToken": false])
        #expect(link.sent[3]["params"] as? [String: Bool] == ["excludeResetCreditDetails": true])
    }

    @Test func readsWeeklyWindowAloneAndStampsTheUsageReply() throws {
        let link = FakeLink([Self.ready, Self.account(2), Self.usage(Self.week), Self.account(4)])
        var receivedAtCapture = 0
        let result = try CodexQuotaReader.exchange(link, now: {
            receivedAtCapture = link.received
            return captured
        })
        #expect(receivedAtCapture == 3)
        #expect(result == MacQuotaSample(
            account: .codex,
            identity: macQuotaIdentity(["openai", "user-a", "account-a"]),
            measuredAt: captured,
            windows: [MacQuotaWindow(minutes: 10_080, usedPercent: 25,
                                     resetAt: Date(timeIntervalSince1970: 1_800_600_000))]
        ))
    }

    @Test func ignoresNotificationsAndServerRequestsEvenWithOurID() throws {
        let result = try sample([
            #"{"method":"account/updated","params":{}}"#, Self.ready, Self.account(2),
            #"{"id":3,"method":"server/request","params":{}}"#,
            #"{"id":"text","method":"server/request"}"#,
            Self.usage(Self.week), Self.account(4)
        ])
        #expect(result.windows.count == 1)
    }

    @Test(arguments: [
        "not json", "[]", "{}", #"{"id":9,"result":{}}"#, #"{"id":"1","result":{}}"#,
        #"{"id":true,"result":{}}"#, #"{"id":1}"#, #"{"id":1,"result":null}"#
    ])
    func rejectsMalformedOrUnrelatedReplies(_ reply: String) {
        #expect(throws: MacQuotaError.invalidData) { try sample([reply]) }
    }

    @Test func serverErrorsAndTransportErrorsStayTyped() {
        #expect(throws: MacQuotaError.unavailable) {
            try sample([Self.ready, Self.account(2), #"{"id":3,"error":{"code":-32603,"message":"synthetic"}}"#])
        }
        #expect(throws: MacQuotaError.timedOut) { try sample([Self.ready]) }
    }

    // MARK: Account

    @Test func requiresTheSameVerifiedChatGPTUser() {
        let signedOut = #"{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}"#
        let apiKey = #"{"id":2,"result":{"account":{"type":"apiKey"},"requiresOpenaiAuth":true,"userId":"user-a"}}"#
        let emailOnly = #"{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.invalid","planType":"pro"},"requiresOpenaiAuth":true}}"#
        #expect(throws: MacQuotaError.signedOut) { try sample([Self.ready, signedOut]) }
        #expect(throws: MacQuotaError.wrongAccount) { try sample([Self.ready, apiKey]) }
        #expect(throws: MacQuotaError.unavailable) { try sample([Self.ready, emailOnly]) }
        #expect(throws: MacQuotaError.unavailable) { try sample([Self.ready, Self.account(2, user: " ")]) }
        #expect(throws: MacQuotaError.wrongAccount) {
            try sample([Self.ready, Self.account(2), Self.usage(Self.week), Self.account(4, user: "user-b")])
        }
    }

    @Test func usageMustBelongToTheActiveAccount() throws {
        #expect(try sample(usage: Self.usage(Self.week, allowed: "false")).windows.count == 1)
        #expect(throws: MacQuotaError.unavailable) { try sample(usage: Self.usage(Self.week, allowed: "null")) }
        #expect(throws: MacQuotaError.unavailable) { try sample(usage: Self.usage(Self.week, account: "null")) }
        #expect(throws: MacQuotaError.unavailable) { try sample(usage: Self.usage(Self.week, account: "\"\"")) }
    }

    // MARK: Windows

    @Test func sortsWindowsAndKeepsUnknownResetUnknown() throws {
        let long = Self.window(used: "100", minutes: "10080", reset: "1800600000")
        let short = Self.window(used: "0", minutes: "300")
        let result = try sample(usage: Self.usage(#"{"primary":\#(long),"secondary":\#(short)}"#))
        #expect(result.windows.map(\.minutes) == [300, 10_080])
        #expect(result.windows.map(\.usedPercent) == [0, 100])
        #expect(result.windows[0].resetAt == nil)
    }

    @Test func rejectsWindowsItWouldHaveToGuess() {
        let invalid = [
            Self.window(used: "-1"), Self.window(used: "101"), Self.window(used: "true"),
            Self.window(used: "null"), Self.window(minutes: "null"), Self.window(minutes: "0"),
            Self.window(minutes: "-300"), Self.window(minutes: "1.5"), Self.window(reset: "0"),
            Self.window(reset: #""soon""#)
        ]
        for window in invalid {
            #expect(throws: MacQuotaError.invalidData) {
                try sample(usage: Self.usage(#"{"primary":\#(window)}"#))
            }
        }
        #expect(throws: MacQuotaError.invalidData) {
            try sample(usage: Self.usage(#"{"primary":\#(Self.window()),"secondary":\#(Self.window(used: "20"))}"#))
        }
        #expect(throws: MacQuotaError.invalidData) {
            try sample(usage: Self.usage(#"{"limitId":"other","primary":\#(Self.window())}"#))
        }
        #expect(throws: MacQuotaError.unavailable) { try sample(usage: Self.usage("{}")) }
    }

    @Test func fallsBackOnlyWithoutAMapAndOnlyToCodex() throws {
        func reply(_ limits: String, map: String) -> String {
            #"{"id":3,"result":{"accountId":"account-a","ordinaryUsageAllowed":true,"rateLimits":\#(limits)\#(map)}}"#
        }
        let other = #"{"limitId":"other","primary":\#(Self.window())}"#
        #expect(try sample(usage: reply(Self.week, map: "")).windows.map(\.minutes) == [10_080])
        #expect(try sample(usage: reply(Self.week, map: #","rateLimitsByLimitId":null"#)).windows.count == 1)
        #expect(throws: MacQuotaError.unavailable) {
            try sample(usage: reply(Self.week, map: #","rateLimitsByLimitId":{"other":\#(other)}"#))
        }
        #expect(throws: MacQuotaError.unavailable) { try sample(usage: reply(other, map: "")) }
        #expect(throws: MacQuotaError.unavailable) {
            try sample(usage: reply(#"{"primary":\#(Self.window())}"#, map: ""))
        }
    }

    // MARK: Pipes

    @Test func joinsPartialLinesAndFramesOutput() throws {
        let input = Pipe(), output = Pipe()
        let link = try pipe(input, output)
        try output.fileHandleForWriting.write(contentsOf: Data("one\n\ntw".utf8))
        #expect(try link.receive() == Data("one".utf8))
        try output.fileHandleForWriting.write(contentsOf: Data("o\nthree\n".utf8))
        #expect(try link.receive() == Data("two".utf8))
        #expect(try link.receive() == Data("three".utf8))

        try link.send(Data("ask".utf8))
        #expect(try input.fileHandleForReading.read(upToCount: 4) == Data("ask\n".utf8))
    }

    @Test func boundsOutputAndTime() throws {
        let input = Pipe(), output = Pipe()
        try output.fileHandleForWriting.write(contentsOf: Data("far too long\n".utf8))
        let small = try pipe(input, output, limit: 8)
        #expect(throws: MacQuotaError.invalidData) { try small.receive() }
        let late = try pipe(input, output, timeout: 0)
        #expect(throws: MacQuotaError.timedOut) { try late.receive() }
        #expect(throws: MacQuotaError.timedOut) { try late.send(Data("ask".utf8)) }
    }

    @Test func exitedChildIsAnErrorNotASignal() throws {
        let input = Pipe(), output = Pipe()
        let link = try pipe(input, output)
        try output.fileHandleForWriting.write(contentsOf: Data("partial".utf8))
        try output.fileHandleForWriting.close()
        try input.fileHandleForReading.close()
        #expect(throws: MacQuotaError.unavailable) { try link.receive() }
        #expect(throws: MacQuotaError.unavailable) { try link.send(Data("ask".utf8)) }
    }

    @Test func taskCancellationInterruptsAWaitingRead() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await CodexQuotaReader.cancellable { isCancelled -> Data in
                let input = Pipe(), output = Pipe()
                defer { withExtendedLifetime((input, output)) {} }
                let link = try CodexQuotaPipe(input: input.fileHandleForWriting,
                                              output: output.fileHandleForReading,
                                              timeout: 30, isCancelled: isCancelled)
                signal.yield()
                return try link.receive()
            }
        }
        for await _ in started { break }
        task.cancel()
        await #expect(throws: MacQuotaError.cancelled) { try await task.value }
    }

    private func pipe(_ input: Pipe, _ output: Pipe, timeout: TimeInterval = 30,
                      limit: Int = 1024) throws -> CodexQuotaPipe {
        try CodexQuotaPipe(input: input.fileHandleForWriting, output: output.fileHandleForReading,
                           timeout: timeout, limit: limit, isCancelled: { false })
    }

    // MARK: Process

    @Test func stopEscalatesOnlyAsFarAsNeeded() {
        let expected = [["close"], ["close", "terminate"], ["close", "terminate", "kill"]]
        for (step, calls) in expected.enumerated() {
            let child = FakeChild(exitsAfter: step + 1)
            child.stop()
            #expect(child.calls == calls)
        }
    }

    @Test func locatesTheFirstTrustedExecutable() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "codex-quota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appending(path: "missing")
        let script = folder.appending(path: "script")
        let native = folder.appending(path: "native")
        let alias = folder.appending(path: "alias")
        for file in [script, native] {
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: native)

        let found = try CodexQuotaReader.locate([missing, script, alias]) { $0.lastPathComponent == "native" }
        #expect(found == native.resolvingSymlinksInPath())
        #expect(throws: MacQuotaError.untrusted) {
            try CodexQuotaReader.locate([missing, script], isTrusted: { _ in false })
        }
        #expect(throws: MacQuotaError.notInstalled) {
            try CodexQuotaReader.locate([missing, folder], isTrusted: { _ in true })
        }
        #expect(!CodexQuotaReader.isTrusted(native))
    }
}

private final class FakeLink: CodexQuotaLink {
    private var replies: [String]
    private(set) var sent: [[String: Any]] = []
    private(set) var received = 0

    init(_ replies: [String]) { self.replies = replies }

    func send(_ line: Data) throws {
        sent.append(try #require(JSONSerialization.jsonObject(with: line) as? [String: Any]))
    }

    func receive() throws -> Data {
        guard !replies.isEmpty else { throw MacQuotaError.timedOut }
        received += 1
        return Data(replies.removeFirst().utf8)
    }
}

private final class FakeChild: CodexQuotaChild {
    private let exitsAfter: Int
    private(set) var calls: [String] = []

    init(exitsAfter: Int) { self.exitsAfter = exitsAfter }

    func closeInput() { calls.append("close") }
    func waitForExit(_ seconds: TimeInterval) -> Bool { calls.count >= exitsAfter }
    func terminate() { calls.append("terminate") }
    func forceKill() { calls.append("kill") }
}
