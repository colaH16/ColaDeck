import DeckCore
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ColaDeck

/// AC-063 · Synthetic providers and temporary targets only. No Finder or app interaction.
struct FinderDropTests {
    @Test func exactlyOneFileProvider() {
        let file = NSItemProvider(object: NSURL(fileURLWithPath: "/tmp/test.txt"))
        let text = NSItemProvider(object: "file:///tmp/test.txt" as NSString)
        #expect(FinderDrop.singleItem([file]) === file)
        #expect(FinderDrop.singleItem([]) == nil)
        #expect(FinderDrop.singleItem([text]) == nil)
        #expect(FinderDrop.singleItem([file, file]) == nil)
        #expect(FinderDrop.singleItem([file, text]) == nil)
    }

    @Test func localTargetsOnly() {
        let app = URL(filePath: "/Applications/테스트 앱.app", directoryHint: .isDirectory)
        for kind in LocalKind.allCases {
            let expected = kind == .app || kind == .quit
            for data in [app.dataRepresentation, Data(app.absoluteString.utf8)] {
                #expect((FinderDrop.target(data, kind: kind) == app) == expected)
            }
        }
        for value in ["https://example.com/a.txt", "file://example.com/a.txt", "file:relative.txt",
                      "file:///tmp/a.txt?test", "file:///tmp/a.txt#test", "file:///tmp/a%00.txt",
                      "file:///tmp/a%2fb.txt", "/tmp/a.txt"] {
            #expect(FinderDrop.target(Data(value.utf8), kind: .file) == nil)
        }
        #expect(FinderDrop.target(Data([0xff]), kind: .file) == nil)
    }

    // AC-063 · AC-064
    @Test func panelChecksStillRejectWrongKindsAndLinks() async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let file = folder.appending(path: "한글 메모.txt", directoryHint: .notDirectory)
        try Data("sample".utf8).write(to: file)
        let link = folder.appending(path: "link.txt", directoryHint: .notDirectory)
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        let fake = folder.appending(path: "fake.app", directoryHint: .isDirectory)
        try manager.createDirectory(at: fake, withIntermediateDirectories: false)

        func accepted(_ url: URL, as kind: LocalKind) async -> Bool {
            guard let target = FinderDrop.target(url.dataRepresentation, kind: kind),
                  let choice = kind.action(for: target),
                  let action = await kind.resolve(choice, replacing: nil) else { return false }
            return await action.targetState() == .usable
        }
        #expect(await accepted(file, as: .file))
        #expect(await accepted(folder, as: .folder))
        #expect(await !accepted(file, as: .folder))
        #expect(await !accepted(folder, as: .file))
        #expect(await !accepted(link, as: .file))
        #expect(await !accepted(fake, as: .app))
        #expect(await !accepted(fake, as: .quit))
    }

    @MainActor @Test func latePickCannotReplaceAnotherSlotActionOrLockedKey() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        let model = EditorModel(store: store)
        let original = model.layout
        let pick = LocalPick(.file("/tmp/test.txt"), longPress: false, in: model)
        model.select(1)
        model.assign(pick, state: .usable)
        #expect(!model.isDirty)
        model.select(0)
        model.activeProfile = .locked
        model.assign(pick, state: .usable)
        model.activeProfile = .normal
        #expect(!model.isDirty)
        model.draft.setLocal(.media(.mute), longPress: false)
        model.assign(pick, state: .usable)
        #expect(model.draft.action == .local(.media(.mute)))
        #expect(model.layout == original)
    }
}
