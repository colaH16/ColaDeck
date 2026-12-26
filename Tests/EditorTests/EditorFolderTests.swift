import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Shared folders, long actions and the switch to common timing, as edited through the model.
@MainActor
struct EditorFolderTests {
    private let server = UUID()

    /// Only with `allowingExposure` may a save open a page to the lock screen.
    private func usingStore(allowingExposure: Bool = false,
                            _ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(Board(first: []))
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store, url)
    }

    private func save(_ model: EditorModel, at index: Int, _ edit: (inout TileDraft) -> Void) {
        model.select(index)
        var draft = model.draft
        edit(&draft)
        // Presets bring their own title.
        if draft.trimmedTitle.isEmpty, draft.preset == nil { draft.title = "키 \(index + 1)" }
        model.draft = draft
        model.saveDraft()
    }

    private func climate(_ name: String, locked: Bool = false) -> HABinding {
        HABinding(serverID: server, entityID: "climate.\(name)", controlLocked: locked)
    }

    private func preset(_ id: String, title: String, locked: Bool = false) -> ClimatePreset {
        ClimatePreset(serverID: server, climateID: "climate.a",
                      item: HAPreset(entityID: id, title: title, visible: locked, controlLocked: locked))
    }

    private func folderID(_ action: KeyAction?) -> UUID? {
        if case .folder(let id)? = action { id } else { nil }
    }

    // MARK: Climate folders

    @Test func newClimateGetsOneFolderAndNeverGetsItBackUnasked() throws {
        try usingStore { model, store, _ in
            save(model, at: 3) { $0.title = "AC"; $0.ha = climate("a") }
            let folder = try #require(folderID(model.selectedEntry?.longAction))
            #expect(model.layout.folderIDs == [folder])
            #expect(model.label(for: folder) == "AC")
            #expect(model.layout.climateSource(folder) == climate("a"))

            save(model, at: 3) { $0.title = "거실"; $0.symbol = "snowflake" }
            #expect(folderID(model.selectedEntry?.longAction) == folder)
            #expect(model.label(for: folder) == "AC")

            save(model, at: 3) { $0.longAction = nil; $0.suppressDefaultLong = true }
            model.reload()
            save(model, at: 3) { $0.title = "침실" }
            #expect(model.selectedEntry?.longAction == nil)
            #expect(model.selectedEntry?.suppressDefaultLong == true)
            save(model, at: 4) { $0.ha = climate("b"); $0.suppressDefaultLong = true }
            #expect(model.selectedEntry?.longAction == nil)
            #expect(try store.load().folderIDs == [folder])
        }
    }

    @Test func changingTheTargetResetsPermissionAndPresetFolder() throws {
        try usingStore { model, _, _ in
            save(model, at: 3) { $0.visible = true; $0.ha = climate("a", locked: true) }
            let saved = model.selectedEntry?.longAction
            model.draft.ha = climate("b", locked: true)
            #expect(model.draft.ha == climate("b"))
            #expect(model.draft.longAction == nil)
            model.draft.ha = climate("a")
            #expect(model.draft.longAction == saved)
            model.draft.ha = climate("b")
            model.saveDraft()
            let folder = try #require(folderID(model.selectedEntry?.longAction))
            #expect(folderID(saved) != folder)
            #expect(model.layout.climateSource(folder) == climate("b"))
            #expect(model.layout.folderIDs.count == 2)

            save(model, at: 4) {
                $0.visible = true
                $0.action = .nextPage
                $0.longAction = .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
            }
            model.draft.longAction = .ha(HABinding(serverID: server, entityID: "light.b", controlLocked: true))
            #expect(model.draft.longAction == .ha(HABinding(serverID: server, entityID: "light.b")))
            model.revertDraft()
            model.draft.visible = false
            #expect(model.draft.longAction == .ha(HABinding(serverID: server, entityID: "light.a")))
        }
    }

    @Test func presetFollowsItsKeyAndStaysInItsFolder() throws {
        try usingStore { model, store, _ in
            save(model, at: 3) { $0.ha = climate("a") }
            model.follow(3, longPress: true)
            let folder = model.page
            save(model, at: 1) { $0.visible = true; $0.preset = preset("scene.cool", title: "냉방", locked: true) }
            #expect(model.selectedEntry?.tile.title == "냉방") // A blank key takes the preset's title.
            save(model, at: 1) { $0.title = " 강풍 " }
            let key = try #require(try store.load().slots(folder)[1])
            #expect(key.tile.title == "강풍")
            #expect(TileDraft(entry: key).preset?.item
                == HAPreset(entityID: "scene.cool", title: "강풍", visible: true, controlLocked: true))
            model.draft.preset = preset("scene.heat", title: "난방", locked: true)
            #expect(model.draft.title == "강풍" && model.draft.preset?.item.controlLocked == false)
            model.revertDraft()
            model.draft.visible = false
            #expect(model.draft.preset?.item.visible == false && model.draft.preset?.item.controlLocked == false)

            // Ordinary keys fit in the folder, but presets do not fit elsewhere.
            save(model, at: 2) { $0.ha = HABinding(serverID: server, entityID: "light.a") }
            #expect(model.selectedEntry?.ha?.entityID == "light.a")
            model.goBack()
            let before = model.layout
            save(model, at: 5) { $0.preset = preset("scene.cool", title: "냉방") }
            #expect(model.layout == before && model.isDirty && model.status.kind == .failure)
        }
    }

    /// A v4 file is converted once, and its presets are edited as ordinary keys afterwards.
    @Test func convertedPresetsAreEditable() throws {
        try usingStore { model, store, url in
            let blanks = Array(repeating: "null", count: 14).joined(separator: ",")
            let v4 = #"""
            {"version":4,"board":{"pages":["00000000-0000-0000-0000-000000000000"],
            "normalStart":"00000000-0000-0000-0000-000000000000","lockedStart":"00000000-0000-0000-0000-000000000000",
            "panels":[{"id":"00000000-0000-0000-0000-000000000000","slots":[
            {"tile":{"title":"AC","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":true,
            "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":true,
            "presets":[{"entityID":"scene.example","title":"냉방","visible":true,"controlLocked":true},null,null,null,null,null],
            "presetPositions":[14,2,3,6,7,8]}}}},
            """# + blanks + "]}]}}"
            try Data(v4.utf8).write(to: url)
            model.reload()
            #expect(!model.isProtected && !model.layout.usesCommonTiming)
            #expect(model.draft.ha?.presets.allSatisfy { $0 == nil } == true)
            model.follow(0, longPress: true)
            let folder = model.page
            #expect(model.tile(at: 14)?.title == "냉방")
            #expect(model.acceptDrop([model.dragPayload(for: 14)], at: 5))
            save(model, at: 5) { $0.title = "제습" }
            let key = try #require(try store.load().slots(folder)[5])
            #expect(TileDraft(entry: key).preset?.item
                == HAPreset(entityID: "scene.example", title: "제습", visible: true, controlLocked: true))
        }
    }

    // MARK: Shared folders and navigation

    @Test func oneFolderIsEditedFromTwoPages() throws {
        try usingStore { model, store, _ in
            let first = model.page
            let folder = try #require(model.createFolder(name: "공용"))
            model.select(3)
            model.chooseKind(.folder)
            model.draft.child = folder
            model.saveDraft()
            model.addPage()
            let second = model.page
            save(model, at: 7) { $0.action = .folder(folder) }
            #expect(model.layout.references(to: folder).count == 2)

            model.navigate(to: first)
            model.follow(3)
            model.select(2)
            model.draft.title = "함께"
            model.follow(0)
            #expect(model.page == first && model.selection == 3)

            model.navigate(to: second)
            model.follow(7)
            #expect(model.page == folder && model.hasDraft(at: 2))
            model.select(2)
            model.saveDraft()
            model.follow(0)
            #expect(model.page == second && model.selection == 7)
            model.navigate(to: first)
            save(model, at: 3) { $0.title = "이름"; $0.symbol = "star" }
            #expect(model.selectedEntry?.child == folder)
            #expect(model.label(for: folder) == "공용")
            model.follow(3)
            #expect(model.tile(at: 2)?.title == "함께")
            #expect(try store.load() == model.layout)

            // AC-052. Ordinary folders let keys trade places too, but never with Back.
            save(model, at: 1) { $0.title = "다른" }
            #expect(!model.acceptDrop([model.dragPayload(for: 1)], at: 0))
            #expect(!model.acceptDrop([model.dragPayload(for: 0)], at: 9))
            #expect(model.acceptDrop([model.dragPayload(for: 1)], at: 2))
            #expect(model.tile(at: 1)?.title == "함께" && model.tile(at: 2)?.title == "다른")
            #expect(model.acceptDrop([model.dragPayload(for: 1)], at: 9))
        }
    }

    @Test func copyHereDetachesTheWholeSubtree() throws {
        try usingStore { model, store, _ in
            let root = model.page
            let outer = try #require(model.createFolder(name: "바깥"))
            let inner = try #require(model.createFolder(name: "안"))
            save(model, at: 1) { $0.action = .nextPage; $0.longAction = .folder(outer) }
            save(model, at: 2) { $0.action = .folder(outer) }
            model.follow(2)
            save(model, at: 5) { $0.action = .folder(inner) }
            model.goBack()

            model.select(1)
            model.draft.title = "입력 중"
            let before = model.layout
            model.copyHere(longPress: true)
            #expect(model.layout == before)
            model.revertDraft()
            model.copyHere(longPress: false) // The tap does not open a folder.
            #expect(model.layout == before)

            model.copyHere(longPress: true)
            let copy = try #require(folderID(model.selectedEntry?.longAction))
            #expect(copy != outer && model.selectedEntry?.action == .nextPage)
            #expect(folderID(model.layout.slots(root)[2]?.action) == outer)
            #expect(model.label(for: copy) == "바깥 복사")
            let innerCopy = try #require(folderID(model.layout.slots(copy)[5]?.action))
            #expect(innerCopy != inner && model.layout.folderIDs.count == 4)

            model.follow(1, longPress: true)
            model.follow(5)
            #expect(model.page == innerCopy)
            save(model, at: 8) { $0.title = "사본만" }
            let saved = try store.load()
            #expect(saved.slots(innerCopy)[8] != nil && saved.slots(inner)[8] == nil)
        }
    }

    @Test func managerOpensUnusedFoldersAndDeletesOnlyThose() throws {
        try usingStore { model, _, _ in
            let root = model.page
            let used = try #require(model.createFolder(name: "사용"))
            let unused = try #require(model.createFolder(name: "미사용"))
            #expect(model.createFolder(name: "  ") == nil)
            save(model, at: 6) { $0.action = .folder(used) }
            model.navigate(to: unused)
            // No key opens this folder, but Back still leads to where it was opened.
            #expect(model.slots[0]?.kind == .back)
            #expect(model.linkOpens(0, longPress: false) && !model.linkOpens(0, longPress: true))
            model.follow(0)
            #expect(model.page == root && !model.canGoBack)
            model.navigate(to: unused)
            model.navigate(to: used)
            #expect(model.page == used)
            model.follow(0)
            #expect(model.page == root && model.selection == 6 && !model.canGoBack)

            let before = model.layout
            model.deleteFolder(used)
            #expect(model.layout == before && model.status.kind == .failure)
            model.renameFolder(unused, name: "새 이름")
            #expect(model.label(for: unused) == "새 이름")

            // AC-046. An unsaved link keeps the folder, and so does unsaved input inside it.
            model.select(8)
            model.draft.title = "연결 예정"
            model.draft.action = .folder(unused)
            model.navigate(to: unused)
            model.select(2)
            model.draft.title = "안쪽 입력"
            let linked = model.layout
            model.deleteFolder(unused)
            #expect(model.layout == linked && model.status.kind != .success)
            #expect(model.page == unused && model.draft.title == "안쪽 입력")
            model.follow(0)
            #expect(model.page == root && model.selection == 8)
            #expect(model.draft.title == "연결 예정" && model.draft.action == .folder(unused))

            model.draft.action = nil
            model.navigate(to: unused)
            model.deleteFolder(unused)
            #expect(model.layout == linked && model.hasDraft(at: 2))

            // Once both are resolved, deleting the open folder returns to where it was opened.
            model.select(2)
            model.revertDraft()
            model.deleteFolder(unused)
            #expect(model.page == root && model.selection == 8)
            #expect(model.draft.title == "연결 예정" && model.draft.action == nil)
            #expect(model.layout.folderIDs == [used])
        }
    }

    @Test func lockedPreviewReachesPresetsOnlyThroughTheirClimate() throws {
        try usingStore(allowingExposure: true) { model, _, _ in
            let root = model.page
            save(model, at: 3) { $0.visible = true; $0.ha = climate("a", locked: true) }
            let folder = try #require(folderID(model.selectedEntry?.longAction))
            save(model, at: 4) { $0.visible = true; $0.action = .folder(folder) }
            model.follow(4)
            #expect(model.page == folder)
            save(model, at: 1) { $0.visible = true; $0.preset = preset("scene.cool", title: "냉방", locked: true) }

            // While the page is off, no permission of its keys leads anywhere.
            model.activeProfile = .locked
            #expect(model.page == root && model.occupiedCount == 0)
            model.follow(3, longPress: true)
            #expect(model.page == root)
            model.activeProfile = .normal
            #expect(model.setPageLocked(root, enabled: true))

            model.activeProfile = .locked
            #expect(model.page == root && !model.canGoBack && model.occupiedCount == 2)
            model.navigate(to: folder)
            #expect(model.page == root)
            model.follow(4)
            #expect(model.page == root)
            model.follow(3)
            #expect(model.page == root) // The tap controls the climate, it opens nothing.
            model.follow(3, longPress: true)
            #expect(model.page == folder && model.tile(at: 1)?.title == "냉방")
            #expect(model.createFolder(name: "금지") == nil)
            model.follow(0)
            #expect(model.page == root)

            model.activeProfile = .normal
            save(model, at: 3) { $0.ha?.controlLocked = false }
            model.activeProfile = .locked
            #expect(model.tile(at: 3) != nil) // Still shown, only the way into its folder is gone.
            model.follow(3, longPress: true)
            #expect(model.page == root)
        }
    }

    // MARK: Long actions

    @Test func holdKeyRejectsLongAction() throws {
        try usingStore { model, _, _ in
            let before = model.layout
            save(model, at: 2) { $0.discord = DiscordBinding(.talk); $0.longAction = .nextPage }
            #expect(model.layout == before && model.isDirty && model.status.kind == .warning)
            model.draft.longAction = nil
            model.saveDraft()
            #expect(model.selectedEntry?.discord == DiscordBinding(.talk))
            save(model, at: 3) { $0.action = .nextPage; $0.longAction = .discord(DiscordBinding(.talk)) }
            #expect(model.selectedEntry == nil && model.isDirty)
        }
    }

    /// An existing board with a recording key, a climate key and a key without a built-in long press.
    private func useExistingBoard(_ model: EditorModel, _ store: BoardStore) throws {
        var board = model.layout
        board.usesCommonTiming = false
        var record = Entry(tile: Tile(title: "녹화", symbol: "star", colorIndex: 1))
        record.obs = .record
        try board.set(record, at: 1, on: model.page)
        record.suppressDefaultLong = true
        try board.set(record, at: 3, on: model.page)
        let folder = try board.createFolder(name: "거실", climate: climate("a"))
        var ac = Entry(tile: Tile(title: "에어컨", symbol: "star", colorIndex: 1))
        ac.ha = climate("a")
        ac.longAction = .folder(folder)
        try board.set(ac, at: 2, on: model.page)
        try store.save(board)
        model.reload()
    }

    @Test func firstLongActionWaitsForConsentToNewTiming() throws {
        try usingStore { model, store, url in
            try useExistingBoard(model, store)
            // The default climate folder already existed, so it needs no consent.
            save(model, at: 4) { $0.ha = climate("b") }
            #expect(model.timingComparison == nil && !model.isDirty)

            let original = try Data(contentsOf: url)
            save(model, at: 8) { $0.title = "이동"; $0.longAction = .nextPage }
            let text = try #require(model.timingComparison)
            for part in ["페이지 1 · 9번 ‘이동’", "페이지 1 · 2번 ‘녹화’", "파일 분할 → 녹화 중지", "1.50초", "4.00초",
                         "페이지 1 · 3번 ‘에어컨’", "페이지 1 · 5번", "0.65초", "0.30초", "1.00초"] {
                #expect(text.contains(part), "\(part)")
            }
            #expect(!text.contains("페이지 1 · 4번")) // It acts on press, so nothing changes.
            #expect(try Data(contentsOf: url) == original)
            #expect(!model.layout.usesCommonTiming && model.selectedEntry == nil)

            model.cancelTimingChange()
            model.confirmTimingChange()
            #expect(model.timingComparison == nil && model.isDirty)
            #expect(try Data(contentsOf: url) == original)

            // Input changed after the comparison was shown is never saved with it.
            model.saveDraft()
            model.draft.title = "바뀜"
            model.confirmTimingChange()
            #expect(try Data(contentsOf: url) == original)

            model.saveDraft()
            model.confirmTimingChange()
            #expect(model.timingComparison == nil && !model.isDirty)
            let saved = try store.load()
            #expect(saved.usesCommonTiming && saved.slots(model.page)[8]?.longAction == .nextPage)
            save(model, at: 9) { $0.longAction = .previousPage }
            #expect(model.timingComparison == nil && !model.isDirty)
        }
    }

    @Test func failedSaveChangesNothing() throws {
        try usingStore { model, store, url in
            try useExistingBoard(model, store)
            save(model, at: 8) { $0.title = "이동"; $0.longAction = .nextPage }
            let before = model.layout
            let dir = url.deletingLastPathComponent().path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir) }
            model.confirmTimingChange()
            #expect(model.layout == before && model.isDirty && !model.isProtected)
            #expect(model.createFolder(name: "실패") == nil)
            model.select(2)
            model.copyHere(longPress: true)
            #expect(model.layout == before && model.status.kind == .failure)
            #expect(try store.load() == before)

            // An outside change also blocks the save, with the input kept.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            var other = before
            _ = try other.addPage()
            try store.save(other)
            model.select(8)
            model.saveDraft()
            model.confirmTimingChange()
            #expect(model.isProtected && model.layout == before && model.isDirty)
            #expect(try store.load() == other)
        }
    }
}
