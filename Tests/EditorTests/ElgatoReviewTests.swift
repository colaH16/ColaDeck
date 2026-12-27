import Foundation
import Testing
@testable import DeckCore
@testable import ColaDeck

/// What the review shows, and that approvals count only for exactly what was reviewed.
@MainActor
struct ElgatoReviewTests {
    private struct ReadFailure: LocalizedError {
        var errorDescription: String? { "프로필을 읽을 수 없습니다." }
    }

    /// A source that can change between reads. Nil fails to be read.
    private final class Source: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ElgatoPreview?
        private var wasOnMain = false

        init(_ preview: ElgatoPreview?) { stored = preview }

        func set(_ preview: ElgatoPreview?) { lock.withLock { stored = preview } }

        func read() throws -> ElgatoPreview {
            let isMain = Thread.isMainThread
            return try lock.withLock {
                if isMain { wasOnMain = true }
                guard let stored else { throw ReadFailure() }
                return stored
            }
        }

        var blockedMain: Bool { lock.withLock { wasOnMain } }
    }

    /// One ready key, two that need approval and one unsupported key, all on one page.
    nonisolated private static func preview(version: UInt8 = 1, target: String = "가") -> ElgatoPreview {
        let rows: [ElgatoPreview.Row] = [
            .init(id: 0, location: "1번", title: "준비", before: "다음", after: "다음", status: .ready, canApprove: false),
            .init(id: 1, location: "2번", title: "앱", before: "앱 열기", after: "앱 열기 · \(target)",
                  reasons: [.init(kind: .targetCheck, message: "대상")],
                  status: .review, canApprove: true),
            .init(id: 2, location: "3번", title: "음량", before: "음량", after: "음량", reasons: [.init(kind: .behaviorChange, message: "폭이 다름")],
                  status: .review, canApprove: true),
            .init(id: 3, location: "4번", title: "단축키", before: "단축키", after: "동작 없음", reasons: [.init(kind: .unsupported, message: "단축키")],
                  status: .unsupported, canApprove: false)
        ]
        return ElgatoPreview(rows: rows, pageCount: 1, folderCount: 0, fingerprint: Data([version])) { board, approved, _ in
            var next = board
            let page = try next.addPage()
            for row in rows {
                var entry = Entry(tile: Tile(title: row.title, symbol: "star", colorIndex: 0))
                if row.status == .ready || approved.contains(row.id) {
                    entry.action = .nextPage
                } else {
                    entry.importIssue = row.canApprove ? .unapproved : .unsupported
                }
                try next.set(entry, at: row.id, on: page)
            }
            return next
        }
    }

    private func using(
        _ check: @MainActor (EditorModel, ElgatoSession, Source) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: [Tile(title: "기존", symbol: "star", colorIndex: 1)]))
        let model = EditorModel(store: store), source = Source(Self.preview())
        let session = ElgatoSession(model: model, reader: ElgatoReader(list: { [] }, preview: { _, _ in try source.read() }))
        session.open(URL(filePath: "/synthetic/profile"), name: "합성")
        await session.reading?.value
        #expect(session.canApply)
        try await check(model, session, source)
    }

    // AC-053, AC-056
    @Test func filtersKeepApprovalsAndScope() async throws {
        try await using { model, session, source in
            let preview = try #require(session.review?.preview)
            #expect(preview.rows(in: .all).map(\.id) == [0, 1, 2, 3])
            #expect(preview.rows(in: .review).map(\.id) == [1, 2])
            #expect(preview.rows(in: .changed).map(\.id) == [2])
            #expect(preview.rows(in: .unsupported).map(\.id) == [3])
            #expect(preview.totals(approved: []) == .init(pages: 1, folders: 0, linked: 1, unapproved: 2, unsupported: 1))

            session.setApproved(true, row: 1)
            let totals = preview.totals(approved: session.approved)
            #expect(totals == .init(pages: 1, folders: 0, linked: 2, unapproved: 1, unsupported: 1))
            for filter in ElgatoPreview.Filter.allCases {
                session.filter = filter
                #expect(session.approved == [1])
            }
            #expect(session.filter == .unsupported)
            session.apply()
            await session.checking?.value
            #expect(session.isFinished && !source.blockedMain)
            let keys = model.slots.compactMap { $0 }
            #expect(keys.count == 4, "Hidden rows are imported too")
            #expect(keys.filter { $0.action != nil }.count == totals.linked)
            #expect(keys.filter { $0.importIssue != nil }.count == totals.disabled)
            #expect(model.slots[2]?.importIssue == .unapproved, "Each key is approved on its own")
        }
    }

    // AC-053, AC-056. Different source bytes, target, or visible icon.
    @Test func changedSourceNeverReusesApprovals() async throws {
        var iconChanged = Self.preview()
        iconChanged.rows[0].icon = AppIcon(rgba: Data(repeating: 255, count: AppIcon.side * AppIcon.side * 4))
        for changed in [Self.preview(version: 2), Self.preview(target: "나"), iconChanged] {
            try await using { model, session, source in
                let before = model.layout
                session.setApproved(true, row: 1)
                session.filter = .unsupported
                source.set(changed)
                session.apply()
                await session.checking?.value
                #expect(!session.isFinished && model.layout == before)
                #expect(session.approved.isEmpty && session.filter == .all)
                #expect(session.notice?.text == ElgatoSession.changedText)
                #expect(session.review?.preview.isSame(as: changed) == true)

                session.apply()
                await session.checking?.value
                #expect(session.isFinished && model.slots[1]?.importIssue == .unapproved)
            }
        }
    }

    // AC-053, AC-055. A different app can have exactly the same path, ID and preview text.
    @Test func appIdentityIsCheckedAtApprovalAndApply() async throws {
        let page = UUID().uuidString
        let manifests = [
            "manifest.json": Data(#"{"Version":"3.0","Pages":{"Pages":["\#(page)"]}}"#.utf8),
            "Profiles/\(page)/manifest.json": Data("""
            {"Controllers":[{"Type":"Keypad","Actions":{"1,0":{
              "UUID":"com.elgato.streamdeck.system.openapp",
              "Settings":{"is_bundle":true,"bundle_path":"/Old/Example.app",
                          "bundle_id":"test.example","long_press":"quit"}
            }}}]}
            """.utf8)
        ]
        func preview(_ identity: String) throws -> ElgatoPreview {
            let app = AppTarget(path: "/New/Example.app", bundleID: "test.example", identity: identity)
            return try ElgatoPreview(ElgatoImport(manifests: manifests, environment: .init(
                inspect: { $0 == app.path ? .app : nil }, media: [:],
                inspectApp: { $0 == app.path ? app : nil }, isMissing: { $0 == "/Old/Example.app" },
                candidates: { $0 == app.bundleID ? [app] : [] }
            )))
        }
        let first = try preview("first"), next = try preview("next")
        #expect(first.rows.first?.after == next.rows.first?.after && !first.isSame(as: next))
        try await using { model, session, source in
            let before = model.layout
            source.set(first)
            session.reviewAgain()
            await session.reading?.value
            source.set(next)
            session.setApproved(true, row: 0)
            #expect(session.isChecking && !session.canApply)
            await session.checking?.value
            #expect(session.approved.isEmpty && session.notice?.text == ElgatoSession.changedText)

            session.setApproved(true, row: 0)
            await session.checking?.value
            #expect(session.approved == [0] && model.layout == before)
            source.set(first)
            session.apply()
            await session.checking?.value
            #expect(session.approved.isEmpty && model.layout == before && !session.isFinished)

            session.setApproved(true, row: 0)
            await session.checking?.value
            session.apply()
            await session.checking?.value
            let target = try #require(first.rows.first?.appTarget)
            #expect(session.isFinished && !source.blockedMain)
            #expect(model.slots[1]?.action == .local(.openApp(target)))
            #expect(model.slots[1]?.longAction == .local(.quit(target)))
            model.undo()
            #expect(model.layout == before)
        }
    }

    @Test func reviewingAgainReadsTheSourceAgain() async throws {
        try await using { model, session, source in
            session.setApproved(true, row: 1)
            model.addPage()
            #expect(session.isStale)
            source.set(Self.preview(target: "나"))
            session.reviewAgain()
            #expect(session.review == nil && session.approved.isEmpty)
            await session.reading?.value
            #expect(session.review?.preview.rows[1].after == "앱 열기 · 나")
            #expect(session.approved.isEmpty && session.canApply)
            #expect(session.notice?.text == ElgatoSession.changedText)

            session.reviewAgain()
            await session.reading?.value
            #expect(session.notice == nil, "Nothing changed this time")
        }
    }

    @Test func unreadableSourceSavesNothing() async throws {
        try await using { model, session, source in
            let before = model.layout
            source.set(nil)
            session.apply()
            await session.checking?.value
            #expect(!session.isFinished && !session.isChecking && model.layout == before)
            #expect(session.notice?.text == ReadFailure().errorDescription)
        }
    }

    @Test func changesDuringTheCheckStopTheImport() async throws {
        let changes: [@MainActor (EditorModel, ElgatoSession) -> Void] = [
            { model, _ in model.addPage() },
            { model, _ in model.draft.title = "입력 중" },
            { model, _ in model.setIncomplete(true) },
            { _, session in session.chooseAnother() },
            { _, session in session.close() }
        ]
        for change in changes {
            try await using { model, session, _ in
                session.apply()
                let checking = session.checking
                #expect(session.isChecking && !session.canApply)
                change(model, session)
                let board = model.layout
                await checking?.value
                #expect(!session.isFinished && !session.canApply && model.layout == board)
            }
        }
    }

    @Test func approvalsAreFixedDuringTheCheck() async throws {
        try await using { model, session, _ in
            session.setApproved(true, row: 1)
            session.apply()
            session.setApproved(true, row: 2)
            session.setApproved(false, row: 1)
            #expect(session.approved == [1])
            await session.checking?.value
            #expect(model.slots[1]?.action == .nextPage && model.slots[2]?.action == nil)
        }
    }

    @Test func pendingSelectionBlocksTheImport() async throws {
        try await using { model, session, _ in
            model.setIncomplete(true)
            #expect(session.blocker != nil && !session.canApply)
            session.apply()
            #expect(session.checking == nil)
            model.setIncomplete(false)
            #expect(session.blocker == nil && session.canApply)
        }
    }

    @Test func wholeImportIsOneHiddenStepToUndo() async throws {
        try await using { model, session, _ in
            let before = model.layout
            session.setApproved(true, row: 1)
            session.apply()
            await session.checking?.value
            let page = try #require(model.layout.pages.last)
            #expect(model.layout.pages.count == 2 && model.layout.lockedPages == before.lockedPages)
            #expect(model.layout.slots(page, locked: true).allSatisfy { $0 == nil })
            model.undo()
            #expect(model.layout == before)
        }
    }
}

