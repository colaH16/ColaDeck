import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// All files, defaults and sessions are private to each test. No window is shown.
@MainActor
struct BackupPasswordPromptTests {
    private struct NoVault: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    /// Holds a read until the test decides its result.
    @MainActor
    private final class Gate {
        private(set) var reads = 0
        private var waiting: CheckedContinuation<BackupRead, any Error>?

        func read() async throws -> BackupRead {
            reads += 1
            return try await withCheckedThrowingContinuation { waiting = $0 }
        }

        func started() async { while waiting == nil { await Task.yield() } }

        func finish(_ result: Result<BackupRead, any Error>) {
            waiting?.resume(with: result)
            waiting = nil
        }
    }

    @MainActor
    private final class Opened {
        var requests: [BackupPasswordRequest] = []
        var file: BackupRead?
    }

    private let file: BackupRead

    init() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        file = BackupRead(payload: BackupPayload(board: Board(first: []), settings: BackupGeneral(defaults)),
                          id: UUID(), trusted: false, digest: Data(), date: Date(timeIntervalSince1970: 1_000_000))
    }

    private func request(_ name: String = "example.coladeckbackup") -> BackupPasswordRequest {
        BackupPasswordRequest(url: URL(filePath: "/Volumes/Sample/" + name), destination: "MK.2",
                              listed: false, epoch: UUID())
    }

    @Test func failedAttemptKeepsTheFileAndRetryOpensItOnce() async throws {
        let flow = BackupPasswordFlow(), asked = request()
        #expect(flow.ask(asked, after: BackupProblem.password))
        #expect(flow.problem == nil && !flow.canSubmit)
        let opened = Opened()
        func submit(_ secret: String) async {
            flow.secret = secret
            await flow.submit { _, supplied in
                guard supplied == "right" else { throw BackupArchiveError.password }
                return file
            } accept: { request, read, supplied in
                #expect(read == file && supplied == "right")
                #expect(flow.request == nil && flow.secret.isEmpty)
                opened.requests.append(request)
            }?.value
        }
        await submit("wrong")
        #expect(flow.request == asked && opened.requests.isEmpty)
        #expect(flow.secret.isEmpty && !flow.checking && flow.problem != nil)
        await submit("right")
        #expect(opened.requests == [asked])
        #expect(flow.request == nil && !flow.checking && flow.problem == nil)
    }

    @Test func unreadableFileCanBeRetriedWithTheSamePassword() async {
        let flow = BackupPasswordFlow(), asked = request()
        #expect(flow.ask(asked, after: BackupProblem.password))
        flow.secret = "fixture"
        await flow.submit { _, _ in throw BackupArchiveError.storage } accept: { _, _, _ in
            Issue.record("Opened an unreadable file")
        }?.value
        #expect(flow.request == asked && flow.problem != nil)
        #expect(flow.secret == "fixture" && flow.canSubmit)
    }

    @Test func repeatedReturnStartsOneCheck() async {
        let flow = BackupPasswordFlow(), gate = Gate()
        let opened = Opened()
        func submit() -> Task<Void, Never>? {
            flow.submit { _, _ in try await gate.read() } accept: { request, _, _ in opened.requests.append(request) }
        }
        #expect(flow.ask(request(), after: BackupProblem.password))
        let empty = submit()
        #expect(empty == nil)
        flow.secret = "fixture"
        let first = submit()
        #expect(first != nil && flow.checking && !flow.canSubmit)
        let second = submit()
        #expect(second == nil)
        await gate.started()
        gate.finish(.success(file))
        await first?.value
        #expect(gate.reads == 1 && opened.requests.count == 1)
    }

    @Test(arguments: [true, false])
    func cancelledCheckCannotTouchTheNextRequest(succeeds: Bool) async {
        let flow = BackupPasswordFlow(), gate = Gate(), next = request("next.coladeckbackup")
        #expect(flow.ask(request(), after: BackupProblem.password))
        flow.secret = "fixture"
        let running = flow.submit { _, _ in try await gate.read() } accept: { _, _, _ in
            Issue.record("Delivered a cancelled check")
        }
        await gate.started()
        flow.cancel()
        #expect(flow.request == nil && flow.secret.isEmpty && !flow.checking)
        #expect(flow.ask(next, after: BackupProblem.password))
        flow.secret = "other"
        gate.finish(succeeds ? .success(file) : .failure(BackupArchiveError.password))
        await running?.value
        #expect(flow.request == next && flow.secret == "other")
        #expect(flow.problem == nil && flow.canSubmit)
    }

    @Test func lockEndsTheRequest() async {
        let flow = BackupPasswordFlow()
        #expect(flow.ask(request(), after: BackupProblem.password))
        flow.secret = "fixture"
        await flow.submit { _, _ in throw BackupProblem.locked } accept: { _, _, _ in
            Issue.record("Opened while locked")
        }?.value
        #expect(flow.request == nil && flow.secret.isEmpty && !flow.checking)
    }

    @Test func onlyPasswordErrorsAskAndAnOpenRequestIsNotReplaced() {
        let flow = BackupPasswordFlow(), first = request()
        #expect(!flow.ask(first, after: BackupArchiveError.invalid))
        #expect(!flow.ask(first, after: BackupProblem.locked))
        #expect(flow.request == nil)
        #expect(flow.ask(first, after: BackupArchiveError.keychain))
        #expect(flow.problem != nil)
        #expect(!flow.ask(request("next.coladeckbackup"), after: BackupArchiveError.password))
        #expect(flow.request == first)
        flow.cancel()
        #expect(flow.ask(first, after: BackupArchiveError.password))
        #expect(flow.problem != nil)
    }

    @Test func namesAndLocationsStayReadable() {
        let long = String(repeating: "긴 이름 ", count: 12) + ".coladeckbackup"
        #expect(request(long.decomposedStringWithCanonicalMapping).name.unicodeScalars.elementsEqual(long.unicodeScalars))
        #expect(request().folder == "/Volumes/Sample")
        #expect(request().location == "볼륨 › Sample")
        let home = "/Users/example"
        func location(_ path: String) -> String { BackupPasswordRequest.location(path, home: home) }
        #expect(location(home) == "홈")
        #expect(location(home + "/Documents/백업 폴더") == "홈 › Documents › 백업 폴더")
        #expect(location(home + "/Library/Mobile Documents/com~apple~CloudDocs/Deck") == "iCloud Drive › Deck")
        #expect(location(home + "/Library/CloudStorage/OneDrive/Deck") == "클라우드 저장소 › OneDrive › Deck")
        #expect(location("/Users/example2/Deck") == "이 Mac › Users › example2 › Deck")
        #expect(location("/") == "이 Mac")
    }

    @Test func encryptedFileOpensForPreviewOnlyAndNeverAcrossALock() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let coordinator = BackupCoordinator(archive: BackupArchive(root: root.appending(path: "archive"), vault: NoVault()),
                                            defaults: defaults, session: { .unlocked })
        let document = BackupDocument(id: UUID(), date: Date(timeIntervalSince1970: 1_000_000), kind: .manual,
                                      payload: file.payload)
        let name = "example.coladeckbackup"
        try BackupDirectory(root, create: true).write(BackupDocument.seal(document.encode(), password: "fixture"), name: name)
        let url = root.appending(path: name), epoch = coordinator.lockEpoch
        let flow = BackupPasswordFlow()
        do {
            _ = try await coordinator.read(url, password: "", epoch: epoch)
            Issue.record("Opened without a password")
        } catch {
            #expect(flow.ask(BackupPasswordRequest(url: url, destination: "MK.2", listed: false, epoch: epoch), after: error))
        }
        let opened = Opened()
        for secret in ["wrong", "fixture"] {
            #expect(opened.file == nil && flow.request?.url == url)
            flow.secret = secret
            await flow.submit { request, supplied in
                try await coordinator.read(request.url, password: supplied, epoch: request.epoch)
            } accept: { _, read, _ in opened.file = read }?.value
        }
        #expect(opened.file?.payload == file.payload && opened.file?.passwordAuthenticated == true)
        #expect(!coordinator.restoring && coordinator.message == nil)

        let running = Task { try await coordinator.read(url, password: "fixture", epoch: epoch) }
        await Task.yield()
        coordinator.locked()
        await #expect(throws: BackupProblem.locked) { try await running.value }
        await #expect(throws: BackupProblem.locked) {
            try await coordinator.read(url, password: "fixture", epoch: epoch)
        }
    }
}
