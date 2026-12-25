import DeckCore
import Foundation
import XCTest

/// Usage records in full state rows. All data is synthetic.
final class HAQuotaWireTests: XCTestCase {
    private static let reference = String(repeating: "0a", count: 32)
    private static let sampleID = "12345678-90ab-4cde-8f01-234567890abc"
    private static let claudeMax = "sensor.coladeck_claude_max"
    private static let codex = "sensor.coladeck_codex"
    /// 2024-01-02T03:04:05Z
    private static let base = 1_704_164_645

    private static let session = window("session", "300", used: "12.5", reset: #""2024-01-02T05:00:00Z""#)
    private static let weekly = window("weekly_all", "10080", used: "40")

    private static func window(_ kind: String, _ minutes: String, used: String = "1", reset: String = "null") -> String {
        #"{"limit_kind":"\#(kind)","window_minutes":\#(minutes),"used_percent":\#(used),"reset_at":\#(reset)}"#
    }

    /// Every argument but `id` is raw JSON.
    private func sample(
        source: String = #""server.claude_observer""#, ref: String = "\"\(reference)\"",
        id: String = sampleID, measured: String = #""2024-01-02T03:04:05.678Z""#,
        basis: String = #""observer_captured""#, windows: String = "[\(session),\(weekly)]"
    ) -> String {
        """
        {"source":\(source),"account_ref":\(ref),"sample_id":"\(id)","measured_at":\(measured),
         "time_basis":\(basis),"windows":\(windows)}
        """
    }

    private func codexSample(windows: String) -> String {
        sample(source: #""server.openclaw_codex""#, basis: #""sdk_first_received""#, windows: windows)
    }

    private func attributes(
        version: String = "1", revision: String = "7", sample: String = "null", attempt: String = "null"
    ) -> String {
        #"{"schema_version":\#(version),"revision":\#(revision),"sample":\#(sample),"last_attempt":\#(attempt)}"#
    }

    private func row(_ attributes: String, of id: String = claudeMax, state: String = "7", updated: Int = 5) -> String {
        """
        {"entity_id":"\(id)","state":"\(state)","last_updated":"2024-01-02T03:04:0\(updated)Z",
         "attributes":\(attributes)}
        """
    }

    private func snapshot(_ rows: [String]) throws -> [HAEntity] {
        let list = rows.joined(separator: ",")
        let json = #"{"id":2,"type":"result","success":true,"result":[\#(list)]}"#
        guard case .snapshot(2, let entities) = try HAIncoming.parse(Data(json.utf8)) else {
            throw HAWireError.malformedFrame
        }
        return entities
    }

    private func event(_ row: String, id: String) throws -> HAEntity {
        let json = """
        {"id":1,"type":"event","event":{"event_type":"state_changed","data":{
          "entity_id":"\(id)","old_state":null,"new_state":\(row)}}}
        """
        guard case .changed(1, id, let entity?) = try HAIncoming.parse(Data(json.utf8)) else {
            throw HAWireError.malformedFrame
        }
        return entity
    }

    /// Reads the row from both frame types, which must agree. The entity itself must always survive.
    private func decoded(
        _ attributes: String, of id: String = claudeMax, state: String = "7",
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> HAQuotaRecord? {
        let json = row(attributes, of: id, state: state)
        let entity = try event(json, id: id)
        XCTAssertEqual(try snapshot([json]), [entity], file: file, line: line)
        XCTAssertEqual(entity.id, id, file: file, line: line)
        XCTAssertEqual(entity.state, state, file: file, line: line)
        return entity.quota
    }

    private func assertRejected(
        _ attributes: String, of id: String = claudeMax, state: String = "7",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let quota = try decoded(attributes, of: id, state: state, file: file, line: line)
        XCTAssertNil(quota, attributes, file: file, line: line)
    }

    // MARK: Valid records

    func testEntityIDs() {
        XCTAssertEqual(HAQuotaRecord.entityID(for: .claudeMax), "sensor.coladeck_claude_max")
        XCTAssertEqual(HAQuotaRecord.entityID(for: .claudePro), "sensor.coladeck_claude_pro")
        XCTAssertEqual(HAQuotaRecord.entityID(for: .codex), "sensor.coladeck_codex")
        XCTAssertNil(HAQuotaRecord.entityID(for: .all))
    }

    func testClaudeRecord() throws {
        let expected = HAQuotaRecord(
            revision: 7,
            sample: HAQuotaSample(
                accountRef: Self.reference, sampleID: try XCTUnwrap(UUID(uuidString: Self.sampleID)),
                measuredAt: Date(timeIntervalSince1970: Double(Self.base * 1000 + 678) / 1000),
                windows: [
                    HAQuotaWindow(minutes: 300, usedPercent: 12.5, resetAt: Date(timeIntervalSince1970: 1_704_171_600)),
                    HAQuotaWindow(minutes: 10_080, usedPercent: 40, resetAt: nil),
                ]),
            lastAttempt: HAQuotaAttempt(attemptedAt: Date(timeIntervalSince1970: Double(Self.base + 1)),
                                        error: "rate_limited"))
        let attempt = #"{"attempted_at":"2024-01-02T03:04:06+00:00","error":"rate_limited"}"#
        for id in [Self.claudeMax, "sensor.coladeck_claude_pro"] {
            // Windows are sorted, whatever their order in the payload.
            for windows in ["[\(Self.session),\(Self.weekly)]", "[\(Self.weekly),\(Self.session)]"] {
                let json = attributes(sample: sample(windows: windows), attempt: attempt)
                XCTAssertEqual(try decoded(json, of: id), expected)
            }
        }
    }

    func testCodexKeepsActualDurations() throws {
        let windows = "[\(Self.window("codex", "10080", used: "100")),\(Self.window("codex", "299", used: "0"))]"
        let quota = try XCTUnwrap(try decoded(attributes(sample: codexSample(windows: windows)), of: Self.codex))
        XCTAssertEqual(quota.sample?.windows, [
            HAQuotaWindow(minutes: 299, usedPercent: 0, resetAt: nil),
            HAQuotaWindow(minutes: 10_080, usedPercent: 100, resetAt: nil),
        ])
    }

    func testNullsAreValid() throws {
        XCTAssertEqual(try decoded(attributes(revision: "0"), state: "0"),
                       HAQuotaRecord(revision: 0, sample: nil, lastAttempt: nil))
        let attempt = #"{"attempted_at":"2024-01-02T03:04:05.250Z","error":null}"#
        XCTAssertEqual(try decoded(attributes(attempt: attempt)), HAQuotaRecord(
            revision: 7, sample: nil,
            lastAttempt: HAQuotaAttempt(attemptedAt: Date(timeIntervalSince1970: Double(Self.base) + 0.25), error: nil)))
    }

    /// JSON does not tell 1 from 1.0.
    func testIntegralDecimalsAreIntegers() throws {
        let windows = "[\(Self.window("session", "300.0", used: "5.0"))]"
        let quota = try decoded(attributes(version: "1.0", revision: "7.0", sample: sample(windows: windows)))
        XCTAssertEqual(quota?.revision, 7)
        XCTAssertEqual(quota?.sample?.windows, [HAQuotaWindow(minutes: 300, usedPercent: 5, resetAt: nil)])
    }

    /// The same instant read on the Mac is a whole number of milliseconds divided once.
    func testMillisecondsAreExact() throws {
        for milliseconds in [0, 1, 7, 123, 499, 678, 999] {
            let text = String(format: "\"2024-01-02T03:04:05.%03d+00:00\"", milliseconds)
            let quota = try decoded(attributes(sample: sample(measured: text)))
            XCTAssertEqual(quota?.sample?.measuredAt,
                           Date(timeIntervalSince1970: Double(Self.base * 1000 + milliseconds) / 1000), text)
        }
    }

    /// Whether a time is plausible is for the policy to decide.
    func testFutureTimeIsPassedOn() throws {
        let quota = try decoded(attributes(sample: sample(measured: #""2999-01-01T00:00:00.000Z""#)))
        XCTAssertEqual(quota?.sample?.measuredAt, Date(timeIntervalSince1970: 32_472_144_000))
    }

    // MARK: Rejected records

    func testOnlyTheThreeEntitiesHaveRecords() throws {
        let json = attributes(sample: sample())
        XCTAssertNotNil(try decoded(json))
        for id in ["sensor.coladeck_claude", "sensor.coladeck_claude_max_2", "sensor.coladeck_all",
                   "binary_sensor.coladeck_claude_max", "sensor.other"] {
            try assertRejected(json, of: id)
        }
    }

    func testRevisionAndVersion() throws {
        for version in ["0", "2", "1.5", "true", "\"1\"", "null", "[]"] {
            try assertRejected(attributes(version: version))
        }
        for revision in ["8", "7.5", "true", "\"7\"", "null", "99999999999999999999"] {
            try assertRejected(attributes(revision: revision))
        }
        for state in ["07", "+7", "7.0", " 7", "", "unknown", "unavailable"] {
            try assertRejected(attributes(), state: state)
        }
        try assertRejected(attributes(revision: "-1"), state: "-1")
        try assertRejected(attributes(revision: "true"), state: "1")
    }

    func testMissingFieldsAreNotNull() throws {
        for json in [
            "null", "{}", "[]",
            #"{"revision":7,"sample":null,"last_attempt":null}"#,
            #"{"schema_version":1,"sample":null,"last_attempt":null}"#,
            #"{"schema_version":1,"revision":7,"last_attempt":null}"#,
            #"{"schema_version":1,"revision":7,"sample":null}"#,
            attributes(sample: "{}"), attributes(sample: "false"), attributes(attempt: "{}"),
        ] {
            try assertRejected(json)
        }
        let valid = sample()
        for key in ["source", "account_ref", "sample_id", "measured_at", "time_basis", "windows"] {
            try assertRejected(attributes(sample: valid.replacingOccurrences(of: "\"\(key)\"", with: "\"x\"")))
        }
        for key in ["limit_kind", "window_minutes", "used_percent", "reset_at"] {
            let window = Self.session.replacingOccurrences(of: "\"\(key)\"", with: "\"x\"")
            try assertRejected(attributes(sample: sample(windows: "[\(window)]")))
        }
    }

    func testSourceMustMatchEntity() throws {
        let codex = codexSample(windows: "[\(Self.window("codex", "300"))]")
        XCTAssertNotNil(try decoded(attributes(sample: codex), of: Self.codex))
        try assertRejected(attributes(sample: codex))
        try assertRejected(attributes(sample: sample()), of: Self.codex)
        for source in ["\"server.other\"", "\"\"", "null", "1"] {
            try assertRejected(attributes(sample: sample(source: source)))
        }
        for basis in ["\"reported\"", "null", "true"] {
            try assertRejected(attributes(sample: sample(basis: basis)))
        }
    }

    /// Each basis is valid on its own, but only for its own source.
    func testTimeBasisMustMatchSource() throws {
        let windows = "[\(Self.window("codex", "300"))]"
        XCTAssertNotNil(try decoded(attributes(sample: sample())))
        XCTAssertNotNil(try decoded(attributes(sample: codexSample(windows: windows)), of: Self.codex))
        try assertRejected(attributes(sample: sample(basis: #""sdk_first_received""#)))
        try assertRejected(attributes(sample: sample(
            source: #""server.openclaw_codex""#, basis: #""observer_captured""#, windows: windows)), of: Self.codex)
    }

    func testIdentifiers() throws {
        let short = String(Self.reference.dropLast())
        for ref in ["", short, short + "A", short + "g", short + " ", short + "é", Self.reference + "0"] {
            try assertRejected(attributes(sample: sample(ref: "\"\(ref)\"")))
        }
        try assertRejected(attributes(sample: sample(ref: "null")))

        XCTAssertNotNil(try decoded(attributes(sample: sample(id: Self.sampleID.uppercased()))))
        for id in ["", "1", String(Self.sampleID.dropLast()), Self.sampleID + "0", "{\(Self.sampleID)}",
                   Self.sampleID + #"\u0000x"#, Self.sampleID.replacingOccurrences(of: "-", with: "")] {
            try assertRejected(attributes(sample: sample(id: id)))
        }
    }

    func testTimestamps() throws {
        for time in ["2024-01-02T03:04:05Z", "2024-01-02T03:04:05.67Z", "2024-01-02T03:04:05.678901Z",
                     "2024-01-02T03:04:05.678", "2024-01-02T03:04:05.678+09:00", "2024-01-02T03:04:05.678-00:00",
                     "2024-02-30T03:04:05.678Z", "2024-01-02 03:04:05.678Z", ""] {
            try assertRejected(attributes(sample: sample(measured: "\"\(time)\"")))
        }
        for time in ["1704164645678", "1704164645.678", "null", "true"] {
            try assertRejected(attributes(sample: sample(measured: time)))
        }
        for time in ["\"2024-01-02T03:04:05\"", "\"2024-01-02T03:04:05+09:00\"", "\"soon\"", "1704164645"] {
            let window = Self.window("session", "300", reset: time)
            try assertRejected(attributes(sample: sample(windows: "[\(window)]")))
            try assertRejected(attributes(attempt: #"{"attempted_at":\#(time),"error":null}"#))
        }
        try assertRejected(attributes(attempt: #"{"attempted_at":null,"error":null}"#))
    }

    /// One bad window rejects the sample, even beside a valid one.
    func testClaudeWindows() throws {
        for window in [
            Self.window("session", "10080"), Self.window("weekly_all", "300"), Self.window("codex", "60"),
            Self.window("weekly_opus", "10080"), Self.window("weekly_all", "true"),
            Self.window("weekly_all", "\"10080\""), Self.window("weekly_all", "10080.5"),
            Self.window("weekly_all", "10080", used: "-0.1"), Self.window("weekly_all", "10080", used: "100.1"),
            Self.window("weekly_all", "10080", used: "true"), Self.window("weekly_all", "10080", used: "\"5\""),
            Self.window("weekly_all", "10080", used: "null"), Self.window("weekly_all", "10080", used: "1e999"),
            Self.session, "null", "{}",
        ] {
            try assertRejected(attributes(sample: sample(windows: "[\(Self.session),\(window)]")))
        }
        for windows in ["[]", "null", "{}", Self.session] {
            try assertRejected(attributes(sample: sample(windows: windows)))
        }
    }

    func testCodexWindows() throws {
        let first = Self.window("codex", "300")
        for window in [first, Self.window("codex", "0"), Self.window("codex", "-300"),
                       Self.window("codex", "99999999999999999999"), Self.window("session", "300"),
                       Self.window("weekly_all", "10080")] {
            try assertRejected(attributes(sample: codexSample(windows: "[\(first),\(window)]")), of: Self.codex)
        }
    }

    func testStatusCodes() throws {
        func attempt(_ error: String) -> String {
            attributes(attempt: #"{"attempted_at":"2024-01-02T03:04:05Z","error":\#(error)}"#)
        }
        for code in ["timeout", "HTTP-429", "auth.expired_2", String(repeating: "a", count: 64)] {
            XCTAssertEqual(try decoded(attempt("\"\(code)\""))?.lastAttempt?.error, code)
        }
        for code in ["\"\"", "\"not a code\"", "\"https://example.invalid\"", "\"오류\"", "429", "true", "{}",
                     "\"\(String(repeating: "a", count: 65))\""] {
            try assertRejected(attempt(code))
        }
    }

    // MARK: Isolation and privacy

    func testInvalidRecordKeepsSiblings() throws {
        let entities = try snapshot([
            row(attributes(sample: "{\"windows\":[9]}")),
            row(attributes(sample: sample()), of: "sensor.coladeck_claude_pro"),
            #"{"entity_id":"light.a","state":"on"}"#,
        ])
        XCTAssertEqual(entities.map(\.id), [Self.claudeMax, "sensor.coladeck_claude_pro", "light.a"])
        XCTAssertNil(entities[0].quota)
        XCTAssertNotNil(entities[1].quota?.sample)
        XCTAssertNil(entities[2].quota)
    }

    /// Rows are complete, so an earlier sample never outlives the row it came with.
    func testSampleIsNeverCarriedForward() throws {
        let missing = #"{"schema_version":1,"revision":8,"last_attempt":null}"#
        let cases: [(String, HAQuotaRecord?)] = [
            (attributes(revision: "8"), HAQuotaRecord(revision: 8, sample: nil, lastAttempt: nil)),
            (missing, nil),
        ]
        for (json, expected) in cases {
            var index = HAIndex()
            index.beginSnapshot()
            index.finishSnapshot(try snapshot([row(attributes(sample: sample()))]))
            XCTAssertNotNil(index.rows[Self.claudeMax]?.quota?.sample)
            let next = try event(row(json, state: "8", updated: 6), id: Self.claudeMax)
            XCTAssertTrue(index.update(Self.claudeMax, entity: next))
            XCTAssertEqual(index.rows[Self.claudeMax]?.quota, expected)
        }
    }

    func testQuotaCountsAsContent() throws {
        let old = try event(row(attributes(sample: sample())), id: Self.claudeMax)
        let new = try event(row(attributes()), id: Self.claudeMax)
        XCTAssertFalse(old.hasSameContent(as: new))
    }

    func testIdentifiersAreNotPrinted() throws {
        let json = attributes(sample: sample()).replacingOccurrences(
            of: #""schema_version""#, with: #""email":"PRIVATE_MARKER","schema_version""#)
        let entity = try event(row(json), id: Self.claudeMax)
        XCTAssertNotNil(entity.quota?.sample)
        var dumped = ""
        dump(entity, to: &dumped)
        for text in [String(describing: entity), String(reflecting: entity), dumped] {
            XCTAssertTrue(text.contains("measuredAt"))
            XCTAssertFalse(text.contains(Self.reference))
            XCTAssertFalse(text.lowercased().contains(Self.sampleID))
            XCTAssertFalse(text.contains("PRIVATE_MARKER"))
        }
    }
}
