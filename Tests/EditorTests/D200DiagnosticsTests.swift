import Foundation
import Testing
@testable import ColaDeck

@MainActor
struct D200DiagnosticsTests {
    @MainActor private final class Clock {
        var now = Duration.zero
    }

    private let manager = FileManager.default

    private func withBase(_ body: @MainActor (URL) async throws -> Void) async throws {
        let base = manager.temporaryDirectory.appending(path: "D200Diagnostics-" + UUID().uuidString)
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        try await body(base)
    }

    private func folder(_ base: URL) -> URL { base.appending(path: "ColaDeck/D200Diagnostics") }

    private func files(_ base: URL) -> [URL] {
        (try? manager.contentsOfDirectory(at: folder(base), includingPropertiesForKeys: nil)) ?? []
    }

    private func stored(_ base: URL) throws -> String {
        try files(base).map { try String(contentsOf: $0, encoding: .utf8) }.joined()
    }

    private func permissions(_ url: URL) throws -> Int? {
        (try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func batch(_ count: Int, starting: Bool = false) -> [D200Line] {
        (0..<count).map { D200Line(milliseconds: $0, event: starting && $0 == 0 ? .start : .send, value: $0) }
    }

    // MARK: Collecting

    @Test func nothingIsRecordedOrCreatedBeforeStart() async throws {
        try await withBase { base in
            let log = D200Diagnostics(base: base)
            log.record(.usbOpen, 1)
            log.record(.keySummary)
            log.markStall()
            await log.settle()
            #expect(!log.isCollecting && log.preview.isEmpty && log.notice == nil)
            #expect(!manager.fileExists(atPath: base.appending(path: "ColaDeck").path))
        }
    }

    @Test func linesHaveRelativeTimeChannelAndBoundedNumber() async throws {
        try await withBase { base in
            let clock = Clock()
            clock.now = .seconds(5000)
            let log = D200Diagnostics(base: base, now: { clock.now })
            log.start()
            clock.now += .milliseconds(1005)
            log.record(.usbOpen, -536_870_203)
            log.record(.queue, .max)
            log.markStall()
            log.stop()
            log.record(.send, 1)
            await log.settle()
            let expected = ["0.000 user start 0", "1.005 usb usbOpen -536870203", "1.005 link queue 2147483647",
                            "1.005 user mark 0", "1.005 user stop 0"]
            #expect(log.preview == expected.joined(separator: "\n"))
            let storedLog = try stored(base)
            #expect(storedLog == log.preview + "\n")
        }
    }

    @Test func keysAreOnlyCountedPerInterval() async throws {
        try await withBase { base in
            let clock = Clock()
            let log = D200Diagnostics(base: base, now: { clock.now })
            log.start()
            for key in [3, 7, 11] {
                clock.now += .milliseconds(20_123)
                log.record(.keySummary, key)
            }
            await log.settle()
            #expect(log.preview == "0.000 user start 0")
            log.summarizeKeys()
            log.summarizeKeys()
            await log.settle()
            #expect(log.preview == "0.000 user start 0\n60.000 key keySummary 3")
            log.stop()
            await log.settle()
        }
    }

    @Test func collectionEndsByTimerAndByLateRecord() async throws {
        try await withBase { base in
            let short = D200Diagnostics(base: base, duration: .milliseconds(20))
            short.start()
            for _ in 0..<200 where short.isCollecting { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!short.isCollecting)
            await short.settle()

            let clock = Clock()
            let late = D200Diagnostics(base: base, now: { clock.now })
            late.start()
            clock.now = .seconds(30 * 60)
            late.record(.send, 77)
            #expect(!late.isCollecting)
            await late.settle()
            #expect(late.preview.hasSuffix("1800.000 user stop 0") && !late.preview.contains("send"))
        }
    }

    @Test func burstIsBoundedAndCountsDrops() async throws {
        try await withBase { base in
            let clock = Clock()
            let log = D200Diagnostics(base: base, now: { clock.now })
            log.start()
            // Nothing is written until this test suspends. The start line takes one place.
            for _ in 0..<(D200Diagnostics.pendingLimit + 9) { log.record(.send) }
            log.stop()
            await log.settle()
            let lines = try stored(base).split(separator: "\n")
            #expect(lines.count == D200Diagnostics.pendingLimit + 2)
            #expect(lines.suffix(2) == ["0.000 link dropped 10", "0.000 user stop 0"])
        }
    }

    // MARK: Reload, copy, save and clear

    @Test func reloadShowsOldLinesWithoutStarting() async throws {
        try await withBase { base in
            let first = D200Diagnostics(base: base)
            first.start()
            first.record(.unplug)
            await first.settle()
            let preview = first.preview

            // As after a crash: no stop line, half a line, and text that was never written by the app.
            let file = try #require(files(base).first)
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("secret text here now\n12.3".utf8))
            try handle.close()

            let second = D200Diagnostics(base: base)
            await second.settle()
            #expect(!second.isCollecting && second.preview == preview && !preview.isEmpty)
            first.stop()
            await first.settle()
        }
    }

    @Test func copyAndSaveOnlyOnRequest() async throws {
        try await withBase { base in
            let log = D200Diagnostics(base: base)
            log.start()
            log.record(.timeout, 3)
            let target = base.appending(path: "export.txt")
            log.save(to: target)
            await log.settle()
            let exported = try String(contentsOf: target, encoding: .utf8)
            #expect(exported == log.preview + "\n")
            #expect(log.notice?.kind == .success)

            var copied: [String] = []
            log.copy(with: DiagnosticCopier { copied.append($0); return true })
            #expect(copied == [log.preview])
            log.copy(with: DiagnosticCopier { _ in false })
            #expect(log.notice?.kind == .failure)

            log.save(to: base.appending(path: "missing/export.txt"))
            await log.settle()
            #expect(log.notice?.kind == .failure && log.isCollecting)
            log.stop()
            await log.settle()
        }
    }

    @Test func clearDiscardsPendingAndRunningWrites() async throws {
        try await withBase { base in
            let log = D200Diagnostics(base: base)
            log.start()
            for round in 0..<20 {
                for _ in 0..<50 { log.record(.send, 41) }
                if round.isMultiple(of: 2) { await Task.yield() }
            }
            log.clear()
            #expect(!log.isCollecting && log.preview.isEmpty)
            await log.settle()
            #expect(files(base).isEmpty && log.preview.isEmpty)

            // A collection started right after clearing is kept, and only that one.
            log.start()
            log.record(.send, 41)
            log.clear()
            log.start()
            log.record(.receive, 42)
            log.stop()
            await log.settle()
            let text = try stored(base)
            #expect(text.contains("receive 42") && !text.contains("send 41"))
        }
    }

    // MARK: Storage

    @Test func storageIsPrivateAndNotBackedUp() async throws {
        try await withBase { base in
            let store = D200DiagnosticStore(base: base)
            try await store.append(batch(3, starting: true))
            let folderMode = try permissions(folder(base))
            #expect(folderMode == 0o700)
            let file = try #require(files(base).first)
            let fileMode = try permissions(file)
            #expect(fileMode == 0o600)
            let excludedFromBackup = try folder(base).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            #expect(excludedFromBackup == true)
        }
    }

    @Test func rollingKeepsTheNewestWithinTheLimit() async throws {
        try await withBase { base in
            let limits = D200DiagnosticStore.Limits(segment: 1000, total: 3000)
            let store = D200DiagnosticStore(base: base, limits: limits)
            for value in 0..<200 {
                try await store.append([D200Line(milliseconds: value, event: .send, value: value)])
                let size = try files(base).reduce(0) { try $0 + Data(contentsOf: $1).count }
                #expect(size <= 3000)
            }
            #expect(files(base).count > 1)
            let lines = try await store.maintain(last: .max)
            #expect(lines.last == "0.199 link send 199" && lines.count < 200)
            let lastTwo = try await store.maintain(last: 2)
            #expect(lastTwo == Array(lines.suffix(2)))
        }
    }

    @Test func launchRemovesFilesOlderThanSevenDays() async throws {
        try await withBase { base in
            let store = D200DiagnosticStore(base: base)
            try await store.append(batch(2, starting: true))
            let old = try #require(files(base).first)
            try await store.append(batch(2, starting: true))
            #expect(files(base).count == 2)
            let date = Date(timeIntervalSinceNow: -8 * 24 * 60 * 60)
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: old.path)
            await D200Diagnostics(base: base).settle()
            #expect(files(base).count == 1 && !manager.fileExists(atPath: old.path))
        }
    }

