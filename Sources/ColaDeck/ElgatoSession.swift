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

    struct Reason: Equatable, Sendable {
        let kind: ElgatoImport.Reason.Kind
        let message: String
        var stepIndex: Int? = nil

        var title: String {
            switch kind {
            case .unsupported: "실행 불가"
            case .behaviorChange: "동작 변경"
            case .actionLoss: "동작 누락"
            case .targetCheck: "대상 확인"
            case .appearance: "표시 차이"
            case .connection: "연결 안내"
            }
        }
    }

    struct Row: Identifiable, Equatable, Sendable {
        let id: Int
        let location: String
        let title: String
        /// What the key does in Stream Deck, and here once it is imported and approved.
        let before: String
        let after: String
        var reasons: [Reason] = []
        let status: Status
        let canApprove: Bool
        var appTarget: AppTarget? = nil
        var draft: ImportDraft? = nil
        var icon: AppIcon? = nil

        /// Rebuild the reasons from the current selection. Original targets and unresolved
        /// steps can become stale, but display differences still apply to the same key.
        func editing(_ selection: ImportDraft) -> Row? {
            guard let draft, selection.isValid, selection.matchesShape(of: draft) else { return nil }
            var details = reasons.filter { $0.kind == .appearance }
            let result: String
            switch (draft, selection) {
            case (.media, .media(let action)):
                if let action {
                    result = "미디어 · " + action.title
                    let volume = action == .volumeDown || action == .volumeUp
                    details.append(Reason(kind: .behaviorChange, message: volume
                        ? "직접 고른 동작으로 음량을 한 번에 5%p씩 조절합니다." : "직접 고른 미디어 동작을 연결합니다."))
                } else {
                    result = "동작 없이 자리와 제목만 남습니다."
                    details.append(Reason(kind: .unsupported, message: "미디어 동작을 직접 고르세요."))
                }
            case (.multi(let original), .multi(let steps)):
                result = selection.isComplete ? "다중 동작 · 아래 \(steps.count)단계를 순서대로 실행합니다."
                    : "미완성 다중 동작 · 어느 단계도 실행하지 않습니다."
                details.append(Reason(kind: .behaviorChange, message: "수정한 동작과 전체 실행 순서를 확인하세요."))
                if selection.delayExceedsLimit {
                    details.append(Reason(kind: .unsupported, message: "대기 시간 합계를 60초 미만으로 줄이세요."))
                }
                for (index, step) in steps.enumerated() {
                    if original[index] == step {
                        details.append(contentsOf: reasons.filter { $0.stepIndex == index })
                        continue
                    }
                    let prefix = "\(index + 1)단계 · "
                    guard let command = step.command else {
                        details.append(Reason(kind: .unsupported, message: prefix + (step.kind == .unsupported
                            ? "지원하지 않는 동작입니다." : "동작 또는 대상을 지정하세요.")))
                        continue
                    }
                    switch command {
                    case .local(.media(let action), _):
                        if action == .volumeUp || action == .volumeDown {
                            details.append(Reason(kind: .behaviorChange, message: prefix + "음량을 한 번에 5%p씩 조절합니다."))
                        }
                    case .local, .shortcut:
                        details.append(Reason(kind: .targetCheck, message: prefix + ElgatoText.clean(command.multiTitle, limit: 1200)))
                    default: break
                    }
                }
            default: return nil
            }
            return Row(id: id, location: location, title: title, before: before, after: result,
                       reasons: details, status: selection.isComplete ? .review : .unsupported,
                       canApprove: selection.isComplete, draft: selection, icon: icon)
        }

        /// VoiceOver can reach the checkbox without reading the rest of the row.
        var approvalHint: String {
            var parts = ["원본 " + before, "승인하면 " + after]
            parts += reasons.map { $0.title + " " + $0.message }
            if case .multi(let steps)? = draft {
                for (index, step) in steps.enumerated() {
                    guard let command = step.command else { continue }
                    parts.append("\(index + 1)단계 " + ElgatoText.clean(command.multiTitle, limit: 1200))
                    if let detail = ImportDraftEditor.detail(command, in: steps) {
                        parts.append(ElgatoText.clean(detail, limit: 1500))
                    }
                }
            }
            return parts.joined(separator: ". ")
        }
    }

    /// Narrows the list only. What is approved and imported never depends on it.
    enum Filter: CaseIterable, Sendable {
        case all, review, changed, targetCheck, appearance, connection, unsupported

        func includes(_ row: Row) -> Bool {
            switch self {
            case .all: true
            case .review: row.status == .review
            case .changed: row.reasons.contains { $0.kind == .behaviorChange || $0.kind == .actionLoss }
            case .targetCheck: row.reasons.contains { $0.kind == .targetCheck }
            case .appearance: row.reasons.contains { $0.kind == .appearance }
            case .connection: row.reasons.contains { $0.kind == .connection }
            case .unsupported: row.status == .unsupported
            }
        }
    }

    /// What applying would add, given the approvals so far.
    struct Totals: Equatable, Sendable {
        let pages: Int
        let folders: Int
        /// Keys that will do something.
        let linked: Int
        /// Keys that only keep their place and title.
        let unapproved: Int
        let unsupported: Int
        var disabled: Int { unapproved + unsupported }
    }

    var rows: [Row]
    let pageCount: Int
    let folderCount: Int
    /// Identifies the exact source, so that approvals never carry over to a changed one.
    var fingerprint = Data()
    /// Returns the board with the new pages, given the approved rows.
    let applying: @Sendable (Board, Set<Int>, [Int: ImportDraft]) throws -> Board

    var approvable: Set<Int> { Set(rows.filter(\.canApprove).map(\.id)) }

    func count(_ status: Status) -> Int { rows.filter { $0.status == status }.count }

    func rows(in filter: Filter) -> [Row] { rows.filter(filter.includes) }

    func totals(approved: Set<Int>) -> Totals {
        let accepted = approved.intersection(approvable).count
        return Totals(pages: pageCount, folders: folderCount, linked: count(.ready) + accepted,
                      unapproved: count(.review) - accepted, unsupported: count(.unsupported))
    }

    /// The rows are compared too, since they also depend on which targets exist on this Mac.
    func isSame(as other: ElgatoPreview) -> Bool {
        fingerprint == other.fingerprint && rows == other.rows
            && pageCount == other.pageCount && folderCount == other.folderCount
    }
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
                       title: ElgatoText.clean(row.title, limit: 80),
                       before: ElgatoText.clean(row.before, limit: 120), after: ElgatoText.clean(row.after, limit: 1500),
                       reasons: row.reasons.map {
                           Reason(kind: $0.kind, message: ElgatoText.clean($0.message, limit: 1500), stepIndex: $0.stepIndex)
                       },
                       status: status, canApprove: row.canApprove, appTarget: row.appTarget, draft: row.draft, icon: row.icon)
        }
        self.init(rows: rows, pageCount: source.pageCount, folderCount: source.folderCount,
                  fingerprint: source.fingerprint,
                  applying: { try source.applying(to: $0, approved: $1, edits: $2) })
    }
}

