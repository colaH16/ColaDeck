import Foundation
import Testing
@testable import ColaDeck

// All values are synthetic. `now` is 2026-12-25T14:46:40Z, and the usage was fetched a minute earlier.
private let now = Date(timeIntervalSince1970: 1_798_210_000)
private let fetchedAtMs = "1798209940000"
private let sessionReset = Date(timeIntervalSince1970: 1_798_222_200)
private let weeklyReset = Date(timeIntervalSince1970: 1_798_621_200)

private let session = #"{"utilization":20,"utilization_precise":19.9,"resets_at":"2026-12-25T18:10:00+00:00"}"#
private let weekly = #"{"utilization":41,"utilization_precise":41.3,"resets_at":"2026-12-30T09:00:00+00:00"}"#
private let sessionLimit = #"{"kind":"session","group":"session","percent":20,"percent_precise":19.9,"scope":null,"resets_at":"2026-12-25T18:10:00+00:00"}"#
private let weeklyLimit = #"{"kind":"weekly_all","group":"weekly","percent":41,"percent_precise":41.3,"scope":null,"resets_at":"2026-12-30T09:00:00+00:00"}"#
private let scopedLimit = #"{"kind":"weekly_scoped","group":"weekly","percent":93,"scope":{"model":"example"},"resets_at":"2026-12-30T09:00:00+00:00"}"#
private let fullUsage = #"{"five_hour":\#(session),"seven_day":\#(weekly),"limits":[\#(sessionLimit),\#(weeklyLimit),\#(scopedLimit)]}"#

