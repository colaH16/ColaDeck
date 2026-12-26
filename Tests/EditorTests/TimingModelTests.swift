import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Press timing settings as edited and explained by the model. Nothing here runs a key.
@MainActor
struct TimingModelTests {
    private let server = UUID()
    private let prior = LongPressSettings(recognition: 70, cancellation: 200)

    /// Opens `board` from a temporary file.
    private func using(_ board: Board, _ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(board)
        try check(EditorModel(store: store), store, url)
    }

    private func key(_ title: String, _ action: KeyAction?, long: KeyAction? = nil,
                     override: Bool? = nil, suppressed: Bool = false) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1))
        entry.action = action
        entry.longAction = long
        entry.cancelOverride = override
        entry.suppressDefaultLong = suppressed
        return entry
    }

    private func climate(_ name: String) -> HABinding {
        HABinding(serverID: server, entityID: "climate.\(name)")
    }

    /// Recording at 2, climate at 3, recording without a long press at 4, and replay buffer at 5.
    private func legacyBoard() throws -> Board {
        var board = Board(first: [])
        board.usesCommonTiming = false
        let page = board.normalStart
        try board.set(key("녹화", .obs(.record)), at: 1, on: page)
        let folder = try board.createFolder(name: "거실", climate: climate("a"))
        try board.set(key("에어컨", .ha(climate("a")), long: .folder(folder)), at: 2, on: page)
        try board.set(key("분할만", .obs(.record), suppressed: true), at: 3, on: page)
        try board.set(key("버퍼", .obs(.buffer)), at: 4, on: page)
        return board
    }

    // MARK: Per-key cancellation

    @Test func overrideOnLegacyKeyWaitsForConsent() throws {
        try using(legacyBoard()) { model, store, url in
            let original = try Data(contentsOf: url)
            model.select(8)
            model.draft.title = "입력 중"
            model.select(1)
            model.draft.cancelOverride = false
            model.saveDraft()
            let text = try #require(model.timingComparison)
            for part in ["저장할 키: 페이지 1 · 2번 ‘녹화’", "초과 취소: 이 키만 사용 안 함", "누르고 있어도 바로 실행",
                         "녹화 중 · 0.30초 이상 1.50초 미만(예: 0.80초): 파일 분할 → 녹화 중지",
                         "녹화 중 · 4.00초 이상(예: 4.50초): 취소 → 녹화 중지",
                         "페이지 1 · 3번 ‘에어컨’", "페이지 1 · 5번 ‘버퍼’", "함께 바뀌는 키 2개"] {
                #expect(text.contains(part), "\(part)")
            }
            #expect(try Data(contentsOf: url) == original)

            model.cancelTimingChange()
            #expect(model.timingComparison == nil && model.draft.cancelOverride == false)
            #expect(!model.layout.usesCommonTiming && model.selectedEntry?.cancelOverride == nil)
            #expect(try Data(contentsOf: url) == original)

            model.saveDraft()
            model.confirmTimingChange()
            let saved = try store.load()
            #expect(saved.usesCommonTiming && saved.timing == LongPressSettings())
            #expect(saved.slots(model.page)[1]?.cancelOverride == false)
            #expect(!model.isDirty && model.hasDraft(at: 8))

            // Afterwards an override is an ordinary edit.
            model.select(2)
            model.draft.cancelOverride = true
            model.saveDraft()
            #expect(model.timingComparison == nil && model.selectedEntry?.cancelOverride == true)
        }
    }

    @Test func legacyConsentDependsOnAnActiveLongPress() throws {
        try using(legacyBoard()) { model, _, _ in
            // Without a long press there is nothing to cancel yet.
            model.select(3)
            model.draft.cancelOverride = false
            model.saveDraft()
            #expect(model.timingComparison == nil && !model.isDirty && !model.layout.usesCommonTiming)
            #expect(model.selectedEntry?.cancelOverride == nil && model.selectedEntry?.suppressDefaultLong == true)

            // Together with the long press, the setting matters.
            model.draft.suppressDefaultLong = false
            model.draft.cancelOverride = false
            model.saveDraft()
            #expect(model.timingComparison != nil)
            model.cancelTimingChange()
            model.revertDraft()

            // The default preset folder counts, whether it is saved already or still to be created.
            model.select(2)
            model.draft.cancelOverride = false
            model.saveDraft()
            #expect(model.timingComparison != nil)
            model.cancelTimingChange()
            model.revertDraft()

            model.select(7)
            var draft = model.draft
            draft.title = "침실"
            draft.ha = climate("b")
            draft.cancelOverride = false
            model.draft = draft
            model.saveDraft()
            #expect(model.timingComparison?.contains("길게(‘침실’ 폴더 열기)") == true)
            #expect(model.layout.folderIDs.count == 1)
            model.confirmTimingChange()
            #expect(model.layout.folderIDs.count == 2 && model.layout.usesCommonTiming)

            model.chooseKind(.next)
            model.saveDraft()
            #expect(model.selectedEntry?.kind == .next && model.selectedEntry?.cancelOverride == nil)
        }
    }

    @Test func removingTheLongPressClearsItsOverride() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "공용")
        let light = KeyAction.ha(HABinding(serverID: server, entityID: "light.a"))
        try board.set(key("폴더", .nextPage, long: .folder(folder), override: false), at: 1, on: page)
        try board.set(key("조명", .nextPage, long: light, override: false), at: 2, on: page)
        try board.set(key("녹화", .obs(.record), override: false), at: 3, on: page)
        try board.set(key("말하기", .nextPage, long: .previousPage, override: false), at: 4, on: page)
        // Left behind by an earlier version.
        try board.set(key("남은 설정", .nextPage, override: false), at: 5, on: page)
        try board.set(key("남은 설정", .nextPage, override: false), at: 6, on: page)
        try using(board) { model, store, _ in
            for index in 1...3 {
                model.select(index)
                model.draft.bind(nil, longPress: true)
                model.saveDraft()
            }
            model.select(4)
            model.draft.bind(.discord(DiscordBinding(.talk)), longPress: false)
            model.saveDraft()
            model.select(5)
            model.draft.title = "새 이름"
            model.saveDraft()
            let cleared = try store.load().slots(page)
            for index in 1...5 {
                let entry = try #require(cleared[index])
                #expect(entry.longAction == nil && entry.cancelOverride == nil, "\(index)")
            }

            // A new long press follows the common setting, even right after a stale save.
            for index in [1, 2, 3, 5, 6] {
                model.select(index)
                model.draft.bind(.previousPage, longPress: true)
                model.saveDraft()
            }
            let added = try store.load().slots(page)
            for index in [1, 2, 3, 5, 6] {
                let entry = try #require(added[index])
                #expect(entry.longAction == .previousPage && entry.cancelOverride == nil, "\(index)")
            }

            // AC-046. An unsaved long press keeps its folder and its setting until it is removed.
            model.select(8)
            var draft = model.draft
            draft.title = "임시"
            draft.bind(.nextPage, longPress: false)
            draft.bind(.folder(folder), longPress: true)
            draft.cancelOverride = false
            model.draft = draft
            #expect(model.draft.cancelOverride == false)
            model.deleteFolder(folder)
            #expect(model.layout.contains(folder) && model.draft.longAction == .folder(folder))
            #expect(model.draft.title == "임시" && model.draft.cancelOverride == false)
            model.draft.bind(nil, longPress: true)
            model.deleteFolder(folder)
            #expect(!model.layout.contains(folder))
            #expect(model.draft.title == "임시" && model.draft.longAction == nil && model.draft.cancelOverride == nil)
        }
    }

    @Test func otherEditsKeepTheOverride() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "공용")
        try board.set(key("키", .folder(folder), long: .previousPage, override: false), at: 1, on: page)
        try using(board) { model, store, _ in
            model.select(1)
            model.draft.title = "새 이름"
            model.draft.bind(nil, longPress: false) // Detaches the folder of the tap.
            model.draft.bind(.nextPage, longPress: true)
            model.saveDraft()
            let saved = try store.load()
            #expect(saved.slots(page)[1] == key("새 이름", nil, long: .nextPage, override: false))
        }
    }

    @Test func keySaveUsesTheStoredTiming() throws {
        let stored = LongPressSettings(recognition: 60, cancellation: 150, cancellationEnabled: false)
        var board = try legacyBoard()
        board.timing = stored
        try using(board) { model, store, _ in
            model.select(4)
            model.draft.cancelOverride = true
            model.saveDraft()
            let text = try #require(model.timingComparison)
            #expect(text.contains("길게: 0.60초 이상 1.50초 미만에서 떼면 실행, 1.50초부터 취소"))
            #expect(text.contains("변경 길게: 0.60초가 되면 누르고 있어도 바로 실행, 시간 초과 취소 없음"))
            model.confirmTimingChange()
            #expect(try store.load().timing == stored)
        }
    }

    // MARK: Applying settings

    @Test func applyingKeepsDraftsAndKeySettings() throws {
        var board = try legacyBoard()
        let page = board.normalStart
        try board.set(key("항상", .nextPage, long: .previousPage, override: true), at: 5, on: page)
        try board.set(key("안 함", .nextPage, long: .previousPage, override: false), at: 6, on: page)
        try using(board) { model, store, _ in
            model.select(5)
            model.draft.cancelOverride = nil
            model.select(8)
            model.draft.title = "입력 중"

            // Even the default values are a change for a board with the old delays.
            #expect(model.applyTiming(LongPressSettings(), expected: model.layout))
            #expect(try store.load().usesCommonTiming)
            let settings = LongPressSettings(recognition: 100, cancellation: 101, cancellationEnabled: false)
            #expect(model.applyTiming(settings, expected: model.layout))
            #expect(model.status.kind == .success)

            let saved = try store.load()
            #expect(saved == model.layout && saved.timing == settings && saved.usesCommonTiming)
            #expect(saved.slots(page) == board.slots(page))
            #expect(model.selection == 8 && model.draft.title == "입력 중" && model.hasDraft(at: 5))

            model.select(5)
            model.revertDraft()
            #expect(model.draft.cancelOverride == true)
            model.draft.cancelOverride = nil
            model.saveDraft()
            #expect(try store.load().slots(page)[5] == key("항상", .nextPage, long: .previousPage))
            #expect(model.hasDraft(at: 8))
            model.reload()
            #expect(model.layout.timing == settings && model.layout.slots(page)[3]?.suppressDefaultLong == true)
        }
    }

    @Test func applyingRejectsInvalidStaleAndPendingChanges() throws {
        try using(legacyBoard()) { model, store, url in
            let original = try Data(contentsOf: url)
            let shown = model.layout
            for invalid in [LongPressSettings(recognition: 100, cancellation: 100),
                            LongPressSettings(recognition: 9), LongPressSettings(cancellation: 301)] {
                #expect(!model.applyTiming(invalid, expected: shown))
            }
            model.select(1)
            model.draft.cancelOverride = false
            model.saveDraft()
            #expect(!model.applyTiming(LongPressSettings(), expected: shown))
            #expect(model.timingComparison != nil)
            model.cancelTimingChange()
            model.activeProfile = .locked
            #expect(!model.applyTiming(LongPressSettings(), expected: shown))
            model.activeProfile = .normal
            #expect(try Data(contentsOf: url) == original)

            model.addPage()
            #expect(!model.applyTiming(LongPressSettings(), expected: shown))
            #expect(!model.layout.usesCommonTiming && model.status.kind == .warning)

            // Another program changed the file after the settings were reviewed.
            var other = model.layout
            _ = try other.addPage()
            try store.save(other)
            #expect(!model.applyTiming(LongPressSettings(), expected: model.layout))
            #expect(model.isProtected && !model.layout.usesCommonTiming)
            #expect(try store.load() == other)
        }
    }

    @Test func applyingTheSameSettingsWritesNothing() throws {
        try using(Board(first: [])) { model, _, url in
            let dir = url.deletingLastPathComponent().path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir) }
            let before = model.layout
            #expect(model.applyTiming(LongPressSettings(), expected: before))
            #expect(model.status.kind == .info)
            #expect(!model.applyTiming(LongPressSettings(recognition: 80), expected: before))
            #expect(model.layout == before && model.status.kind == .failure && !model.isProtected)
        }
    }

    @Test func copiesKeepKeySettings() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "공용")
        try board.set(key("안쪽", .nextPage, long: .previousPage, override: true), at: 5, on: folder)
        try board.set(key("열기", .nextPage, long: .folder(folder), override: false), at: 1, on: page)
        try board.set(key("같이", .folder(folder)), at: 2, on: page)
        try using(board) { model, store, _ in
            model.select(1)
            model.copyHere(longPress: true)
            let saved = try store.load()
            let copied = try #require(saved.slots(page)[1])
            let copy = try #require(copied.folderTarget(longPress: true))
            #expect(copy != folder && copied.cancelOverride == false)
            #expect(saved.slots(copy)[5]?.cancelOverride == true)

            #expect(model.acceptDrop([model.dragPayload(for: 1)], at: 9))
            #expect(try store.load().slots(page)[9] == copied)
        }
    }

    // MARK: Descriptions

    @Test func legacySwitchIsDescribedPerKey() throws {
        let board = try legacyBoard()
        let text = TimingComparison.settingsText(board: board, proposed: prior)
        for part in ["모든 키가 공통 누르기 시간", "바뀌는 키 3개",
                     "이전 길게: 1.50초 이상 4.00초 미만에서 떼면 실행, 4.00초부터 취소",
                     "변경 길게: 0.70초 이상 2.00초 미만에서 떼면 실행, 2.00초부터 취소",
                     "꺼져 있을 때 · 0.70초 이상 1.50초 미만(예: 0.80초): 녹화 시작 → 취소",
                     "녹화 중 · 0.70초 이상 1.50초 미만(예: 0.80초): 파일 분할 → 녹화 중지",
                     "일시정지 중 · 0.70초 이상 1.50초 미만(예: 0.80초): 동작 없음 → 녹화 중지",
                     "버퍼 실행 중 · 2.00초 이상 4.00초 미만(예: 2.50초): 버퍼 중지 → 취소",
                     "이전 길게: 0.65초가 되면 누르고 있어도 바로 실행, 시간 초과 취소 없음",
                     "0.65초 이상 0.70초 미만(예: 0.67초): 길게(‘거실’ 폴더 열기) → 짧게(climate.a 전원 전환)",
                     "2.00초 이상(예: 2.50초): 길게(‘거실’ 폴더 열기) → 취소"] {
            #expect(text.contains(part), "\(part)")
        }
        #expect(!text.contains("분할만")) // Its long press is off.

        // A later recognition no longer turns 0.80 seconds into a stop.
        let slow = TimingComparison.settingsText(
            board: board, proposed: LongPressSettings(recognition: 150, cancellation: 200)
        )
        #expect(!slow.contains("파일 분할 → 녹화 중지"))
    }

    @Test func legacySwitchToTheDefaultsIsDescribed() throws {
        let board = try legacyBoard()
        #expect(board.timing == LongPressSettings())
        let text = TimingComparison.settingsText(board: board, proposed: board.timing)
        for part in ["바뀌는 키 3개", "변경 길게: 0.30초 이상 1.00초 미만에서 떼면 실행, 1.00초부터 취소",
                     "녹화 중 · 0.30초 이상 1.00초 미만(예: 0.80초): 파일 분할 → 녹화 중지",
                     "녹화 중 · 1.00초 이상 1.50초 미만(예: 1.25초): 파일 분할 → 취소",
                     "녹화 중 · 1.50초 이상 4.00초 미만(예: 2.50초): 녹화 중지 → 취소",
                     "0.30초 이상 0.65초 미만(예: 0.47초): 짧게(climate.a 전원 전환) → 길게(‘거실’ 폴더 열기)",
                     "1.00초 이상(예: 2.50초): 길게(‘거실’ 폴더 열기) → 취소"] {
            #expect(text.contains(part), "\(part)")
        }
    }

    @Test func onlyKeysWithNewTimingAreListed() throws {
        var board = Board(first: [])
        board.timing = prior
        let page = board.normalStart
        for (index, override) in [nil, true, false].enumerated() {
            try board.set(key("키\(index)", .nextPage, long: .previousPage, override: override), at: index, on: page)
        }
        let off = TimingComparison.settingsText(
            board: board, proposed: LongPressSettings(recognition: 70, cancellation: 200, cancellationEnabled: false)
        )
        #expect(off.contains("바뀌는 키 1개") && off.contains("‘키0’"))
        #expect(off.contains("2.00초 이상(예: 2.50초): 취소 → 길게(이전 페이지)"))

        let narrow = TimingComparison.settingsText(
            board: board, proposed: LongPressSettings(recognition: 100, cancellation: 101)
        )
        for part in ["바뀌는 키 3개", "1.00초 이상 1.01초 미만에서 떼면 실행, 1.01초부터 취소",
                     "0.70초 이상 1.00초 미만(예: 0.80초): 길게(이전 페이지) → 짧게(다음 페이지)",
                     "1.01초 이상 2.00초 미만(예: 1.50초): 길게(이전 페이지) → 취소",
                     "초과 취소: 이 키만 사용", "초과 취소: 이 키만 사용 안 함"] {
            #expect(narrow.contains(part), "\(part)")
        }
        let same = TimingComparison.settingsText(board: board, proposed: board.timing)
        #expect(same.contains("바뀌는 키는 없습니다"))
    }

    @Test func foldersWithTheSameNameStayDistinct() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let long = key("같은 키", .nextPage, long: .previousPage)
        for index in [1, 2] {
            let room = try board.createFolder(name: "방")
            let lights = try board.createFolder(name: "조명")
            try board.set(long, at: 5, on: lights)
            try board.set(key("조명", .folder(lights)), at: 4, on: room)
            try board.set(key("방", .folder(room)), at: index, on: page)
        }
        // Both gestures of one key, and folders that nothing opens.
        let tapped = try board.createFolder(name: "조명"), held = try board.createFolder(name: "조명")
        for folder in [tapped, held, try board.createFolder(name: "조명"), try board.createFolder(name: "조명")] {
            try board.set(long, at: 5, on: folder)
        }
        try board.set(key("둘 다", .folder(tapped), long: .folder(held)), at: 3, on: page)
        // A second key for a shared folder does not list its keys twice.
        try board.set(key("같이", .folder(tapped)), at: 9, on: page)

        let text = TimingComparison.settingsText(board: board, proposed: LongPressSettings(recognition: 80))
        let places = text.split(separator: "\n").filter { $0.hasSuffix("‘같은 키’") }
        #expect(places.count == 6 && Set(places).count == 6)
        for part in ["폴더 ‘조명’(페이지 1 2번 → ‘방’ 5번에서 열림) · 6번", "폴더 ‘조명’(페이지 1 3번 → ‘방’ 5번에서 열림) · 6번",
                     "폴더 ‘조명’(페이지 1 4번에서 열림) · 6번", "폴더 ‘조명’(페이지 1 4번(길게)에서 열림) · 6번",
                     "바뀌는 키 7개"] {
            #expect(text.contains(part), "\(part)")
        }
    }
}
