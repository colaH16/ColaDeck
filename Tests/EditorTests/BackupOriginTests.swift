import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Export folder names and password authentication. No real vault or user folder involved.
struct BackupOriginTests {
    private struct Denied: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    private typealias Object = [String: Any]

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var folder: URL { root.appending(path: "shared") }
    private var catalog: URL { root.appending(path: "local/catalog.json") }
    private var single: BackupPolicy {
        BackupPolicy(localCount: 1, localDays: 0, folder: folder, folderCount: 1, folderDays: 0, encrypted: false)
    }

    private func archive(_ computer: String?, at name: String = "local", grid: DeckGrid = .mk2) -> BackupArchive {
        BackupArchive(root: root.appending(path: name), grid: grid, vault: Denied(), computerName: { computer })
    }
    private func payload(_ grid: DeckGrid = .mk2) -> BackupPayload {
        BackupPayload(board: Board(first: [], grid: grid),
                      settings: BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!, grid: grid))
    }
    private func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    private func cleanup() { try? FileManager.default.removeItem(at: root) }
    private func folders() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }
    private func fields(_ url: URL? = nil) throws -> Object {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url ?? catalog)) as? Object)
    }
    private func device(_ url: URL? = nil) throws -> String {
        let object = try fields(url)
        return try #require(object["device"] as? String)
    }
    /// `nil` turns every record into one written by an older version.
    private func rewriteComputer(_ value: String?) throws {
        var object = try fields()
        var records = try #require(object["records"] as? [Object])
        for i in records.indices { records[i]["computer"] = value }
        object["records"] = records
        try JSONSerialization.data(withJSONObject: object).write(to: catalog, options: .atomic)
    }
    private func exported(_ entry: BackupEntry, in name: String) -> URL {
        folder.appending(path: name).appending(path: entry.url.lastPathComponent)
    }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test(arguments: [
        (nil, "Mac"), ("", "Mac"), (" . ", "Mac"), ("..", "Mac"), ("\u{202E}\u{200B}", "Mac"),
        ("../../etc", "etc"), ("/tmp/x", "tmp-x"), ("a/b:c\\d", "a-b-c-d"), ("a*b?c\"d<e>f|g", "a-b-c-d-e-f-g"),
        (".hidden", "hidden"), ("A\u{0}B\n\tC", "A B C"), ("A\u{202E}B\u{2066}C", "ABC"),
        ("Cola’s MacBook Pro", "Cola’s MacBook Pro"), ("콜라의 Mac", "콜라의 Mac")
    ] as [(String?, String)])
    func sanitizesNames(input: String?, expected: String) throws {
        let result = BackupOrigin.sanitized(input)
        #expect(Array(result.utf8) == Array(expected.utf8))
        #expect(Array(BackupOrigin.sanitized(result).utf8) == Array(result.utf8))
        let id = UUID()
        #expect(try BackupOrigin.folder(computer: result, grid: .d200, device: id)
                == "\(expected) - D200 - \(id.uuidString)")
    }

    @Test func boundsBothNormalizationForms() throws {
        let korean = "콜라의 맥북"
        let decomposed = korean.decomposedStringWithCanonicalMapping
        #expect(Array(BackupOrigin.sanitized(decomposed).utf8) == Array(korean.utf8))
        #expect(throws: BackupArchiveError.storage) {
            try BackupOrigin.folder(computer: decomposed, grid: .mk2, device: UUID())
        }
        for long in [String(repeating: "한", count: 400), String(repeating: "a", count: 400),
                     String(repeating: "👩🏽", count: 400)] {
            let name = BackupOrigin.sanitized(long)
            #expect(long.hasPrefix(name) && name != "Mac")
            let component = try BackupOrigin.folder(computer: name, grid: .d200, device: UUID())
            #expect(component.utf8.count <= 255)
            #expect(component.decomposedStringWithCanonicalMapping.utf8.count <= 255)
        }
        #expect(BackupOrigin.sanitized("a" + String(repeating: "\u{0301}", count: 400)) == "Mac")
    }

    @Test func rejectsUnsafeComponents() throws {
        try prepare()
        defer { cleanup() }
        let parent = try BackupDirectory(folder)
        for name in ["", ".", "..", "../escape", "a/b", "/tmp", "a\u{0}b", String(repeating: "a", count: 256)] {
            #expect(throws: BackupArchiveError.storage) { try parent.child(name, create: true) }
        }
        #expect(throws: BackupArchiveError.storage) { try parent.child("missing", create: false) }
        #expect(try folders().isEmpty)
    }

    @Test func namesEachModelAndFallsBack() async throws {
        try prepare()
        defer { cleanup() }
        let mk2 = archive("Studio"), d200 = archive(nil, at: "d200", grid: .d200)
        try await mk2.save(payload(), kind: .manual, policy: single)
        try await d200.save(payload(.d200), kind: .manual, policy: single)
        try await mk2.flush(policy: single, password: nil)
        try await d200.flush(policy: single, password: nil)
        let id = try device(), other = try device(root.appending(path: "d200/catalog.json"))
        #expect(try folders() == ["Studio - MK.2 - \(id)", "Mac - D200 - \(other)"])
    }

    @Test func retryKeepsTheNameStoredWhenQueued() async throws {
        defer { cleanup() }
        let entry = try await archive("Before").save(payload(), kind: .manual, policy: single)
        let object = try fields()
        let records = try #require(object["records"] as? [Object])
        #expect(records.first?["computer"] as? String == "Before")
        let renamed = archive("After")
        await #expect(throws: BackupArchiveError.storage) { try await renamed.flush(policy: single, password: nil) }
        try prepare()
        try await renamed.flush(policy: single, password: nil)
        let id = try device()
        let name = "Before - MK.2 - \(id)"
        #expect(try folders() == [name])
        #expect(exists(exported(entry, in: name)))
    }

    @Test func pruningFollowsEachRecordAcrossLegacyAndRenamedFolders() async throws {
        try prepare()
        defer { cleanup() }
        let first = try await archive("One").save(payload(), kind: .automatic, policy: single)
        try rewriteComputer(nil)
        try await archive("One").flush(policy: single, password: nil)
        let id = try device()
        let legacy = "ColaDeck-\(id)", one = "One - MK.2 - \(id)", two = "Two - MK.2 - \(id)"
        #expect(try folders() == [legacy])
        #expect(exists(exported(first, in: legacy)))

        let second = try await archive("One").save(payload(), kind: .automatic, policy: single)
        try await archive("One").flush(policy: single, password: nil)
        #expect(!exists(exported(first, in: legacy)))
        #expect(exists(exported(second, in: one)))

        // The user removed the previous folder. Cleanup must not bring it back.
        try FileManager.default.removeItem(at: folder.appending(path: one))
        let third = try await archive("Two").save(payload(), kind: .automatic, policy: single)
        try await archive("Two").flush(policy: single, password: nil)
        #expect(try folders() == [legacy, two])

        // A replaced file is not ours to delete, whatever its folder is called.
        let replaced = exported(third, in: two)
        try Data("foreign".utf8).write(to: replaced)
        let fourth = try await archive("One").save(payload(), kind: .automatic, policy: single)
        try await archive("One").flush(policy: single, password: nil)
        #expect(try Data(contentsOf: replaced) == Data("foreign".utf8))
        #expect(exists(exported(fourth, in: one)))
    }

    @Test func pendingLegacyAndNamedRecordsUseTheirOwnFolders() async throws {
        try prepare()
        defer { cleanup() }
        let store = archive("New")
        let old = try await store.save(payload(), kind: .manual, policy: single)
        try rewriteComputer(nil)
        let new = try await store.save(payload(), kind: .manual, policy: single)
        try await store.flush(policy: single, password: nil)
        let id = try device()
        #expect(exists(exported(old, in: "ColaDeck-\(id)")))
        #expect(exists(exported(new, in: "New - MK.2 - \(id)")))
        #expect(try folders().count == 2)
    }

    @Test(arguments: ["", "..", "../escape", "a/b", "a\u{202E}b", "a\nb", ".hidden", "\u{1112}\u{1161}\u{11AB}"])
    func invalidStoredNamesNeverReachTheFolder(value: String) async throws {
        try prepare()
        defer { cleanup() }
        let store = archive("Safe")
        try await store.save(payload(), kind: .manual, policy: single)
        try rewriteComputer(value)
        await #expect(throws: BackupArchiveError.storage) { try await store.flush(policy: single, password: nil) }
        #expect(try folders().isEmpty)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(Set(siblings) == ["local", "shared"])
        #expect(try await store.status(policy: single).pending == 1)
    }

    @Test func linkedFolderIsNotFollowed() async throws {
        try prepare()
        defer { cleanup() }
        let manager = FileManager.default
        let outside = root.appending(path: "outside")
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        let store = archive("Linked")
        try await store.save(payload(), kind: .manual, policy: single)
        let id = try device()
        try manager.createSymbolicLink(at: folder.appending(path: "Linked - MK.2 - \(id)"),
                                       withDestinationURL: outside)
        await #expect(throws: BackupArchiveError.storage) { try await store.flush(policy: single, password: nil) }
        #expect(try manager.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func passwordAuthenticationIsIndependentOfTrust() async throws {
        try prepare()
        defer { cleanup() }
        let owner = archive("Owner"), stranger = archive("Owner", at: "stranger")
        var policy = single
        policy.encrypted = true
        let entry = try await owner.save(payload(), kind: .manual, policy: policy)
        try await owner.flush(policy: policy, password: "암호")
        let id = try device()
        let sealed = exported(entry, in: "Owner - MK.2 - \(id)")

        let own = try await owner.read(sealed, password: "암호")
        #expect(own.trusted && own.passwordAuthenticated)
        let foreign = try await stranger.read(sealed, password: "암호")
        #expect(!foreign.trusted && foreign.passwordAuthenticated)

        // A password supplied for a plain file proves nothing.
        for password in [nil, "암호"] as [String?] {
            let local = try await owner.read(entry.url, password: password)
            #expect(local.trusted && !local.passwordAuthenticated)
            let copy = try await stranger.read(entry.url, password: password)
            #expect(!copy.trusted && !copy.passwordAuthenticated)
        }
        for password in [nil, "", "wrong"] as [String?] {
            await #expect(throws: BackupArchiveError.password) { try await stranger.read(sealed, password: password) }
        }
        var bytes = try Data(contentsOf: sealed)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: sealed)
        await #expect(throws: BackupArchiveError.password) { try await owner.read(sealed, password: "암호") }
    }
}