private func file(
    tier: String = "claude_max", account: String = "account-a", organization: String = "org-a",
    cached: String = "account-a", fetched: String = fetchedAtMs, usage: String = fullUsage
) -> String {
    #"""
    {"numStartups":7,"projects":{"/synthetic":{"history":[1,null,"x"]}},
     "oauthAccount":{"accountUuid":"\#(account)","organizationUuid":"\#(organization)","organizationType":"\#(tier)","displayName":3},
     "cachedUsageUtilization":{"accountUuid":"\#(cached)","fetchedAtMs":\#(fetched),"utilization":\#(usage)}}
    """#
}

private func parse(_ text: String, as account: MacQuotaAccount = .claudeMax) throws -> MacQuotaSample {
    try ClaudeQuotaReader.sample(from: Data(text.utf8), account: account, now: now)
}

private func withHome(_ body: (URL) throws -> Void) throws {
    let home = FileManager.default.temporaryDirectory.appending(path: "ClaudeQuotaTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try body(home)
}

private func makeProfile(_ folder: String, in home: URL) throws -> URL {
    let folder = home.appending(path: ".claude-profile/\(folder)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appending(path: ".claude.json")
}

struct ClaudeQuotaTests {
    // MARK: - Contract types

    @Test func identityIsStableAndKeepsComponentsApart() {
        let digest = macQuotaIdentity(["claude", "a", "b"])
        #expect(digest == macQuotaIdentity(["claude", "a", "b"]))
        #expect(digest.count == 64)
        #expect(digest != macQuotaIdentity(["claude", "b", "a"]))
        #expect(macQuotaIdentity(["ab", "c"]) != macQuotaIdentity(["a", "bc"]))
        #expect(macQuotaIdentity(["a"]) != macQuotaIdentity(["a", ""]))
    }

    @Test func windowExpiresAtItsReset() {
        let window = MacQuotaWindow(minutes: 300, usedPercent: 25, resetAt: sessionReset)
        #expect(window.remainingPercent == 75)
        #expect(!window.isExpired(at: sessionReset.addingTimeInterval(-1)))
        #expect(window.isExpired(at: sessionReset))
        #expect(!MacQuotaWindow(minutes: 300, usedPercent: 0, resetAt: nil).isExpired(at: .distantFuture))
    }

    @Test(arguments: [300, 10080])
    func windowWithoutResetExpiresOneLengthAfterMeasurement(minutes: Int) {
        let end = now.addingTimeInterval(Double(minutes) * 60)
        for resetAt in [nil, Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity)] {
            let window = MacQuotaWindow(minutes: minutes, usedPercent: 25, resetAt: resetAt)
            #expect(!window.isExpired(at: now, measuredAt: now))
            #expect(!window.isExpired(at: end.addingTimeInterval(-1), measuredAt: now))
            #expect(window.isExpired(at: end, measuredAt: now))
        }
    }

    @Test func knownResetDecidesExpiryWhateverTheMeasurementTime() {
        let window = MacQuotaWindow(minutes: 300, usedPercent: 25, resetAt: sessionReset)
        for measuredAt in [now, .distantPast, Date(timeIntervalSince1970: .nan)] {
            #expect(!window.isExpired(at: sessionReset.addingTimeInterval(-1), measuredAt: measuredAt))
            #expect(window.isExpired(at: sessionReset, measuredAt: measuredAt))
        }
    }

    @Test func extremeWindowsWithoutResetDoNotTrap() {
        func isExpired(_ minutes: Int, measuredAt: Date) -> Bool {
            MacQuotaWindow(minutes: minutes, usedPercent: 25, resetAt: nil).isExpired(at: now, measuredAt: measuredAt)
        }
        #expect(!isExpired(.max, measuredAt: now))
        for minutes in [Int.min, -1, 0] {
            #expect(isExpired(minutes, measuredAt: now))
        }
        for seconds in [Double.nan, .infinity, -.infinity, -1e300] {
            #expect(isExpired(300, measuredAt: Date(timeIntervalSince1970: seconds)))
        }
    }

    // MARK: - Usage

    @Test func readsBaseWindowsOnceWithPrecision() throws {
        let sample = try parse(file())
        #expect(sample.account == .claudeMax)
        #expect(sample.measuredAt == Date(timeIntervalSince1970: 1_798_209_940))
        #expect(sample.windows == [
            MacQuotaWindow(minutes: 300, usedPercent: 19.9, resetAt: sessionReset),
            MacQuotaWindow(minutes: 10080, usedPercent: 41.3, resetAt: weeklyReset)
        ])
    }

    @Test(arguments: [
        #"{"five_hour":\#(session),"seven_day":\#(weekly)}"#,
        #"{"five_hour":null,"seven_day":null,"limits":[\#(weeklyLimit),\#(sessionLimit)]}"#,
        #"{"five_hour":\#(session),"limits":[\#(weeklyLimit)]}"#
    ])
    func eitherSourceIsEnough(usage: String) throws {
        let windows = try parse(file(usage: usage)).windows
        #expect(windows.map(\.minutes) == [300, 10080])
        #expect(windows.map(\.usedPercent) == [19.9, 41.3])
    }

    @Test func usesPrecisionFromEitherSource() throws {
        let whole = #"{"utilization":20,"resets_at":"2026-12-25T18:10:00Z"}"#
        let usage = #"{"five_hour":\#(whole),"limits":[\#(sessionLimit)]}"#
        #expect(try parse(file(usage: usage)).windows.map(\.usedPercent) == [19.9])
        #expect(try parse(file(usage: #"{"five_hour":\#(whole)}"#)).windows.map(\.usedPercent) == [20])
    }

    @Test(arguments: [
        #"{"utilization":0,"resets_at":null}"#,
        #"{"utilization":0}"#,
        #"{"utilization":0,"utilization_precise":0.0,"resets_at":null}"#
    ])
    func keepsUnusedWindowWithoutReset(window: String) throws {
        let windows = try parse(file(usage: #"{"five_hour":\#(window)}"#)).windows
        #expect(windows == [MacQuotaWindow(minutes: 300, usedPercent: 0, resetAt: nil)])
        #expect(windows.first?.remainingPercent == 100)
    }

    @Test(arguments: [
        #"{"five_hour":{"utilization":20}}"#,
        #"{"five_hour":{"utilization":20,"resets_at":null}}"#,
        #"{"limits":[{"kind":"session","percent":20}]}"#,
        #"{"limits":[{"kind":"session","group":"session","percent":20,"scope":null,"resets_at":null}]}"#,
        #"{"five_hour":{"utilization":20},"limits":[{"kind":"session","percent":20,"resets_at":null}]}"#
    ])
    func keepsUsedWindowWithoutReset(usage: String) throws {
        let windows = try parse(file(usage: usage)).windows
        #expect(windows == [MacQuotaWindow(minutes: 300, usedPercent: 20, resetAt: nil)])
    }

    @Test(arguments: [
        #"{"five_hour":{"utilization":20,"resets_at":null},"seven_day":{"utilization":41},"limits":[\#(sessionLimit),\#(weeklyLimit)]}"#,
        #"{"five_hour":\#(session),"seven_day":\#(weekly),"limits":[{"kind":"session","percent":20,"resets_at":null},{"kind":"weekly_all","percent":41}]}"#
    ])
    func usesResetFromEitherSource(usage: String) throws {
        #expect(try parse(file(usage: usage)).windows == [
            MacQuotaWindow(minutes: 300, usedPercent: 19.9, resetAt: sessionReset),
            MacQuotaWindow(minutes: 10080, usedPercent: 41.3, resetAt: weeklyReset)
        ])
    }

    @Test(arguments: [
        #"{"five_hour":{"utilization":20,"resets_at":"2026-12-25T14:46:00Z"},"limits":[{"kind":"session","percent":20}]}"#,
        #"{"five_hour":{"utilization":20},"limits":[{"kind":"session","percent":20,"resets_at":"2026-12-25T14:46:00Z"}]}"#
    ])
    func resetFromOneSourceStillExpires(usage: String) throws {
        let sample = try parse(file(usage: usage))
        let window = try #require(sample.windows.first)
        #expect(window.usedPercent == 20)
        #expect(window.isExpired(at: now, measuredAt: sample.measuredAt))
    }

    @Test(arguments: [0.0, 0.5, 41.3, 100.0])
    func keepsWholeRangeWithoutReset(used: Double) throws {
        let usage = #"{"five_hour":{"utilization":\#(used)},"seven_day":\#(weekly)}"#
        #expect(try parse(file(usage: usage)).windows == [
            MacQuotaWindow(minutes: 300, usedPercent: used, resetAt: nil),
            MacQuotaWindow(minutes: 10080, usedPercent: 41.3, resetAt: weeklyReset)
        ])
    }

    @Test(arguments: [
        #""five_hour":{"utilization":null,"resets_at":null}"#,
        #""five_hour":{"utilization":null,"utilization_precise":null,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #""five_hour":{}"#,
        #""limits":[{"kind":"session","group":"session","percent":null,"scope":null,"resets_at":null}]"#
    ])
    func windowWithoutUsageIsLeftOut(field: String) throws {
        #expect(try parse(file(usage: #"{\#(field),"seven_day":\#(weekly)}"#)).windows == [
            MacQuotaWindow(minutes: 10080, usedPercent: 41.3, resetAt: weeklyReset)
        ])
        #expect(throws: MacQuotaError.unavailable) { try parse(file(usage: #"{\#(field)}"#)) }
    }

    @Test(arguments: [
        #"{"five_hour":\#(session),"limits":[{"kind":"session","percent":null}]}"#,
        #"{"five_hour":{"utilization":null},"limits":[\#(sessionLimit)]}"#
    ])
    func sourceWithoutUsageDoesNotHideTheOther(usage: String) throws {
        #expect(try parse(file(usage: usage)).windows == [
            MacQuotaWindow(minutes: 300, usedPercent: 19.9, resetAt: sessionReset)
        ])
    }

    @Test func keepsExpiredWindowAsMeasured() throws {
        let expired = #"{"utilization":80,"resets_at":"2026-12-25T14:46:00Z"}"#
        let window = try #require(try parse(file(usage: #"{"five_hour":\#(expired)}"#)).windows.first)
        #expect(window.usedPercent == 80)
        #expect(window.isExpired(at: now))
    }

    @Test(arguments: [
        ("2026-12-25T18:10:00Z", 0.0),
        ("2026-12-25T18:10:00.5Z", 0.5),
        ("2026-12-25T18:10:00.250000+00:00", 0.25),
        ("2026-12-26T03:10:00.125+09:00", 0.125),
        ("2026-12-25T12:40:00-05:30", 0.0)
    ])
    func parsesResetTimes(text: String, fraction: Double) throws {
        let usage = #"{"five_hour":{"utilization":5,"resets_at":"\#(text)"}}"#
        let resetAt = try #require(try parse(file(usage: usage)).windows.first?.resetAt)
        #expect(abs(resetAt.timeIntervalSince(sessionReset) - fraction) < 0.001)
    }

    @Test func ignoresUnrelatedLimits() throws {
        let others = [
            scopedLimit,
            #"{"kind":"weekly_scoped","percent":"broken","resets_at":12}"#,
            #"{"kind":"session","group":"session","percent":99,"scope":{"model":"example"}}"#,
            #"{"kind":"extra_spend","percent":-4}"#,
            #"{"percent":50}"#,
            #""text""#
        ].joined(separator: ",")
        let usage = #"{"five_hour":\#(session),"seven_day_example":{"utilization":70},"limits":[\#(others)]}"#
        #expect(try parse(file(usage: usage)).windows.map(\.usedPercent) == [19.9])
    }

    // MARK: - Malformed usage

    @Test(arguments: [
        #"{"utilization":-1,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":101,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":1e999,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":"20","resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":true,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":-0.1}"#,
        #"{"utilization":100.1,"resets_at":null}"#,
        #"{"utilization":null,"utilization_precise":19.9}"#,
        #"{"utilization":null,"resets_at":"soon"}"#,
        #"{"utilization_precise":19.9,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":20,"utilization_precise":22,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":100,"utilization_precise":100.4,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"utilization":20,"resets_at":1798222200}"#,
        #"{"utilization":20,"resets_at":""}"#,
        #"{"utilization":20,"resets_at":"2026-12-25T18:10:00"}"#,
        #"{"utilization":20,"resets_at":"2026-02-30T18:10:00Z"}"#,
        #"{"utilization":20,"resets_at":"2026-12-25T25:10:00Z"}"#,
        #"{"utilization":20,"resets_at":"2026-12-25T18:10:00+00:75"}"#,
        #"[]"#
    ])
    func rejectsMalformedWindow(window: String) {
        // A valid weekly window must not hide the broken one.
        let usage = #"{"five_hour":\#(window),"seven_day":\#(weekly)}"#
        #expect(throws: MacQuotaError.invalidData) { try parse(file(usage: usage)) }
    }

    @Test(arguments: [
        #"{"kind":"session","group":"session","percent":45,"scope":null,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"kind":"session","group":"session","percent":20,"scope":null,"resets_at":"2026-12-25T19:10:00Z"}"#,
        #"{"kind":"session","group":"weekly","percent":20,"scope":null,"resets_at":"2026-12-25T18:10:00Z"}"#,
        #"{"kind":"session","percent":45,"resets_at":null}"#,
        #"{"kind":"session","percent":20,"resets_at":"soon"}"#,
        #"{"kind":"session","percent":-1}"#,
        #"{"kind":"session","percent":101}"#,
        #"{"kind":"session","percent_precise":19.9}"#,
        #"\#(sessionLimit),\#(sessionLimit)"#,
        #"\#(sessionLimit),{"kind":"session","percent":null}"#
    ])
    func rejectsConflictingLimits(limits: String) {
        let usage = #"{"five_hour":\#(session),"limits":[\#(limits)]}"#
        #expect(throws: MacQuotaError.invalidData) { try parse(file(usage: usage)) }
    }

    @Test(arguments: ["null", "0", "-5", #""1798209940000""#, "1798210060000", "1e300"])
    func rejectsMisleadingMeasurementTime(fetched: String) {
        #expect(throws: MacQuotaError.invalidData) { try parse(file(fetched: fetched)) }
    }

    @Test(arguments: ["null", "{}", #"{"limits":[]}"#, #"{"limits":[\#(scopedLimit)]}"#])
    func missingUsageIsUnavailable(usage: String) {
        #expect(throws: MacQuotaError.unavailable) { try parse(file(usage: usage)) }
    }

    @Test(arguments: ["", "{", "[]", "null", #"{"oauthAccount":"text"}"#])
    func rejectsBrokenFile(text: String) {
        #expect(throws: MacQuotaError.invalidData) { try parse(text) }
    }

    // MARK: - Accounts

    @Test func requiresMatchingAccount() throws {
        #expect(throws: MacQuotaError.wrongAccount) { try parse(file(cached: "account-b")) }
        #expect(throws: MacQuotaError.wrongAccount) { try parse(file(tier: "claude_pro")) }
        #expect(throws: MacQuotaError.wrongAccount) { try parse(file(), as: .claudePro) }
        #expect(throws: MacQuotaError.wrongAccount) { try parse(file(), as: .codex) }
        #expect(throws: MacQuotaError.invalidData) { try parse(file(account: "", cached: "")) }
        #expect(throws: MacQuotaError.invalidData) { try parse(file(organization: "  ")) }
        #expect(try parse(file(tier: "claude_pro"), as: .claudePro).account == .claudePro)
    }

    @Test func reportsMissingLoginAndCache() {
        #expect(throws: MacQuotaError.signedOut) { try parse("{}") }
        #expect(throws: MacQuotaError.signedOut) { try parse(#"{"oauthAccount":null}"#) }
        let login = #"{"accountUuid":"account-a","organizationUuid":"org-a","organizationType":"claude_max"}"#
        #expect(throws: MacQuotaError.unavailable) { try parse(#"{"oauthAccount":\#(login)}"#) }
    }

    @Test func identityHidesAccountAndFollowsOrganization() throws {
        let identity = try parse(file()).identity
        #expect(identity == macQuotaIdentity(["claude", "account-a", "org-a"]))
        #expect(!identity.contains("account-a") && !identity.contains("org-a"))
        #expect(try parse(file(organization: "org-b")).identity != identity)
        #expect(try parse(file(account: "account-b", cached: "account-b")).identity != identity)
    }

    private func identity(_ text: String, as account: MacQuotaAccount = .claudeMax) throws -> String {
        try ClaudeQuotaReader.identity(from: Data(text.utf8), account: account)
    }

    @Test func currentIdentityDoesNotNeedUsage() throws {
        func login(_ account: String, cache: String = "") -> String {
            #"{"oauthAccount":{"accountUuid":"\#(account)","organizationUuid":"org-a","organizationType":"claude_max"}\#(cache)}"#
        }
        let known = try parse(file()).identity
        #expect(try identity(file()) == known)
        #expect(try identity(login("account-a")) == known)
        #expect(try identity(login("account-a", cache: #","cachedUsageUtilization":"broken""#)) == known)

        // Another login of the same tier that has no usage yet.
        #expect(throws: MacQuotaError.unavailable) { try parse(login("account-b")) }
        #expect(try identity(login("account-b")) != known)
        #expect(try identity(file(organization: "org-b")) != known)
    }

    @Test func currentIdentityNeedsACompleteLogin() {
        #expect(throws: MacQuotaError.signedOut) { try identity("{}") }
        #expect(throws: MacQuotaError.invalidData) { try identity("{") }
        #expect(throws: MacQuotaError.invalidData) { try identity(file(account: " ")) }
        #expect(throws: MacQuotaError.invalidData) { try identity(file(organization: "")) }
        #expect(throws: MacQuotaError.wrongAccount) { try identity(file(tier: "claude_pro")) }
        #expect(throws: MacQuotaError.wrongAccount) { try identity(file(), as: .codex) }
    }

    // MARK: - Files

    @Test func readsCurrentIdentityFromTheProfile() throws {
        try withHome { home in
            #expect(throws: MacQuotaError.notInstalled) { try ClaudeQuotaReader.identity(.claudeMax, home: home) }
            try Data(file().utf8).write(to: makeProfile("claude-max", in: home))
            let sample = try ClaudeQuotaReader.read(.claudeMax, home: home, now: now)
            #expect(try ClaudeQuotaReader.identity(.claudeMax, home: home) == sample.identity)
        }
    }

    @Test func readsEachProfileFromItsOwnFolder() throws {
        try withHome { home in
            let max = Data(file().utf8)
            let maxURL = try makeProfile("claude-max", in: home)
            try max.write(to: maxURL)
            #expect(throws: MacQuotaError.notInstalled) {
                try ClaudeQuotaReader.read(.claudePro, home: home, now: now)
            }
            let pro = file(tier: "claude_pro", account: "account-b", cached: "account-b")
            try Data(pro.utf8).write(to: makeProfile("claude-pro", in: home))

            let first = try ClaudeQuotaReader.read(.claudeMax, home: home, now: now)
            let second = try ClaudeQuotaReader.read(.claudePro, home: home, now: now)
            #expect(first.account == .claudeMax && second.account == .claudePro)
            #expect(first.identity != second.identity)
            #expect(try Data(contentsOf: maxURL) == max)
        }
    }

    @Test func refusesAnythingButARegularFile() throws {
        try withHome { home in
            let url = try makeProfile("claude-max", in: home)
            func expectUntrusted() {
                #expect(throws: MacQuotaError.untrusted) {
                    try ClaudeQuotaReader.read(.claudeMax, home: home, now: now)
                }
            }
            let target = home.appending(path: "target.json")
            try Data(file().utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            expectUntrusted()

            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            expectUntrusted()

            // Has no writer, so a blocking open would hang here.
            try FileManager.default.removeItem(at: url)
            try #require(mkfifo(url.path(percentEncoded: false), 0o600) == 0)
            expectUntrusted()
        }
    }

    @Test func refusesOversizedFile() throws {
        try withHome { home in
            let url = try makeProfile("claude-max", in: home)
            try Data(file().utf8).write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(ClaudeQuotaReader.sizeLimit + 1))
            try handle.close()
            #expect(throws: MacQuotaError.invalidData) {
                try ClaudeQuotaReader.read(.claudeMax, home: home, now: now)
            }
        }
    }
}