extension ElgatoReviewTests {
    private func mixed() throws -> ElgatoPreview {
        let page = UUID().uuidString
        return try ElgatoPreview(ElgatoImport(manifests: [
            "manifest.json": Data(#"{"Version":"3.0","Pages":{"Pages":["\#(page)"]}}"#.utf8),
            "Profiles/\(page)/manifest.json": Data("""
            {"Controllers":[{"Type":"Keypad","Actions":{
              "0,0":{"UUID":"com.elgato.streamdeck.system.multimedia","Settings":{"actionIdx":1},
                     "States":[{"Title":"12345678901234567"},{}]},
              "1,0":{"UUID":"com.elgato.streamdeck.system.website","Settings":{"path":"https://example.com"},
                     "States":[{"Title":"12345678901234567"}]},
              "2,0":{"UUID":"com.elgato.discord.mute"},
              "3,0":{"UUID":"com.elgato.streamdeck.system.multimedia","Settings":{"actionIdx":3},
                     "States":[{"Title":"12345678901234567"}]},
              "4,0":{"UUID":"com.elgato.streamdeck.system.multimedia"}
            }}]}
            """.utf8)
        ]))
    }

    // AC-056. Display-only changes, multiple reasons on one key, and a connection notice.
    @Test func reasonsAreSeparateFromApprovals() throws {
        let preview = try mixed()
        #expect(preview.rows(in: .appearance).map(\.id) == [0, 1, 3])
        #expect(preview.rows[0].reasons.count == 2 && preview.rows[0].status == .ready)
        #expect(preview.rows(in: .targetCheck).map(\.id) == [1])
        #expect(preview.rows(in: .connection).map(\.id) == [2])
        #expect(preview.rows(in: .changed).map(\.id) == [2])
        #expect(preview.rows[2].approvalHint.contains("연결 안내"))
        #expect(!preview.rows[2].approvalHint.contains("동작 누락"))
        #expect(preview.rows(in: .unsupported).map(\.id) == [3, 4])
        #expect(preview.approvable == [1, 2])
        #expect(preview.totals(approved: [1, 2, 3]) == .init(pages: 1, folders: 0, linked: 3, unapproved: 0, unsupported: 2))
    }

    // AC-053, AC-056. Stop is unresolved, and changing a choice revokes exactly one approval.
    @Test func mediaSelectionIsNotApproval() async throws {
        try await using { model, session, source in
            let before = model.layout
            source.set(try mixed())
            session.reviewAgain()
            await session.reading?.value
            let first = try #require(session.review)
            #expect(first.preview.rows[3].draft == .media(nil))
            session.setApproved(true, row: 1)
            session.setApproved(true, row: 3)
            #expect(session.approved == [1])
            session.filter = .unsupported
            session.edit(.media(.volumeUp), row: first.preview.rows[3], in: first.id)
            let selected = try #require(session.review?.preview)
            #expect(selected.rows[3].approvalHint.contains("5%p"))
            #expect(selected.rows(in: .appearance).map(\.id) == [0, 1, 3])
            #expect(selected.rows(in: .unsupported).map(\.id) == [4])
            #expect(selected.totals(approved: session.approved).unapproved == 2)
            #expect(session.approved == [1])
            session.setApproved(true, row: 3)
            session.edit(.media(.next), row: selected.rows[3], in: first.id)
            await session.checking?.value
            #expect(session.approved == [1, 3])
            session.edit(.media(.mute), row: selected.rows[3], in: first.id)
            #expect(session.approved == [1] && model.layout == before)
            session.setApproved(true, row: 3)
            await session.checking?.value
            session.filter = .unsupported
            session.apply()
            await session.checking?.value
            #expect(session.isFinished && model.slots[3]?.action == .local(.media(.mute)))
            #expect(model.slots[4]?.action == nil && model.slots[4]?.importIssue == .unsupported)
            model.undo()
            #expect(model.layout == before)
        }
    }

    // AC-056. A replaced source cannot receive an edit from the old sheet.
    @Test func rereadingDropsEditsAndRejectsLateCallbacks() async throws {
        try await using { model, session, source in
            let before = model.layout
            source.set(try mixed())
            session.reviewAgain()
            await session.reading?.value
            let old = try #require(session.review)
            session.edit(.media(.next), row: old.preview.rows[3], in: old.id)
            source.set(try mixed())
            session.setApproved(true, row: 3)
            await session.checking?.value
            session.edit(.media(.mute), row: old.preview.rows[3], in: old.id)
            #expect(session.approved.isEmpty && session.notice?.text == ElgatoSession.changedText)
            #expect(session.review?.preview.rows[3].draft == .media(nil))
            #expect(model.layout == before)
        }
    }

    // AC-056. A capacity failure doesn't silently alter the reviewed import.
    @Test(arguments: [true, false]) func iconExclusionRequiresAnotherReview(failsBackup: Bool) async throws {
        try await using { model, _, _ in
            let before = model.layout
            let session = ElgatoSession(model: model, reader: .init(list: { [] }, preview: { _, keep in
                var preview = Self.preview()
                if keep {
                    preview.rows[0].icon = AppIcon(rgba: Data(repeating: 255, count: AppIcon.side * AppIcon.side * 4))
                }
                return preview
            }, fitsStorage: { _ in failsBackup }, fitsBackup: { _ in !failsBackup }))
            session.open(URL(filePath: "/synthetic/profile"), name: "합성")
            await session.reading?.value
            session.setApproved(true, row: 2)
            session.apply()
            await session.checking?.value
            #expect(!session.isFinished && session.canExcludeIcons && model.layout == before)
            session.reviewWithoutIcons()
            await session.reading?.value
            #expect(!session.keepingIcons && session.approved.isEmpty && session.canApply)
            #expect(session.review?.preview.rows[0].icon == nil && model.layout == before)
        }
    }
}

extension ElgatoReviewTests {
    // AC-037, AC-056. One unresolved middle step blocks both shortcuts. Only the last reviewed
    // sequence can be appended to the library. No executor or actual file is used.
    @Test func editedSequenceNeedsFreshApproval() async throws {
        let page = UUID().uuidString
        let preview = try ElgatoPreview(ElgatoImport(manifests: [
            "manifest.json": Data(#"{"Version":"3.0","Pages":{"Pages":["\#(page)"]}}"#.utf8),
            "Profiles/\(page)/manifest.json": Data("""
            {"Controllers":[{"Type":"Keypad","Actions":{"0,0":{
              "UUID":"com.elgato.streamdeck.multiactions.routine","Actions":[{"Actions":[
                {"UUID":"com.elgato.streamdeck.system.hotkey"},
                {"UUID":"com.elgato.streamdeck.system.open"},
                {"UUID":"com.elgato.streamdeck.system.hotkey"}
              ]}]
            }}}]}
            """.utf8)
        ]))
        try await using { model, session, source in
            let before = model.layout
            source.set(preview)
            session.reviewAgain()
            await session.reading?.value
            let first = try #require(session.review)
            guard case .multi(var steps)? = first.preview.rows.first?.draft else {
                Issue.record("Expected a repairable sequence")
                return
            }
            let shortcut = ShortcutBinding(chord: ShortcutChord(keyCode: 40, modifiers: .command))
            steps[0].command = .local(.shortcut(shortcut), wait: false)
            steps[2].command = .local(.shortcut(shortcut), wait: false)
            session.edit(.multi(steps), row: first.preview.rows[0], in: first.id)
            session.setApproved(true, row: 0)
            let partial = try #require(session.review?.preview.rows.first)
            #expect(partial.status == .unsupported && session.approved.isEmpty)
            #expect(partial.reasons.contains { $0.kind == .unsupported && $0.message.contains("2단계") })
            steps[1].command = .local(.url("https://example.com"), wait: false)
            session.edit(.multi(steps), row: partial, in: first.id)
            session.setApproved(true, row: 0)
            await session.checking?.value
            #expect(session.approved == [0] && model.layout == before)
            let ready = try #require(session.review?.preview.rows.first)
            #expect(ready.approvalHint.contains("example.com"))
            steps[1].command = .local(.url("https://example.org"), wait: false)
            session.edit(.multi(steps), row: ready, in: first.id)
            #expect(session.approved.isEmpty && model.layout == before)
            session.setApproved(true, row: 0)
            await session.checking?.value
            session.apply()
            await session.checking?.value
            #expect(session.isFinished && model.layout.multis.count == 1)
            let list = try #require(model.layout.multis.first)
            #expect(list.steps.map(\.command) == steps.compactMap(\.command))
            #expect(model.slots[0]?.action == .multi(list.id))
            model.undo()
            #expect(model.layout == before)
        }
    }
}
