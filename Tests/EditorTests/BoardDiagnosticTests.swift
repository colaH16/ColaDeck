import Combine
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Synthetic failures only: no device, service or real pasteboard is used.
@MainActor
struct BoardDiagnosticTests {
    private final class Source {
        var result: Result<Board, any Error>
        init(_ result: Result<Board, any Error>) { self.result = result }
    }

    private struct Leaky: Error, CustomStringConvertible, LocalizedError {
        var description: String { "SECRET" }
        var errorDescription: String? { "SECRET" }
    }

    private let app = BoardDiagnostic.AppInfo(version: "1.2", build: "34", system: "macOS 15.1.0")
    private var board: Board { Board(first: [Tile(title: "예시", symbol: "star", colorIndex: 1)]) }

    private func failure(_ code: String) -> BoardMigrationFailure {
        BoardMigrationFailure(code: code, stage: "backup", sourceVersion: 3, backupVerified: false, location: nil)
    }

    private func diagnostic(_ error: any Error) -> BoardDiagnostic {
        BoardDiagnostic(error, date: Date(timeIntervalSince1970: 0),
                        zone: TimeZone(secondsFromGMT: 9 * 3600)!, app: app)
    }

    @Test func startupFailureBlocksKeysAndWrites() {
        // Never created, so any write would be visible.
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = Source(.failure(failure("backup-failed")))
        let model = EditorModel(store: BoardStore(url: folder.appending(path: "board.json")),
                                load: { try source.result.get() })
        #expect(model.isProtected)
        #expect(model.diagnostic?.code == "backup-failed")
        #expect(model.layout == Board(first: []))

        model.draft.title = "입력"
        model.saveDraft()
        model.addPage()
        model.setStart(model.page, locked: true)
        model.clearSelection()
        #expect(!model.isDirty && !model.canSave)
        #expect(!model.acceptDrop([model.dragPayload(for: 0)], at: 4))
        #expect(model.layout == Board(first: []))
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))

        var screen = DeviceScreen()
        for session in [ConsoleSession.unlocked, .locked] {
            screen.transition(to: session, board: model.layout)
            #expect(screen.entries.allSatisfy { $0 == nil })
            let moved = screen.press([0], board: model.layout)
            #expect(!moved)
        }
    }

    @Test func reloadFailureDropsBoardUntilRetrySucceeds() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let source = Source(.success(board))
        let model = EditorModel(store: BoardStore(url: folder.appending(path: "board.json")),
                                load: { try source.result.get() })
        model.draft.title = "입력"
        #expect(model.isDirty)

        var events: [String] = []
        let blocked = model.$diagnostic.dropFirst().sink { events.append($0 == nil ? "clear" : "block") }
        let layouts = model.$layout.dropFirst().sink { events.append($0 == Board(first: []) ? "empty" : "board") }
        defer { blocked.cancel(); layouts.cancel() }

        source.result = .failure(failure("first"))
        model.reload()
        #expect(events == ["block", "empty"])
        #expect(!model.isDirty)
        #expect(model.tile(at: 0) == nil)
        let first = try #require(model.diagnostic)

        source.result = .failure(failure("second"))
        model.reload()
        let second = try #require(model.diagnostic)
        #expect(second.id != first.id)
        #expect(second.code == "second")
        #expect(!second.summary.contains("first"))
        #expect(model.isProtected)

        events = []
        source.result = .success(board)
        model.reload()
        #expect(events == ["board", "clear"])
        #expect(!model.isProtected && model.diagnostic == nil)
        #expect(model.layout == board)
        #expect(!model.isDirty)
    }

    @Test(arguments: [2, 99]) func startupMigratesOrProtectsStoredFile(version: Int) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "board.json")
        let page = UUID().uuidString
        let key: [String: Any] = ["tile": ["title": "예시", "symbol": "star", "colorIndex": 1],
                                  "kind": "regular", "visible": true, "launchOBS": true]
        let slots: [Any] = [key] + [Any](repeating: NSNull(), count: 14)
        let stored: [String: Any] = ["pages": [page], "normalStart": page, "lockedStart": page,
                                     "panels": [["id": page, "slots": slots] as [String: Any]]]
        let original = try JSONSerialization.data(withJSONObject: ["version": version, "board": stored] as [String: Any])
        try original.write(to: url)

        let model = EditorModel(store: BoardStore(url: url))
        let after = try Data(contentsOf: url)
        if version == 2 {
            #expect(model.diagnostic == nil && !model.isProtected)
            #expect(model.slots[0]?.obs == .launch)
            #expect(!model.layout.usesCommonTiming)
            let file = try #require(JSONSerialization.jsonObject(with: after) as? [String: Any])
            #expect(file["version"] as? Int == BoardDiagnostic.targetVersion)
        } else {
            #expect(model.diagnostic != nil && model.isProtected)
            #expect(model.layout == Board(first: []))
            #expect(after == original)
        }
    }

    @Test func summaryListsSafeFacts() {
        let value = diagnostic(BoardMigrationFailure(code: "backup-failed", stage: "backup", sourceVersion: 3,
                                                     backupVerified: true, location: "panels[1].slots[4]"))
        for text in ["1970-01-01 09:00:00 UTC+09:00", "1.2 (빌드 34)", "macOS 15.1.0", "원본 v3 → 대상 v6",
                     "단계: backup", "코드: backup-failed", "panels[1].slots[4]", "원본 사본: 확인됨",
                     "보호 조치: 이 배치의 모든 키 동작과 배치 저장 중지"] {
            #expect(value.summary.contains(text), "\(text)")
        }
        #expect(diagnostic(failure("x")).summary.contains("원본 사본: 확인되지 않음"))
        let other = diagnostic(DeckError.unsupportedVersion(9))
        #expect(other.code == "unsupportedVersion")
        #expect(other.summary.contains("원본 v9"))
        #expect(other.summary.contains("원본 사본: 확인 정보 없음"))
    }

    @Test func summaryNeverIncludesRawErrorText() {
        let id = UUID().uuidString
        let errors: [any Error] = [
            Leaky(),
            DeckError.corruptData("SECRET /Users/example"),
            CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: "/Users/example/SECRET"]),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "SECRET")),
            BoardMigrationFailure(code: "/Users/example", stage: "SECRET 값", sourceVersion: 123_456,
                                  backupVerified: false, location: "slots[1] 거실 SECRET"),
            BoardMigrationFailure(code: id, stage: id, sourceVersion: nil, backupVerified: false, location: id)
        ]
        for error in errors {
            let text = diagnostic(error).summary
            for secret in ["SECRET", "/Users", "거실", "123456", id] {
                #expect(!text.contains(secret))
            }
        }
    }

    @Test func copyReportsResultAndUsesVisibleText() {
        let value = diagnostic(failure("backup-failed"))
        var copied: [String] = []
        let working = DiagnosticCopier { copied.append($0); return true }
        #expect(copied.isEmpty)
        #expect(working.copy(value) == .copied)
        #expect(copied == [value.summary])
        let broken = DiagnosticCopier { _ in false }
        #expect(broken.copy(value) == .failed)
        #expect(DiagnosticCopier.Outcome.copied.text != DiagnosticCopier.Outcome.failed.text)
    }
}
