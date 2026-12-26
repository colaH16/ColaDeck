import Foundation
import DeckCore

// MARK: - Untrusted text

enum ElgatoText {
    /// Makes text from a profile safe to show on one line: no control or direction characters, and a limit.
    static func clean(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        // Also bounds how many marks can be stacked on one character.
        for scalar in text.unicodeScalars.prefix(limit * 8) {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                scalars.append(" ")
            case .format where scalar.value != 0x200D: // The joiner is part of many emoji.
                continue
            case .privateUse, .surrogate, .unassigned:
                continue
            default:
                scalars.append(scalar)
            }
        }
        let line = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    /// A name to show, or nil if there is none or only an internal ID.
    static func name(_ text: String) -> String? {
        let name = clean(text, limit: 60)
        return name.isEmpty || UUID(uuidString: name) != nil ? nil : name
    }

    static func message(for error: any Error) -> String {
        // The descriptions of `DeckError` are not meant for users.
        if !(error is DeckError), let text = (error as? any LocalizedError)?.errorDescription {
            let line = clean(text, limit: 200)
            if !line.isEmpty { return line }
        }
        return "Elgato 설정을 가져올 수 없습니다. 이전 배치를 유지합니다."
    }
}

// MARK: - Profiles on this Mac

struct ElgatoProfile: Identifiable, Equatable, Sendable {
    private struct Manifest: Decodable {
        let name: String?
        enum CodingKeys: String, CodingKey { case name = "Name" }
    }

    private static let sizeLimit = 1024 * 1024
    /// Profiles past this many are still listed, but without their names.
    private static let namedLimit = 256

    let url: URL
    let name: String
    var id: URL { url }

    /// Sorted by name. Equal names get a number, so folder names never have to be shown.
    static func named(_ urls: [URL]) -> [ElgatoProfile] {
        let found = urls.enumerated().map { index, url in
            ElgatoProfile(url: url, name: (index < namedLimit ? storedName(in: url) : nil) ?? "이름 없는 프로필")
        }
        let sorted = found.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.url.path < $1.url.path : order == .orderedAscending
        }
        var uses: [String: Int] = [:]
        return sorted.map { profile in
            let count = uses[profile.name, default: 0] + 1
            uses[profile.name] = count
            return count == 1 ? profile : ElgatoProfile(url: profile.url, name: "\(profile.name) (\(count))")
        }
    }

    /// Reads only the main manifest, with a size limit and without following links.
    private static func storedName(in folder: URL) -> String? {
        // `path` has no trailing slash, which would make the system follow a link.
        let root = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return nil }
        defer { _ = close(root) }
        let descriptor = openat(root, "manifest.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? file.read(upToCount: sizeLimit + 1), data.count <= sizeLimit,
              let name = (try? JSONDecoder().decode(Manifest.self, from: data))?.name else { return nil }
        return ElgatoText.name(name)
    }
}

// MARK: - Preview

/// What an import would add. Holds no board, and changes nothing by itself.
struct ElgatoPreview: Sendable {
    enum Status: CaseIterable, Sendable {
        case ready, review, unsupported
    }

    struct Row: Identifiable, Equatable, Sendable {
        let id: Int
        let location: String
        let title: String
        let detail: String
        let status: Status
        let canApprove: Bool
    }

    let rows: [Row]
    let pageCount: Int
    let folderCount: Int
    /// Returns the board with the new pages, given the approved rows.
    let applying: @Sendable (Board, Set<Int>) throws -> Board

    var approvable: Set<Int> { Set(rows.filter(\.canApprove).map(\.id)) }

    func count(_ status: Status) -> Int { rows.filter { $0.status == status }.count }
}

extension ElgatoPreview {
    init(_ source: ElgatoImport) {
        let rows = source.rows.map { row in
            let status: Status = switch row.status {
            case .ready: .ready
            case .review: .review
            case .unsupported: .unsupported
            }
            return Row(id: row.id, location: ElgatoText.clean(row.location, limit: 120),
                       title: ElgatoText.clean(row.title, limit: 80), detail: ElgatoText.clean(row.detail, limit: 1200),
                       status: status, canApprove: row.canApprove)
        }
        self.init(rows: rows, pageCount: source.pageCount, folderCount: source.folderCount,
                  applying: { try source.applying(to: $0, approved: $1) })
    }
}

/// Everything that touches files. Always called off the main thread; tests replace it.
struct ElgatoReader: Sendable {
    var list: @Sendable () throws -> [ElgatoProfile]
    var preview: @Sendable (URL) throws -> ElgatoPreview

    static let live = ElgatoReader(
        list: { ElgatoProfile.named(try ElgatoSource.localProfiles()) },
        preview: { ElgatoPreview(try ElgatoImport(manifests: try ElgatoSource.read($0))) }
    )
}

// MARK: - Append check

/// The last check before an import is saved, independent of how the board was made.
enum ElgatoAppend {
    enum Failure: LocalizedError, Equatable {
        case noPages, changesExisting, shownWhileLocked

        var errorDescription: String? {
            switch self {
            case .noPages: "가져올 페이지가 없습니다."
            case .changesExisting: "기존 배치나 설정이 바뀔 수 있어 가져오지 않았습니다."
            case .shownWhileLocked: "잠금 중에 보이는 키가 포함되어 가져오지 않았습니다."
            }
        }
    }