/// Everything that touches files. Always called off the main thread; tests replace it.
struct ElgatoReader: Sendable {
    var list: @Sendable () throws -> [ElgatoProfile]
    var preview: @Sendable (URL, Bool) throws -> ElgatoPreview
    var fitsStorage: @Sendable (Board) -> Bool = { BoardStore.fitsStorage($0) }

    var fitsBackup: @Sendable (Board) -> Bool = { board in
        let payload = BackupPayload(board: board, settings: BackupGeneral(.standard))
        let document = BackupDocument(id: UUID(), date: Date(), kind: .automatic, payload: payload)
        return (try? document.encode()) != nil
    }

    /// `grid` is the model that is imported to.
    static func live(for grid: DeckGrid) -> ElgatoReader {
        ElgatoReader(
            list: { ElgatoProfile.named(try ElgatoSource.localProfiles()) },
            preview: { url, keep in
                ElgatoPreview(try ElgatoImport(manifests: try ElgatoSource.read(url), keepingIcons: keep, grid: grid))
            }
        )
    }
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
              next.usesCommonTiming == old.usesCommonTiming, next.timing == old.timing, next.multis.starts(with: old.multis)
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
        var unused = Set(next.multis.dropFirst(old.multis.count).map(\.id))
        for id in next.pages + next.folderIDs where !known.contains(id) {
            for entry in next.slots(id).compactMap({ $0 }) {
                if case .multi(let list)? = entry.action {
                    guard unused.remove(list) != nil else { throw Failure.changesExisting }
                }
                if case .multi? = entry.longAction { throw Failure.changesExisting }
            }
            // Page and Back keys are always visible, and folder keys only follow their contents.
            let isShown = next.slots(id).compactMap { $0 }.contains {
                ($0.kind == .regular && $0.visible) || $0.serviceLocked == true || $0.appBackground?.showLocked == true
                    || $0.battery?.showLocked == true || $0.display?.showLocked == true
                    || $0.homeStatusLocked || $0.longHomeStatusLocked
            }
            guard !isShown else { throw Failure.shownWhileLocked }
        }
        guard unused.isEmpty else { throw Failure.changesExisting }
        return first
    }
}

