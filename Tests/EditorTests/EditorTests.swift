import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-004: exercise editor transitions without launching AppKit or connecting a device.
@MainActor
struct EditorTests {
    private func usingStore(_ check: (EditorModel, LayoutStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "layout.json")
        let store = LayoutStore(url: url)
        try check(EditorModel(store: store), store, url)
    }

    @Test func dragRejectsReplayAndCrossProfileMoves() throws {
        try usingStore { model, store, _ in
            let original = model.layout
            let first = model.dragPayload(for: 0)
            #expect(!model.acceptDrop(["external"], at: 4))
            #expect(!model.acceptDrop([first], at: 1))
            model.activeProfile = .locked
            #expect(!model.acceptDrop([first], at: 4))
            model.activeProfile = .normal
            #expect(!model.acceptDrop([first], at: 4))
            #expect(model.layout == original)
            let fresh = model.dragPayload(for: 0)
            #expect(model.acceptDrop([fresh], at: 4))
            #expect(!model.acceptDrop([fresh], at: 3))
            let reopened = EditorModel(store: store)
            #expect(reopened.tile(at: 4) == original.tiles(.normal)[0])
            #expect(reopened.tile(at: 0) == nil)
            #expect(reopened.layout.tiles(.locked) == original.tiles(.locked))
        }
    }

    @Test func draftsStayWithTheirKeys() throws {
        try usingStore { model, store, _ in
            model.draft.title = "테스트"
            model.activeProfile = .locked
            #expect(!model.isDirty)
            model.activeProfile = .normal
            model.select(4)
            model.draft.title = "새 키"
            let source = model.dragPayload(for: 0)
            #expect(!model.acceptDrop([source], at: 4))
            model.revertDraft()
            #expect(model.acceptDrop([source], at: 4))
            #expect(model.draft.title == "테스트")
            model.saveDraft()
            let saved = try store.load()
            #expect(saved.tiles(.normal)[4]?.title == "테스트")
            model.clearSelection()
            let cleared = try store.load()
            #expect(cleared.tiles(.normal)[4] == nil)
        }
    }

    @Test func rejectsExcessiveCombiningMarks() throws {
        try usingStore { model, _, _ in
            model.draft.title = "a" + String(repeating: "\u{301}", count: 600)
            #expect(!model.canSave)
        }
    }

    @Test func rejectsSymbolicLink() throws {
        try usingStore { _, store, url in
            let other = url.deletingLastPathComponent().appending(path: "other.json")
            try LayoutStore(url: other).save(.sample)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
            #expect(EditorModel(store: store).isProtected)
        }
    }

    @Test func rejectsOversizedButValidJSON() throws {
        try usingStore { _, store, url in
            try store.save(.sample)
            let initial = try store.load()
            #expect(initial == .sample)
            var data = try Data(contentsOf: url)
            data.append(Data(repeating: 32, count: 512 * 1024))
            try data.write(to: url, options: .atomic)
            #expect(EditorModel(store: store).isProtected)
        }
    }

    @Test func corruptOrChangedFileIsNotOverwritten() throws {
        try usingStore { model, store, url in
            let damaged = Data("broken".utf8)
            try damaged.write(to: url)
            #expect(EditorModel(store: store).isProtected)
            model.draft.title = "예시"
            model.saveDraft()
            #expect(model.isProtected)
            let preserved = try Data(contentsOf: url)
            #expect(preserved == damaged)
            try store.save(.sample)
            model.reload()
            #expect(!model.isProtected)
            var changed = Layout.sample
            try changed.set(nil, at: 0, in: .normal)
            try store.save(changed)
            model.clearSelection()
            #expect(model.isProtected)
            #expect(model.layout == .sample)
            let reread = try store.load()
            #expect(reread == changed)
        }
    }
}