    @Test func linksAreNeverFollowed() async throws {
        try await withBase { base in
            let outside = base.appending(path: "outside")
            try manager.createDirectory(at: outside, withIntermediateDirectories: true)
            let victim = outside.appending(path: "1.log")
            try Data("0.000 user mark 5\n".utf8).write(to: victim)

            // A link in place of a file is removed itself.
            try manager.createDirectory(at: folder(base), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: folder(base).appending(path: "1.log"), withDestinationURL: victim)
            let store = D200DiagnosticStore(base: base)
            let linesAfterClear = try await store.maintain(last: 10)
            #expect(linesAfterClear.isEmpty)
            #expect(files(base).isEmpty)

            // A link in place of the folder stops the collection.
            try manager.removeItem(at: folder(base))
            try manager.createSymbolicLink(at: folder(base), withDestinationURL: outside)
            let log = D200Diagnostics(base: base)
            log.start()
            log.record(.send)
            await log.settle()
            #expect(!log.isCollecting && log.preview.isEmpty && log.notice?.kind == .failure)
            log.clear()
            await log.settle()
            #expect(log.notice?.kind == .failure)
            let originalText = try String(contentsOf: victim, encoding: .utf8)
            #expect(originalText == "0.000 user mark 5\n")
            let outsideFiles = try manager.contentsOfDirectory(atPath: outside.path)
            #expect(outsideFiles == ["1.log"])
        }
    }

    @Test func onlyLinesOfThisFormatAreValid() {
        for event in D200Event.allCases {
            let text = D200Line(milliseconds: 61_007, event: event, value: .min).text
            #expect(D200Line.isValid(Substring(text)))
        }
        for text in ["", "0.000 user mark", "0.000 usb mark 0", "0.000 user hello 0", "0.000 user mark x",
                     "0.000 user mark 99999999999", "0.0 user mark 0", "a.000 user mark 0", "0.000 user mark 0 x",
                     "0.000 user mark +1"] {
            #expect(!D200Line.isValid(Substring(text)))
        }
    }
}