// MARK: - Session

/// Choosing, reviewing and applying one profile. Nothing is saved before `apply`.
@MainActor
final class ElgatoSession: ObservableObject {
    struct Review {
        let name: String
        fileprivate let url: URL
        let id = UUID()
        fileprivate let original: ElgatoPreview
        fileprivate(set) var preview: ElgatoPreview
        fileprivate var edits: [Int: ImportDraft] = [:]
        /// The board the user is looking at. The import is only applied to this one.
        fileprivate let board: Board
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
    /// Which rows are listed. Approvals of hidden rows stay, and so does what will be imported.
    @Published var filter = ElgatoPreview.Filter.all
    @Published private(set) var notice: EditorStatus?
    /// Set while the source is read again before approving an app or saving. Approvals cannot change meanwhile.
    @Published private(set) var isChecking = false
    @Published private(set) var isFinished = false
    @Published private(set) var keepingIcons = true
    @Published private(set) var canExcludeIcons = false

    static let changedText = "원본 프로필이나 동작 대상이 바뀌어 선택과 승인을 초기화했습니다. 아직 저장하지 않았으니 다시 확인하세요."

    /// A result counts only while its task is not cancelled. Both are checked on the main actor.
    private(set) var listing: Task<Void, Never>?
    private(set) var reading: Task<Void, Never>?
    private(set) var checking: Task<Void, Never>?

    private let model: EditorModel
    private let reader: ElgatoReader
    private var isClosed = false

    init(model: EditorModel, reader: ElgatoReader) {
        self.model = model
        self.reader = reader
    }

    convenience init(model: EditorModel) {
        self.init(model: model, reader: .live(for: model.grid))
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
        if model.hasIncompleteInput { return "고르던 동작이 있습니다. 이 창을 닫고 먼저 정하거나 되돌리세요." }
        if model.historyWarning != nil { return "답하지 않은 확인이 있습니다. 이 창을 닫고 먼저 답하세요." }
        if review?.preview.pageCount == 0 { return "가져올 페이지가 없습니다." }
        return nil
    }

    var canApply: Bool { canSave && !isChecking }
    private var canSave: Bool { review != nil && !isStale && blocker == nil && !isFinished && !isClosed }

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
        keepingIcons = true
        filter = .all
        read(url, name: name, replacing: nil)
    }

