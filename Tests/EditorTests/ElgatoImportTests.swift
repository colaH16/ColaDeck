import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Importing synthetic Elgato profiles into boards in a temporary folder.
@MainActor
struct ElgatoImportTests {
    private struct ReadFailure: LocalizedError {
        var errorDescription: String? { "프로필 형식이 올바르지 않습니다." }
    }

    // MARK: Fixtures

    private func using(_ check: @MainActor (EditorModel, BoardStore, URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        var board = Board(first: [Tile(title: "기존", symbol: "star", colorIndex: 1)])
        _ = try board.createFolder(name: "기존 폴더")
        try store.save(board)
        try await check(EditorModel(store: store), store, url)
    }

    /// Adds a page with a folder at 1, an unsupported key at 8, and at 15 a key that works only if row 2 is approved.
    nonisolated private static func append(to board: Board, approved: Set<Int>) throws -> Board {
        var next = board
        let page = try next.addPage()
        var link = Entry(tile: Tile(title: "폴더", symbol: "folder.fill", colorIndex: 0), kind: .folder)
        link.child = try next.createFolder(name: "기존 폴더")
        try next.set(link, at: 0, on: page)
        try next.set(Entry(tile: Tile(title: "미지원", symbol: "nosign", colorIndex: 0)), at: 7, on: page)
        var key = Entry(tile: Tile(title: "승인", symbol: "star", colorIndex: 0))
        if approved.contains(2) { key.action = .nextPage }
        try next.set(key, at: 14, on: page)
        return next
    }

    nonisolated private static var preview: ElgatoPreview {
        let rows: [ElgatoPreview.Row] = [
            .init(id: 0, location: "페이지 1 · 1번", title: "폴더", detail: "", status: .ready, canApprove: false),
            .init(id: 1, location: "페이지 1 · 8번", title: "미지원", detail: "지원하지 않는 동작", status: .unsupported,
                  canApprove: false),
            .init(id: 2, location: "페이지 1 · 15번", title: "승인", detail: "다음 페이지", status: .review, canApprove: true)
        ]
        return ElgatoPreview(rows: rows, pageCount: 1, folderCount: 1,
                             applying: { try append(to: $0, approved: $1) })
    }

    private func importPage(into model: EditorModel, expected: Board) -> Bool {
        model.applyElgatoImport(expected: expected) { try Self.append(to: $0, approved: []) }
    }

    /// Rejected before the import even runs.
    private func isRefused(by model: EditorModel, expected: Board) -> Bool {
        !model.applyElgatoImport(expected: expected) { _ in
            Issue.record("The import must not run")
            throw ReadFailure()
        }
    }

    private func makeSession(_ model: EditorModel) -> ElgatoSession {
        ElgatoSession(model: model, reader: ElgatoReader(
            list: { [ElgatoProfile(url: URL(filePath: "/synthetic/a"), name: "가")] },
            preview: { url in
                if url.lastPathComponent == "bad" { throw ReadFailure() }
                return Self.preview
            }
        ))
    }

    private let good = URL(filePath: "/synthetic/good")
    private let bad = URL(filePath: "/synthetic/bad")

    // MARK: Model

    @Test func importOnlyAppendsAndOpensTheNewPage() async throws {
        try await using { model, store, _ in
            let before = model.layout
            #expect(importPage(into: model, expected: before))
            let after = model.layout
            let persisted = try store.load()
            #expect(persisted == after)
            #expect(after.pages.count == before.pages.count + 1 && after.pages.starts(with: before.pages))
            #expect(after.folderIDs.count == 2, "Equal names are not merged")
            for id in before.pages + before.folderIDs { #expect(after.slots(id) == before.slots(id)) }
            #expect(after.normalStart == before.normalStart && after.lockedStart == before.lockedStart)
            #expect(model.page == after.pages.last && !model.canGoBack && model.status.kind == .success)
            #expect(model.slots[7]?.tile.title == "미지원" && model.slots[14]?.action == nil)
        }
    }

    @Test func importIsRejectedUnlessTheReviewedBoardCanBeSaved() async throws {
        try await using { model, store, url in
            let shown = model.layout
            let original = try Data(contentsOf: url)

            model.select(4)
            model.draft.title = "입력 중"
            model.select(0)
            #expect(model.hasUnsavedInput)
            #expect(isRefused(by: model, expected: shown))
            #expect(model.hasDraft(at: 4))
            model.select(4)
            model.revertDraft()

            model.activeProfile = .locked
            #expect(isRefused(by: model, expected: shown))
            #expect(model.status.kind == .warning)
            model.activeProfile = .normal
            #expect(try Data(contentsOf: url) == original)

            model.addPage()
            #expect(isRefused(by: model, expected: shown))
            #expect(model.status.kind == .warning)
            #expect(try store.load() == model.layout)
        }
    }

    @Test func importNeverOverwritesAnotherWriter() async throws {
        try await using { model, store, _ in
            var other = model.layout
            _ = try other.addPage()
            try store.save(other)
            let shown = model.layout
            #expect(!importPage(into: model, expected: shown))
            #expect(model.isProtected && model.layout == shown)
            #expect(try store.load() == other)
            #expect(isRefused(by: model, expected: shown))
        }
    }

    @Test func changesOutsideNewPagesAreRejected() async throws {
        try await using { model, _, url in
            let shown = model.layout
            let original = try Data(contentsOf: url)
            let changes: [(ElgatoAppend.Failure, (inout Board) throws -> Void)] = [
                (.changesExisting, { try $0.set(nil, at: 0, on: $0.normalStart) }),
                (.changesExisting, { try $0.renameFolder(shown.folderIDs[0], name: "새 이름") }),
                (.changesExisting, { try $0.deleteFolder(shown.folderIDs[0]) }),
                (.changesExisting, { board in
                    let last = try #require(board.pages.last)
                    try board.setStart(last, locked: true)
                }),
                (.changesExisting, { $0.timing = LongPressSettings(recognition: 80) }),
                (.shownWhileLocked, { board in
                    let last = try #require(board.pages.last)
                    try board.set(Entry(tile: Tile(title: "보임", symbol: "star", colorIndex: 0), visible: true),
                                  at: 3, on: last)
                })
            ]
            for (failure, change) in changes {
                let isApplied = model.applyElgatoImport(expected: shown) {
                    var next = try Self.append(to: $0, approved: [])
                    try change(&next)
                    return next
                }
                #expect(!isApplied && model.status.text == failure.errorDescription)
            }
            let addsNothing = model.applyElgatoImport(expected: shown) { $0 }
            #expect(!addsNothing && model.status.text == ElgatoAppend.Failure.noPages.errorDescription)
            let fails = model.applyElgatoImport(expected: shown) { _ in throw ReadFailure() }
            #expect(!fails && model.status.text == ReadFailure().errorDescription)
            #expect(model.layout == shown)
            #expect(try Data(contentsOf: url) == original)
        }
    }

    // MARK: Session

    @Test func nothingIsApprovedOrSavedUnasked() async throws {
        try await using { model, store, url in
            let original = try Data(contentsOf: url)
            let session = makeSession(model)
            session.loadProfiles()
            await session.listing?.value
            #expect(session.profiles.map(\.name) == ["가"] && !session.isListing)

            session.open(good, name: "가")
            #expect(session.review == nil && !session.canApply)
            await session.reading?.value
            #expect(session.approved.isEmpty && session.canApply)
            for id in [0, 1, 99] { session.setApproved(true, row: id) }
            #expect(session.approved.isEmpty, "Only offered rows can be approved")
            session.setApproved(true, row: 2)
            #expect(session.approved == [2])
            #expect(try Data(contentsOf: url) == original)

            session.apply()
            #expect(session.isFinished && model.slots[14]?.action == .nextPage)
            let saved = try store.load()
            session.apply()
            #expect(saved.pages.count == 2)
            #expect(try store.load() == saved, "Applying twice adds nothing")
        }
    }

    @Test func lateResultsAreDropped() async throws {
        try await using { model, _, _ in
            let session = makeSession(model)
            session.open(bad, name: "처음")
            let first = session.reading
            session.open(good, name: "다음")
            await first?.value
            await session.reading?.value
            #expect(session.review?.name == "다음" && session.notice == nil)

            session.setApproved(true, row: 2)
            session.open(good, name: "취소")
            let cancelled = session.reading
            session.chooseAnother()
            await cancelled?.value
            #expect(session.isChoosing && session.approved.isEmpty)

            session.open(good, name: "닫기")
            session.close()
            await session.reading?.value
            #expect(session.review == nil && !session.canApply)
        }
    }

    @Test func failedReadReturnsToTheList() async throws {
        try await using { model, _, _ in
            let session = makeSession(model)
            session.open(bad, name: "오류")
            await session.reading?.value
            #expect(session.isChoosing && session.notice?.text == ReadFailure().errorDescription)
        }
    }

    @Test func changedBoardNeedsAnotherReview() async throws {
        try await using { model, _, _ in
            let session = makeSession(model)
            session.open(good, name: "가")
            await session.reading?.value
            session.setApproved(true, row: 2)
            model.addPage()
            #expect(session.isStale && !session.canApply)
            session.apply()
            #expect(model.layout.pages.count == 2 && !session.isFinished)

            session.reviewAgain()
            #expect(session.approved.isEmpty && session.canApply)
            model.draft.title = "입력 중"
            #expect(session.blocker != nil && !session.canApply)
            model.revertDraft()
            session.apply()
            #expect(session.isFinished && model.layout.pages.count == 3 && model.slots[14]?.action == nil)
        }
    }

    // MARK: Names

    @Test func profileNamesAreReadSafely() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func profile(_ folder: String, _ manifest: String?) throws -> URL {
            let url = root.appending(path: folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            if let manifest { try Data(manifest.utf8).write(to: url.appending(path: "manifest.json")) }
            return url
        }
        let real = try profile("a", #"{"Name": "방송\n\u202E용"}"#)
        let twin = try profile("b", #"{"Name": "방송 용"}"#)
        let unnamed = try profile("c", #"{"Name": "\#(UUID().uuidString)"}"#)
        let large = try profile("d", #"{"Name": "큼", "x": "\#(String(repeating: "x", count: 1024 * 1024))"}"#)
        let linkedFile = try profile("e", nil)
        try FileManager.default.createSymbolicLink(at: linkedFile.appending(path: "manifest.json"),
                                                   withDestinationURL: real.appending(path: "manifest.json"))
        let linkedFolder = root.appending(path: "f", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "f"), withDestinationURL: real)

        let found = ElgatoProfile.named([linkedFolder, large, twin, unnamed, linkedFile, real])
        let names = Dictionary(uniqueKeysWithValues: found.map { ($0.url.lastPathComponent, $0.name) })
        #expect(names["a"] == "방송 용" && names["b"] == "방송 용 (2)")
        for folder in ["c", "d", "e", "f"] {
            #expect(names[folder]?.hasPrefix("이름 없는 프로필") == true, "\(folder)")
        }
        #expect(Set(names.values).count == 6)
    }

    // MARK: Whole pipeline

    /// Runs the real transformation on synthetic manifests.
    @Test func unknownActionStaysAsAnInertKey() async throws {
        let page = UUID().uuidString
        let root = """
        {"Name": "합성", "Version": "3.0", "Device": {"Model": "20GBA9901", "UUID": ""},
         "Pages": {"Current": "\(page)", "Default": "\(page)", "Pages": ["\(page)"]}}
        """
        let keys = """
        {"Name": "", "Controllers": [{"Type": "Keypad", "Actions": {"2,1": {
          "ActionID": "\(UUID().uuidString)", "Name": "Unknown", "UUID": "com.example.synthetic.unknown",
          "Settings": {}, "State": 0, "States": [{"Title": "합성 키"}]}}}]}
        """
        let source = try ElgatoImport(manifests: [
            "manifest.json": Data(root.utf8), "Profiles/\(page)/manifest.json": Data(keys.utf8)
        ])
        let preview = ElgatoPreview(source)
        #expect(preview.pageCount == 1 && preview.count(.unsupported) == 1 && preview.approvable.isEmpty)
        try await using { model, store, _ in
            let isApplied = model.applyElgatoImport(expected: model.layout) { try preview.applying($0, []) }
            #expect(isApplied)
            let key = try #require(model.slots[7])
            #expect(key.action == nil && key.longAction == nil && !key.visible)
            #expect(try store.load() == model.layout)
        }
    }
}