    /// Returns the first added page. Throws unless `next` only adds pages and folders to `old`,
    /// without anything that shows or works while locked.
    static func firstPage(of next: Board, after old: Board) throws -> UUID {
        guard next.pages.starts(with: old.pages),
              next.normalStart == old.normalStart, next.lockedStart == old.lockedStart,
              next.activeLockedStart == old.activeLockedStart,
              next.usesCommonTiming == old.usesCommonTiming, next.timing == old.timing, next.multis == old.multis
        else { throw Failure.changesExisting }
        let existing = old.pages + old.folderIDs
        for id in existing {
            guard next.contains(id), next.slots(id) == old.slots(id), next.folderName(id) == old.folderName(id),
                  next.pageName(id) == old.pageName(id),
                  next.climateSource(id) == old.climateSource(id) else { throw Failure.changesExisting }
        }
        let known = Set(existing)
        guard next.lockedPages.filter(known.contains) == old.lockedPages else { throw Failure.changesExisting }
        guard let first = next.pages.dropFirst(old.pages.count).first else { throw Failure.noPages }
        // New pages start switched off, even without a key that could show.
        guard next.lockedPages == old.lockedPages else { throw Failure.shownWhileLocked }
        for id in next.pages + next.folderIDs where !known.contains(id) {
            // Page and Back keys are always visible, and folder keys only follow their contents.
            let isShown = next.slots(id).compactMap { $0 }.contains {
                ($0.kind == .regular && $0.visible) || $0.serviceLocked == true || $0.display?.showLocked == true
                    || $0.homeStatusLocked || $0.longHomeStatusLocked
            }
            guard !isShown else { throw Failure.shownWhileLocked }
        }
        return first
    }
}

// MARK: - Session

/// Choosing, reviewing and applying one profile. Nothing is saved before `apply`.
@MainActor
final class ElgatoSession: ObservableObject {
    struct Review {
        let name: String
        let preview: ElgatoPreview
        /// The board the user is looking at. The import is only applied to this one.
        fileprivate(set) var board: Board
    }

    enum Phase {
        case choosing
        case reading(String)
        case review(Review)
    }

    @Published private(set) var phase = Phase.choosing
    @Published private(set) var profiles: [ElgatoProfile] = []
    @Published private(set) var isListing = false
    @Published private(set) var listFailure: String?
    /// The rows whose actions the user allowed. Always starts empty.
    @Published private(set) var approved: Set<Int> = []
    @Published private(set) var notice: EditorStatus?
    @Published private(set) var isFinished = false

    /// A result counts only while its task is not cancelled. Both are checked on the main actor.
    private(set) var listing: Task<Void, Never>?
    private(set) var reading: Task<Void, Never>?

    private let model: EditorModel
    private let reader: ElgatoReader
    private var isClosed = false

    init(model: EditorModel, reader: ElgatoReader = .live) {
        self.model = model
        self.reader = reader
    }

    var review: Review? {
        if case .review(let review) = phase { review } else { nil }
    }

    var isChoosing: Bool {
        if case .choosing = phase { !isClosed } else { false }
    }

    /// Whether the board changed since the review started, other than by this import.
    var isStale: Bool { !isFinished && review.map { $0.board != model.layout } ?? false }

    /// Why the import cannot be applied right now, apart from a stale board.
    var blocker: String? {
        if model.isProtected { return "지금은 배치를 저장할 수 없습니다." }
        if model.preview { return "잠금 미리보기에서는 가져올 수 없습니다. ‘배치 편집’으로 돌아가세요." }
        if model.hasUnsavedInput { return "저장하지 않은 키가 있습니다. 이 창을 닫고 먼저 저장하거나 되돌리세요." }
        if review?.preview.pageCount == 0 { return "가져올 페이지가 없습니다." }
        return nil
    }

    var canApply: Bool { review != nil && !isStale && blocker == nil && !isFinished && !isClosed }

    // MARK: Choosing

    func loadProfiles() {
        guard !isClosed else { return }
        listing?.cancel()
        isListing = true
        listFailure = nil
        let list = reader.list
        listing = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try list() } }.value
            guard !Task.isCancelled, let self else { return }
            isListing = false
            switch result {
            case .success(let found):
                profiles = found
            case .failure(let error):
                profiles = []
                listFailure = ElgatoText.message(for: error)
            }
        }
    }

    /// Reads a profile for review. A read that is still running is dropped.
    func open(_ url: URL, name: String) {
        guard !isClosed, !isFinished else { return }
        reading?.cancel()
        approved = []
        notice = nil
        phase = .reading(name)
        let preview = reader.preview
        reading = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try preview(url) } }.value
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let preview):
                phase = .review(Review(name: name, preview: preview, board: model.layout))
            case .failure(let error):
                phase = .choosing
                notice = EditorStatus(kind: .failure, text: ElgatoText.message(for: error))
            }
        }
    }

    func chooseAnother() {
        guard !isFinished else { return }
        reading?.cancel()
        approved = []
        notice = nil
        phase = .choosing
    }

    /// Drops everything that is still running. The session cannot be used afterwards.
    func close() {
        isClosed = true
        listing?.cancel()
        reading?.cancel()
    }

    // MARK: Reviewing

    func setApproved(_ isOn: Bool, row id: Int) {
        guard let review, !isFinished, review.preview.approvable.contains(id) else { return }
        notice = nil
        if isOn { approved.insert(id) } else { approved.remove(id) }
    }

    /// Continues with the current board. Approvals have to be given again.
    func reviewAgain() {
        guard var review, !isFinished else { return }
        review.board = model.layout
        approved = []
        notice = nil
        phase = .review(review)
    }

    func apply() {
        guard canApply, let review else { return }
        let allowed = approved.intersection(review.preview.approvable)
        let isApplied = model.applyElgatoImport(expected: review.board) { try review.preview.applying($0, allowed) }
        if isApplied {
            isFinished = true
        } else {
            notice = model.status
        }
    }
}