    /// Always ends in a review without approvals, or back at the list.
    private func read(_ url: URL, name: String, replacing old: ElgatoPreview?) {
        guard !isClosed, !isFinished else { return }
        cancelReview()
        phase = .reading(name)
        let preview = reader.preview, keep = keepingIcons
        reading = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try preview(url, keep) } }.value
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let preview):
                show(preview, of: url, name: name, isChanged: old.map { !preview.isSame(as: $0) } ?? false)
            case .failure(let error):
                phase = .choosing
                notice = EditorStatus(kind: .failure, text: ElgatoText.message(for: error))
            }
        }
    }

    private func show(_ preview: ElgatoPreview, of url: URL, name: String, isChanged: Bool) {
        approved = []
        if isChanged {
            // A filter could hide what is new.
            filter = .all
            notice = EditorStatus(kind: .warning, text: Self.changedText)
        }
        phase = .review(Review(name: name, url: url, original: preview, preview: preview, board: model.layout))
    }

    /// Stops reading and saving, and forgets the approvals.
    private func cancelReview() {
        reading?.cancel()
        checking?.cancel()
        isChecking = false
        approved = []
        canExcludeIcons = false
        notice = nil
    }

    func chooseAnother() {
        guard !isFinished else { return }
        cancelReview()
        phase = .choosing
    }

    /// Drops everything that is still running. The session cannot be used afterwards.
    func close() {
        isClosed = true
        listing?.cancel()
        reading?.cancel()
        checking?.cancel()
    }

    // MARK: Reviewing

    func edit(_ draft: ImportDraft, row: ElgatoPreview.Row, in reviewID: UUID) {
        guard var review, review.id == reviewID, !isClosed, !isFinished, !isChecking, !isStale,
              let index = review.preview.rows.firstIndex(of: row), draft != row.draft else { return }
        let original = review.original.rows[index]
        if draft == original.draft {
            review.preview.rows[index] = original
            review.edits.removeValue(forKey: row.id)
        } else {
            guard let edited = original.editing(draft) else { return }
            review.preview.rows[index] = edited
            review.edits[row.id] = draft
        }
        approved.remove(row.id)
        canExcludeIcons = false
        notice = nil
        if !filter.includes(review.preview.rows[index]) { filter = .all }
        phase = .review(review)
    }

    func setApproved(_ isOn: Bool, row id: Int) {
        guard let review, !isClosed, !isFinished, !isChecking, !isStale,
              let row = review.preview.rows.first(where: { $0.id == id }), row.canApprove else { return }
        canExcludeIcons = false
        notice = nil
        if !isOn {
            approved.remove(id)
        } else if row.appTarget != nil || row.draft != nil {
            check(review, approving: id)
        } else {
            approved.insert(id)
        }
    }

    func reviewWithoutIcons() {
        guard canExcludeIcons, let review, !isChecking, !isFinished, !isClosed else { return }
        keepingIcons = false
        filter = .all
        read(review.url, name: review.name, replacing: nil)
    }

    /// Continues with the current board and source. Approvals have to be given again.
    func reviewAgain() {
        guard let review else { return }
        read(review.url, name: review.name, replacing: review.original)
    }

    /// Reads the source again, and saves only if it is still exactly what was reviewed.
    func apply() {
        guard canApply, let review else { return }
        check(review, approving: nil)
    }

    private enum Checked: Sendable {
        case changed(ElgatoPreview)
        case approved(Int)
        case invalidTarget(Int)
        case ready(Board)
        case tooLarge
    }

    /// An app approval and the final save both depend on the same source and exact app identities.
    private func check(_ review: Review, approving row: Int?) {
        let allowed = approved.intersection(review.preview.approvable)
        let url = review.url, preview = reader.preview, keep = keepingIcons, fits = reader.fitsStorage
        let fitsBackup = reader.fitsBackup
        canExcludeIcons = false
        notice = nil
        isChecking = true
        checking = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { () -> Checked in
                    let current = try preview(url, keep)
                    guard current.isSame(as: review.original) else { return .changed(current) }
                    for key in review.preview.rows where key.id == row || allowed.contains(key.id) {
                        if let draft = key.draft, !draft.validatesTargets() { return .invalidTarget(key.id) }
                    }
                    if let row { return .approved(row) }
                    let board = try current.applying(review.board, allowed, review.edits)
                    return fits(board) && fitsBackup(board) ? .ready(board) : .tooLarge
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            isChecking = false
            switch result {
            case .success(.changed(let current)):
                show(current, of: url, name: review.name, isChanged: true)
            case .success(.invalidTarget(let id)):
                approved.remove(id)
                notice = EditorStatus(kind: .failure, text: "대상을 확인할 수 없습니다. 해당 키의 대상을 다시 지정한 뒤 승인하세요.")
            case .success(.approved(let id)):
                if !isStale { approved.insert(id) }
            case .success(.tooLarge):
                canExcludeIcons = keepingIcons && review.preview.rows.contains { $0.icon != nil }
                notice = EditorStatus(kind: .failure, text: canExcludeIcons
                    ? "배치 또는 백업의 크기와 내용을 검증하지 못해 저장하지 않았습니다. 아이콘을 빼고 다시 검토하면 선택과 승인이 초기화됩니다."
                    : "배치 또는 백업의 크기와 내용을 검증하지 못해 저장하지 않았습니다.")
            case .success(.ready(let board)):
                // The board or an unfinished edit may have changed while checking disk.
                guard canSave else { return }
                if model.applyElgatoImport(expected: review.board, change: { _ in board }) {
                    isFinished = true
                } else {
                    notice = model.status
                }
            case .failure(let error):
                if error as? ElgatoSourceError == .changed || error as? ElgatoImport.Failure == .invalidApproval {
                    approved = []
                }
                notice = EditorStatus(kind: .failure, text: ElgatoText.message(for: error))
            }
        }
    }
}
