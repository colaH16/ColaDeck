import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// All values are synthetic, and the defaults are isolated. Nothing here reads files, processes or a server.
@MainActor
struct QuotaSourcesTests {
    private static let accounts: [QuotaTarget] = [.claudeMax, .claudePro, .codex]

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let server = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private let otherServer = UUID(uuidString: "99999999-2222-4333-8444-555555555555")!

    private func using(_ check: (UserDefaults) throws -> Void) throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try check(defaults)
    }

    /// `age` is how many seconds ago the usage was measured.
    private func mac(
        _ used: Double = 20, age: TimeInterval = 60, identity: String = "synthetic-mac",
        account: MacQuotaAccount = .claudeMax, error: MacQuotaError? = nil, loading: Bool = false
    ) -> QuotaReading {
        let sample = MacQuotaSample(
            account: account, identity: identity, measuredAt: now.addingTimeInterval(-age),
            windows: [MacQuotaWindow(minutes: 300, usedPercent: used, resetAt: now.addingTimeInterval(3600))]
        )
        return QuotaReading(sample: sample, error: error, loading: loading)
    }

    private func ha(
        _ used: Double = 40, age: TimeInterval = 120, ref: String = "synthetic-ref",
        error: String? = nil, windows: [HAQuotaWindow]? = nil
    ) -> HAQuotaRecord {
        let sample = HAQuotaSample(
            accountRef: ref, sampleID: UUID(uuidString: "AAAAAAAA-2222-4333-8444-555555555555")!,
            measuredAt: now.addingTimeInterval(-age),
            windows: windows
                ?? [HAQuotaWindow(minutes: 300, usedPercent: used, resetAt: now.addingTimeInterval(3600))]
        )
        return HAQuotaRecord(revision: 1, sample: sample, lastAttempt: HAQuotaAttempt(attemptedAt: now, error: error))
    }

    private func evaluate(
        _ preferences: QuotaPreferences, _ mac: QuotaReading, _ ha: HAQuotaRecord?,
        target: QuotaTarget = .claudeMax, server: UUID?
    ) -> QuotaStatus {
        preferences.evaluate(target, mac: mac, ha: ha, serverID: server, now: now)
    }

    /// Automatic with a confirmed pair for Claude Max.
    private func paired(_ defaults: UserDefaults) throws -> QuotaPreferences {
        let preferences = QuotaPreferences(defaults: defaults)
        preferences.select(.automatic, for: .claudeMax)
        let confirmed = preferences.confirm(.claudeMax, mac: mac(), ha: ha(), serverID: server)
        try #require(confirmed)
        return preferences
    }

    private func used(_ status: QuotaStatus) -> Double? { status.selected.sample?.windows.first?.usedPercent }

    private func expectBlocked(_ status: QuotaStatus, _ message: String, line: Int = #line) {
        #expect(status.effective == nil && status.selected.sample == nil, "line \(line)")
        #expect(status.message == message, "line \(line)")
    }

    // MARK: - Choice

    @Test func defaultsToTheUnchangedMacReading() throws {
        try using { defaults in
            let preferences = QuotaPreferences(defaults: defaults)
            for target in QuotaTarget.allCases {
                #expect(preferences.source(target) == .mac && !preferences.hasPair(target))
            }
            for reading in [QuotaReading(), mac(age: -600), mac(error: .timedOut, loading: true)] {
                let status = evaluate(preferences, reading, ha(), server: server)
                #expect(status.selected == reading && status.mac == reading)
                #expect(status.effective == .mac && status.message == nil && !status.paired)
            }
            #expect(defaults.object(forKey: QuotaPreferences.key) == nil)
        }
    }

    @Test func choicesAreSeparateAndSurviveARelaunch() throws {
        try using { defaults in
            let preferences = QuotaPreferences(defaults: defaults)
            preferences.select(.ha, for: .claudePro)
            preferences.select(.automatic, for: .codex)
            preferences.select(.ha, for: .all)
            let restored = QuotaPreferences(defaults: defaults)
            let sources = Self.accounts.map { restored.source($0) }
            #expect(sources == [.mac, .ha, .automatic])
            #expect(restored.source(.all) == .mac)
            restored.select(.mac, for: .claudePro)
            restored.select(.mac, for: .codex)
            #expect(defaults.object(forKey: QuotaPreferences.key) == nil)
        }
    }

    @Test func homeAssistantAloneNeverFallsBackToTheMac() throws {
        try using { defaults in
            let preferences = QuotaPreferences(defaults: defaults)
            preferences.select(.ha, for: .claudeMax)
            let status = evaluate(preferences, mac(age: 0), ha(age: 500), server: server)
            #expect(used(status) == 40 && status.effective == .ha && status.message == nil)

            // A wrong account on the Mac says nothing about the server's account.
            let other = evaluate(preferences, QuotaReading(error: .wrongAccount), ha(), server: server)
            #expect(used(other) == 40)

            let offline = evaluate(preferences, mac(), nil, server: server)
            #expect(offline.selected == QuotaReading(error: .unavailable) && offline.effective == .ha)
            #expect(offline.message == "HA 확인 필요")

            let empty = HAQuotaRecord(revision: 1, sample: nil, lastAttempt: nil)
            let unmeasured = evaluate(preferences, mac(), empty, server: server)
            #expect(unmeasured.selected == QuotaReading() && unmeasured.message == nil)
            #expect(evaluate(preferences, mac(), ha(), server: nil).selected.sample == nil)
        }
    }

    // MARK: - Confirmation

    @Test func automaticShowsNothingUntilConfirmed() throws {
        try using { defaults in
            let preferences = QuotaPreferences(defaults: defaults)
            preferences.select(.automatic, for: .claudeMax)
            let before = evaluate(preferences, mac(), ha(), server: server)
            expectBlocked(before, "계정 확인 필요")
            #expect(before.canConfirm && !before.paired)
            // Still visible to the settings for the comparison.
            #expect(before.mac.sample != nil && before.ha.sample != nil)

            let restored = QuotaPreferences(defaults: defaults)
            #expect(restored.source(.claudeMax) == .automatic)
            expectBlocked(evaluate(restored, mac(), ha(), server: server), "계정 확인 필요")
            expectBlocked(evaluate(restored, mac(), nil, server: server), "계정 확인 필요")
        }
    }

    @Test func confirmingKeepsTheChosenSource() throws {
        try using { defaults in
            let preferences = QuotaPreferences(defaults: defaults)
            #expect(evaluate(preferences, mac(), ha(), server: server).canConfirm)
            let confirmed = preferences.confirm(.claudeMax, mac: mac(), ha: ha(), serverID: server)
            #expect(confirmed && preferences.hasPair(.claudeMax) && preferences.source(.claudeMax) == .mac)
            let status = evaluate(preferences, mac(age: 900), ha(age: 0), server: server)
            #expect(status.paired && status.effective == .mac && used(status) == 20)
            #expect(!preferences.hasPair(.claudePro) && !preferences.hasPair(.codex))
        }
    }

    @Test func confirmingNeedsTwoCurrentSuccesses() throws {
        try using { defaults in
            let preferences = QuotaPreferences(defaults: defaults)
            let empty = HAQuotaRecord(revision: 1, sample: nil, lastAttempt: nil)
            let cases: [(QuotaReading, HAQuotaRecord?, UUID?)] = [
                (mac(), ha(), nil), (mac(), nil, server), (mac(), empty, server),
                (QuotaReading(), ha(), server), (mac(error: .timedOut), ha(), server),
                (mac(loading: true), ha(), server), (mac(account: .claudePro), ha(), server),
                (mac(identity: ""), ha(), server), (mac(), ha(ref: " "), server),
                (mac(), ha(error: "timeout"), server), (mac(), ha(error: "account_mismatch"), server),
                (mac(), ha(windows: []), server), (mac(20, age: 60), ha(40, age: 60), server)
            ]
            for (index, (mac, ha, server)) in cases.enumerated() {
                let status = evaluate(preferences, mac, ha, server: server)
                let confirmed = preferences.confirm(.claudeMax, mac: mac, ha: ha, serverID: server)
                #expect(!status.canConfirm && !confirmed, "case \(index)")
            }
            let all = preferences.confirm(.all, mac: mac(), ha: ha(), serverID: server)
            #expect(!all && !preferences.hasPair(.claudeMax))
            #expect(defaults.object(forKey: QuotaPreferences.key) == nil)
        }
    }

    @Test func savesOnlyOpaqueDigests() throws {
        try using { defaults in
            _ = try paired(defaults)
            let stored = try #require(defaults.dictionary(forKey: QuotaPreferences.key) as? [String: [String: String]])
            let row = try #require(stored["claudeMax"])
            #expect(stored.count == 1 && Set(row.keys) == ["source", "server", "mac", "ha"])
            let digests = ["server", "mac", "ha"].compactMap { row[$0] }
            #expect(row["source"] == "automatic" && Set(digests).count == 3)
            #expect(digests.allSatisfy { $0.count == 64 })
            let text = "\(stored)".lowercased()
            for secret in ["synthetic", server.uuidString.lowercased(), "aaaaaaaa-2222"] {
                #expect(!text.contains(secret))
            }
        }
    }

    @Test func readingsDoNotCarryTheServersPseudonym() throws {
        try using { defaults in
            let status = evaluate(QuotaPreferences(defaults: defaults), mac(), ha(), server: server)
            #expect(status.ha.sample != nil && !"\(status.ha)".contains("synthetic-ref"))
        }
    }

    @Test func digestsAreBoundToTheirAccountAndSide() throws {
        try using { defaults in
            _ = try paired(defaults)
            let stored = try #require(defaults.dictionary(forKey: QuotaPreferences.key) as? [String: [String: String]])
            let row = try #require(stored["claudeMax"])
            // The Mac's digest is bound by itself, even while no server is known.
            for known in [server, nil] {
                defaults.set(["claudePro": row], forKey: QuotaPreferences.key)
                let moved = QuotaPreferences(defaults: defaults)
                expectBlocked(evaluate(moved, mac(account: .claudePro), ha(), target: .claudePro, server: known),
                              "변경됨, 재확인")

                let swapped = row.merging(["mac": row["ha"]!, "ha": row["mac"]!]) { $1 }
                defaults.set(["claudeMax": swapped], forKey: QuotaPreferences.key)
                expectBlocked(evaluate(QuotaPreferences(defaults: defaults), mac(), ha(), server: known),
                              "변경됨, 재확인")

                let replaced = row.merging(["server": String(repeating: "a", count: 64)]) { $1 }
                defaults.set(["claudeMax": replaced], forKey: QuotaPreferences.key)
                expectBlocked(evaluate(QuotaPreferences(defaults: defaults), mac(), ha(), server: known),
                              "변경됨, 재확인")
            }
        }
    }

    @Test func damagedStorageConfirmsNothing() throws {
        try using { defaults in
            let digest = String(repeating: "a", count: 64)
            let damaged: [Any] = [
                "automatic", [1, 2], ["claudeMax": "automatic"],
                ["claudeMax": ["source": "newest", "server": digest, "mac": digest]],
                ["claudeMax": ["source": 1, "server": digest, "mac": digest, "ha": 5] as [String: Any]],
                ["claudeMax": ["server": digest, "mac": digest, "ha": String(repeating: "Z", count: 64)]],
                ["claudeMax": ["server": server.uuidString, "mac": digest, "ha": digest]],
                ["all": ["source": "ha", "server": digest, "mac": digest, "ha": digest]]
            ]
            for value in damaged {
                defaults.set(value, forKey: QuotaPreferences.key)
                let preferences = QuotaPreferences(defaults: defaults)
                for target in QuotaTarget.allCases {
                    #expect(preferences.source(target) == .mac && !preferences.hasPair(target))
                }
            }
            // A damaged confirmation does not lose the choice.
            for row in [["server": digest, "mac": "short", "ha": digest], ["mac": digest, "ha": digest]] {
                defaults.set(["claudeMax": row.merging(["source": "automatic"]) { $1 }], forKey: QuotaPreferences.key)
                let preferences = QuotaPreferences(defaults: defaults)
                #expect(preferences.source(.claudeMax) == .automatic && !preferences.hasPair(.claudeMax))
            }
        }
    }

    @Test func unlinkingReturnsToTheMac() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            preferences.unlink(.claudeMax)
            #expect(!preferences.hasPair(.claudeMax) && preferences.source(.claudeMax) == .mac)
            #expect(defaults.object(forKey: QuotaPreferences.key) == nil)
            preferences.select(.automatic, for: .claudeMax)
            expectBlocked(evaluate(preferences, mac(), ha(), server: server), "계정 확인 필요")
        }
    }

    // MARK: - Newest

    @Test func newestWholeSampleWins() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            let local = evaluate(preferences, mac(age: 60), ha(age: 120), server: server)
            #expect(local.effective == .mac && local.selected == local.mac && local.message == nil)

            // The attempt is always newer than both samples and must not count.
            let weekly = [HAQuotaWindow(minutes: 10080, usedPercent: 70, resetAt: nil)]
            let remote = evaluate(preferences, mac(age: 60), ha(age: 30, windows: weekly), server: server)
            #expect(remote.effective == .ha && remote.selected == remote.ha)
            #expect(remote.selected.sample?.windows.map(\.minutes) == [10080])
        }
    }

    @Test func sameMeasurementPrefersTheMac() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            // The digests of both sources differ, and text dates are not exact.
            for age in [60, 60.0004, 59.9996] {
                let status = evaluate(preferences, mac(40, age: 60), ha(40, age: age), server: server)
                #expect(status.effective == .mac && status.message == nil && used(status) == 40)
            }
        }
    }

    @Test func differentValuesOfOneMomentPause() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            let shifted = [HAQuotaWindow(minutes: 300, usedPercent: 20, resetAt: now.addingTimeInterval(7200))]
            let longer = [HAQuotaWindow(minutes: 10080, usedPercent: 20, resetAt: now.addingTimeInterval(3600))]
            for record in [ha(40, age: 60), ha(age: 60, windows: shifted), ha(age: 60, windows: longer)] {
                let status = evaluate(preferences, mac(20, age: 60), record, server: server)
                expectBlocked(status, "측정값 충돌")
                #expect(status.paired && !status.canConfirm)
            }
            // The next measurement resolves it without another confirmation.
            #expect(used(evaluate(preferences, mac(20, age: 60), ha(40, age: 10), server: server)) == 40)
        }
    }

    @Test func measurementsFromTheFuturePause() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            let remote = evaluate(preferences, mac(), ha(age: -600), server: server)
            expectBlocked(remote, "측정 시각 오류")
            #expect(remote.ha == QuotaReading(error: .invalidData) && !remote.canConfirm && remote.paired)
            expectBlocked(evaluate(preferences, mac(age: -600), ha(), server: server), "측정 시각 오류")
            // Small clock differences are normal.
            #expect(evaluate(preferences, mac(), ha(age: -30), server: server).effective == .ha)
        }
    }

    @Test func malformedWindowsAreNotUsed() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            let one = HAQuotaWindow(minutes: 300, usedPercent: 10, resetAt: nil)
            let malformed: [[HAQuotaWindow]] = [
                [], [one, one], [HAQuotaWindow(minutes: 0, usedPercent: 10, resetAt: nil)],
                [HAQuotaWindow(minutes: 300, usedPercent: 101, resetAt: nil)],
                [HAQuotaWindow(minutes: 300, usedPercent: .nan, resetAt: nil)]
            ]
            for windows in malformed {
                let status = evaluate(preferences, mac(), ha(age: 0, windows: windows), server: server)
                #expect(status.ha == QuotaReading(error: .invalidData))
                #expect(status.effective == .mac && used(status) == 20 && status.paired)
            }
        }
    }

    // MARK: - Failures

    @Test func oneVerifiedSourceIsEnough() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            #expect(evaluate(preferences, mac(), nil, server: server).effective == .mac)
            for error in [MacQuotaError.unavailable, .timedOut, .signedOut, .notInstalled] {
                let status = evaluate(preferences, QuotaReading(error: error), ha(), server: server)
                #expect(status.effective == .ha && status.selected == status.ha && status.paired)
            }
            // The login is gone, so its old numbers do not count even if they are newer.
            let lost = evaluate(preferences, mac(age: 0, error: .signedOut), ha(), server: server)
            #expect(lost.effective == .ha && used(lost) == 40)

            let none = evaluate(preferences, QuotaReading(error: .timedOut, loading: true), nil, server: server)
            #expect(none.effective == nil && none.selected == QuotaReading(error: .timedOut, loading: true))
            #expect(none.message == nil && none.paired)
        }
    }

    @Test(arguments: [
        ("timeout", MacQuotaError.timedOut), ("rate_limited", MacQuotaError.rateLimited),
        ("synthetic_code", MacQuotaError.unavailable)
    ])
    func temporaryServerErrorKeepsTheMarkedSample(code: String, error: MacQuotaError) throws {
        try using { defaults in
            let preferences = try paired(defaults)
            let status = evaluate(preferences, mac(age: 60), ha(age: 30, error: code), server: server)
            #expect(status.effective == .ha && used(status) == 40)
            #expect(status.selected.error == error && status.paired)

            // A failed attempt does not make the older sample newer.
            let older = evaluate(preferences, mac(age: 60), ha(age: 90, error: code), server: server)
            #expect(older.effective == .mac && older.selected.error == nil)
        }
    }

    @Test(arguments: ["account_mismatch", "identity_unverified"])
    func uncertainServerAccountStopsUntilConfirmedAgain(code: String) throws {
        try using { defaults in
            let preferences = try paired(defaults)
            let status = evaluate(preferences, mac(), ha(error: code), server: server)
            expectBlocked(status, "계정 불일치")
            #expect(status.ha == QuotaReading(error: .wrongAccount) && !status.paired)

            // Recovery alone is not enough, not even after a relaunch.
            expectBlocked(evaluate(preferences, mac(), ha(), server: server), "변경됨, 재확인")
            expectBlocked(evaluate(QuotaPreferences(defaults: defaults), mac(), ha(), server: server), "계정 확인 필요")
            let confirmed = preferences.confirm(.claudeMax, mac: mac(), ha: ha(), serverID: server)
            #expect(confirmed && evaluate(preferences, mac(), ha(), server: server).effective == .mac)

            preferences.select(.ha, for: .claudeMax)
            #expect(evaluate(preferences, mac(), ha(error: code), server: server).selected.sample == nil)
        }
    }

    @Test func wrongMacAccountNeverExposesTheServer() throws {
        for reading in [QuotaReading(error: .wrongAccount), mac(account: .claudePro)] {
            try using { defaults in
                let preferences = try paired(defaults)
                let status = evaluate(preferences, reading, ha(age: 0), server: server)
                expectBlocked(status, "계정 불일치")
                #expect(!preferences.hasPair(.claudeMax) && preferences.source(.claudeMax) == .automatic)
            }
        }
    }

    // MARK: - Changes

    @Test func changedAccountStopsUntilConfirmedAgain() throws {
        let changes = [(mac(identity: "synthetic-new"), ha()), (mac(), ha(ref: "synthetic-new"))]
        for (local, remote) in changes {
            try using { defaults in
                let preferences = try paired(defaults)
                expectBlocked(evaluate(preferences, local, remote, server: server), "변경됨, 재확인")
                // Going back does not restore it.
                expectBlocked(evaluate(preferences, mac(), ha(), server: server), "변경됨, 재확인")
                #expect(!QuotaPreferences(defaults: defaults).hasPair(.claudeMax))

                let confirmed = preferences.confirm(.claudeMax, mac: local, ha: remote, serverID: server)
                #expect(confirmed && evaluate(preferences, local, remote, server: server).effective == .mac)
            }
        }
    }

    @Test func changeIsNoticedWhileAnotherSourceIsChosen() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            preferences.select(.mac, for: .claudeMax)
            let status = evaluate(preferences, mac(identity: "synthetic-new"), ha(), server: server)
            #expect(status.effective == .mac && used(status) == 20 && !status.paired && status.message == nil)
        }
    }

    @Test func changedServerStopsUntilConfirmedAgain() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            // Noticed even before either source has a value.
            let status = evaluate(preferences, QuotaReading(), nil, server: otherServer)
            expectBlocked(status, "변경됨, 재확인")
            expectBlocked(evaluate(preferences, mac(), ha(), server: server), "변경됨, 재확인")
        }
        try using { defaults in
            _ = try paired(defaults)
            let restored = QuotaPreferences(defaults: defaults)
            expectBlocked(evaluate(restored, mac(), nil, server: otherServer), "변경됨, 재확인")
            #expect(!restored.hasPair(.claudeMax))
        }
        try using { defaults in
            _ = try paired(defaults)
            // Also right after a launch, before either source has a value.
            let restored = QuotaPreferences(defaults: defaults)
            let status = evaluate(restored, QuotaReading(), nil, server: otherServer)
            expectBlocked(status, "변경됨, 재확인")
            #expect(!status.paired && !QuotaPreferences(defaults: defaults).hasPair(.claudeMax))
        }
        try using { defaults in
            _ = try paired(defaults)
            // The Mac's value shown while waiting does not vouch for whichever server comes next.
            let restored = QuotaPreferences(defaults: defaults)
            #expect(evaluate(restored, mac(), nil, server: nil).effective == .mac)
            expectBlocked(evaluate(restored, mac(), ha(), server: otherServer), "변경됨, 재확인")
        }
    }

    @Test func missingServerIsNotAChange() throws {
        try using { defaults in
            let preferences = try paired(defaults)
            // Connecting again briefly reports no server. A record without one is ignored.
            let status = evaluate(preferences, mac(age: 60), ha(age: 0), server: nil)
            #expect(status.effective == .mac && status.paired && !status.canConfirm)
            #expect(evaluate(preferences, mac(age: 60), ha(age: 0), server: server).effective == .ha)
            let changed = evaluate(preferences, mac(identity: "synthetic-new"), nil, server: nil)
            expectBlocked(changed, "변경됨, 재확인")
        }
    }

    @Test func relaunchVerifiesEachSourceAgain() throws {
        try using { defaults in
            _ = try paired(defaults)
            let restored = QuotaPreferences(defaults: defaults)
            let empty = evaluate(restored, QuotaReading(), nil, server: nil)
            #expect(empty.paired && empty.effective == nil && empty.selected.sample == nil)

            // The confirmed Mac account does not wait for a server. A record without one is still ignored.
            let waiting = evaluate(restored, mac(), ha(age: 0), server: nil)
            #expect(waiting.effective == .mac && waiting.selected == waiting.mac && waiting.message == nil)
            #expect(waiting.paired && !waiting.canConfirm && waiting.ha.sample == nil)

            #expect(evaluate(restored, mac(), nil, server: server).effective == .mac)
            #expect(evaluate(restored, QuotaReading(), ha(), server: server).effective == .ha)
        }
        for known in [server, nil] {
            try using { defaults in
                _ = try paired(defaults)
                let restored = QuotaPreferences(defaults: defaults)
                expectBlocked(evaluate(restored, mac(identity: "synthetic-new"), nil, server: known), "변경됨, 재확인")
                #expect(!QuotaPreferences(defaults: defaults).hasPair(.claudeMax))
            }
        }
    }

    @Test func messagesFitOnAKey() {
        for message in ["계정 불일치", "변경됨, 재확인", "계정 확인 필요", "측정 시각 오류", "측정값 충돌", "HA 확인 필요"] {
            #expect(QuotaPresentation.columns(message) <= QuotaPresentation.noteColumns)
        }
    }
}
