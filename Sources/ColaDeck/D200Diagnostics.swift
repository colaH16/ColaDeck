import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

enum D200Channel: String, Sendable {
    case app, helper, usb, link, key, screen, user
}

/// The whole vocabulary of the log. There is no way to record text.
enum D200Event: String, Sendable, CaseIterable {
    case service, lease, helperLost, release
    // Access uses D200Access.rawValue. keyboardOpen preserves the signed 32-bit IOReturn.
    case appAccess, guardAccess, keyboardOpen
    case usbOpen, unplug, close, reconnect
    case info, send, receive, timeout, rejected, queue, keepalive, dropped
    /// Call once per key input. Only a count per minute is stored; the value is ignored.
    case keySummary, keyRejected, attempt, ending
    case screen, lock, reports, progress
    case error, mark
    /// Written by `D200Diagnostics` itself. Ignored by `record`.
    case start, stop

    var channel: D200Channel {
        switch self {
        case .service, .lease, .helperLost, .release, .guardAccess, .keyboardOpen: .helper
        case .usbOpen, .unplug, .close, .reconnect: .usb
        case .info, .send, .receive, .timeout, .rejected, .queue, .keepalive, .dropped: .link
        case .keySummary, .keyRejected: .key
        case .attempt, .ending: .link
        case .screen, .lock, .reports, .progress: .screen
        case .error, .appAccess: .app
        case .mark, .start, .stop: .user
        }
    }
}

/// `seconds.milliseconds channel event value`, with the time counted from the start of the collection.
struct D200Line: Sendable {
    let milliseconds: Int
    let event: D200Event
    let value: Int32

    init(milliseconds: Int, event: D200Event, value: Int) {
        self.milliseconds = max(0, milliseconds)
        self.event = event
        self.value = Int32(clamping: value)
    }

    var text: String {
        let fraction = String(1000 + milliseconds % 1000).dropFirst()
        return "\(milliseconds / 1000).\(fraction) \(event.channel.rawValue) \(event.rawValue) \(value)"
    }

    /// Stored lines are checked again, so a damaged or edited file cannot bring other text into a copy.
    static func isValid(_ text: Substring) -> Bool {
        let fields = text.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 4, let event = D200Event(rawValue: String(fields[2])),
              fields[1] == event.channel.rawValue, let value = Int32(fields[3]), String(value) == fields[3]
        else { return false }
        let time = fields[0].split(separator: ".", omittingEmptySubsequences: false)
        return time.count == 2 && (1...7).contains(time[0].count) && time[1].count == 3
            && time.allSatisfy { $0.utf8.allSatisfy { (48...57).contains($0) } }
    }
}

/// All file access, on its own queue. Every collection gets a new file, so the age of a file is the
/// age of its content. Folders and files are opened without following links.
actor D200DiagnosticStore {
    struct Limits: Sendable {
        var segment = 500_000
        var total = 5_000_000
        var files = 100
        var age: TimeInterval = 7 * 24 * 60 * 60
    }

    enum Failure: Error { case storage }

    private struct File {
        let id: Int
        let size: Int
        let modified: TimeInterval
        let isSafe: Bool
    }

    private static let folders = ["ColaDeck", "D200Diagnostics"]

    private let queue = DispatchSerialQueue(label: "ColaDeck.D200Diagnostics", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let base: URL
    private let limits: Limits
    private var current: Int?

    init(base: URL, limits: Limits = Limits()) {
        self.base = base
        self.limits = limits
    }

    func append(_ lines: [D200Line]) throws {
        _ = try withFolder(create: true) { folder in
            var data = Data()
            for line in lines {
                if line.event == .start {
                    try write(data, in: folder)
                    data = Data()
                    current = nil
                }
                data.append(contentsOf: (line.text + "\n").utf8)
            }
            try write(data, in: folder)
        }
    }

    /// Removes what is too old or too much, and returns the last lines. Never creates anything.
    func maintain(last count: Int) throws -> [String] {
        try withFolder(create: false) { folder in
            try prune(folder)
            return try lines(in: folder, last: count)
        } ?? []
    }

    func clear() throws {
        current = nil
        _ = try withFolder(create: false) { folder in
            var failed = false
            for file in try files(in: folder) {
                do { try remove(file, in: folder) } catch { failed = true }
            }
            if failed { throw Failure.storage }
        }
    }

    func export(to url: URL) throws {
        let all = try withFolder(create: false) { try lines(in: $0, last: .max) } ?? []
        try Data(all.map { $0 + "\n" }.joined().utf8).write(to: url, options: .atomic)
    }

    // MARK: Files

    /// Nil when the folder does not exist and must not be created.
    private func withFolder<T>(create: Bool, _ body: (Int32) throws -> T) throws -> T? {
        if create { try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true) }
        var folder = open(base.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        var code = errno
        for name in Self.folders where folder >= 0 {
            let parent = folder
            if create { _ = mkdirat(parent, name, 0o700) }
            folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            code = errno
            _ = Darwin.close(parent)
        }
        guard folder >= 0 else {
            if code == ENOENT, !create { return nil }
            throw Failure.storage
        }
        defer { _ = Darwin.close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), fchmod(folder, 0o700) == 0 else {
            throw Failure.storage
        }
        return try body(folder)
    }

    private func excludeFromBackup() throws {
        var url = Self.folders.reduce(base) { $0.appending(path: $1, directoryHint: .isDirectory) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func write(_ data: Data, in folder: Int32) throws {
        guard !data.isEmpty else { return }
        try prune(folder, reserving: data.count)
        let handle = try segment(for: data.count, in: folder)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
        } catch {
            current = nil // The file may end in half a line.
            throw error
        }
    }

    private func segment(for count: Int, in folder: Int32) throws -> FileHandle {
        if let current {
            let flags = O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            let file = openat(folder, Self.name(current), flags)
            if file >= 0 {
                let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
                var info = stat()
                if fstat(file, &info) == 0, Self.isSafe(info), Int(info.st_size) + count <= limits.segment {
                    return handle
                }
                try? handle.close()
            }
        }
        try excludeFromBackup()
        let next = (try files(in: folder).last?.id ?? 0) + 1
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC
        let file = openat(folder, Self.name(next), flags, 0o600)
        guard file >= 0 else { throw Failure.storage }
        current = next
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }

    private func prune(_ folder: Int32, reserving incoming: Int = 0) throws {
        let now = Date().timeIntervalSince1970
        var kept: [File] = []
        for file in try files(in: folder) {
            // A date far in the future would otherwise never expire.
            if !file.isSafe || abs(now - file.modified) > limits.age {
                try remove(file, in: folder)
            } else {
                kept.append(file)
            }
        }
        var total = kept.reduce(incoming) { $0 + $1.size }
        while total > limits.total || kept.count >= limits.files,
              let index = kept.firstIndex(where: { $0.id != current }) {
            let oldest = kept.remove(at: index)
            try remove(oldest, in: folder)
            total -= oldest.size
        }
    }

    private func remove(_ file: File, in folder: Int32) throws {
        guard unlinkat(folder, Self.name(file.id), 0) == 0 || errno == ENOENT else { throw Failure.storage }
    }

    /// Only names this store could have written, oldest first.
    private func files(in folder: Int32) throws -> [File] {
        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw Failure.storage }
        guard let stream = fdopendir(copy) else {
            _ = Darwin.close(copy)
            throw Failure.storage
        }
        defer { closedir(stream) }
        var found: [File] = []
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length) {
                    String(cString: $0)
                }
            }
            guard name.hasSuffix(".log"), name.utf8.count <= 16, let id = Int(name.dropLast(4)), id > 0,
                  name == Self.name(id) else { continue }
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT != S_IFDIR else {
                continue
            }
            found.append(File(id: id, size: Int(info.st_size), modified: TimeInterval(info.st_mtimespec.tv_sec),
                              isSafe: Self.isSafe(info)))
        }
        return found.sorted { $0.id < $1.id }
    }

    private func lines(in folder: Int32, last count: Int) throws -> [String] {
        var parts: [[String]] = []
        var total = 0
        for file in try files(in: folder).reversed() where file.isSafe && total < count {
            let descriptor = openat(folder, Self.name(file.id), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.storage }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, Self.isSafe(info) else { throw Failure.storage }
            let data = try handle.read(upToCount: limits.segment) ?? Data()
            let part = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .filter(D200Line.isValid).map(String.init)
            parts.append(part)
            total += part.count
        }
        return Array(parts.reversed().joined().suffix(count))
    }

    private static func name(_ id: Int) -> String { "\(id).log" }

    private static func isSafe(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_uid == geteuid()
    }
}

/// Collects only between `start` and `stop`. `record` never waits: it adds to a bounded list that one
/// task writes out, and counts what does not fit.
@MainActor
final class D200Diagnostics: ObservableObject {
    static let previewLimit = 200
    static let pendingLimit = 512
    private static let summaryInterval = 60_000

    private enum Work {
        case append([D200Line]), maintain, clear, export(URL)
    }

    @Published private(set) var isCollecting = false
    /// The last stored lines.
    @Published private(set) var preview = ""
    @Published private(set) var notice: EditorStatus?

    private let store: D200DiagnosticStore
    private let duration: Duration
    private let now: @MainActor () -> Duration
    private var started = Duration.zero
    private var pending: [D200Line] = []
    private var droppedCount = 0
    private var keyCount = 0
    private var rejectedKeys = 0
    private var jobs: [Work] = []
    private var tail: [String] = []
    /// Changes on `clear`, so a write that finishes later cannot bring its lines back into the preview.
    private var epoch = 0
    private var pumpTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    convenience init() {
        self.init(base: .applicationSupportDirectory)
    }

    init(base: URL, limits: D200DiagnosticStore.Limits = .init(), duration: Duration = .seconds(30 * 60),
         now: (@MainActor () -> Duration)? = nil) {
        let origin = ContinuousClock.now
        store = D200DiagnosticStore(base: base, limits: limits)
        self.duration = duration
        if let now { self.now = now } else { self.now = { origin.duration(to: .now) } }
        enqueue(.maintain)
        Task { [weak self] in
            while true {
                do { try await Task.sleep(for: .seconds(6 * 60 * 60)) } catch { return }
                guard let self else { return }
                self.enqueue(.maintain)
            }
        }
    }

    // MARK: Collecting

    func start() {
        guard !isCollecting else { return }
        started = now()
        keyCount = 0
        rejectedKeys = 0
        droppedCount = 0
        notice = nil
        isCollecting = true
        pending.append(D200Line(milliseconds: 0, event: .start, value: 0))
        pump()
        let begin = ContinuousClock.now
        let end = begin + duration
        ticker = Task { [weak self] in
            var next = begin
            while next < end {
                next = min(next + .milliseconds(Self.summaryInterval), end)
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.summarizeKeys()
            }
            self?.stop()
        }
    }

    func stop() {
        guard isCollecting else { return }
        summarizeKeys()
        pending.append(D200Line(milliseconds: elapsed, event: .stop, value: 0))
        endCollection()
        pump()
    }

    func record(_ event: D200Event, _ value: Int = 0) {
        guard isCollecting, event != .start, event != .stop else { return }
        // The timer can be late, for example after sleep.
        guard now() - started < duration else { return stop() }
        if event == .keySummary {
            keyCount += 1
        } else if event == .keyRejected {
            rejectedKeys += 1
        } else {
            add(D200Line(milliseconds: elapsed, event: event, value: value))
        }
    }

    func markStall() {
        record(.mark)
        if isCollecting { notice = EditorStatus(kind: .success, text: "멈춘 시점을 표시했습니다.") }
    }

    /// Called by the timer and by `stop`, never by a key, so neither the time nor the position of the
    /// line tells when a key was pressed.
    func summarizeKeys() {
        guard isCollecting, keyCount > 0 || rejectedKeys > 0 else { return }
        let time = elapsed / Self.summaryInterval * Self.summaryInterval
        if keyCount > 0 { add(D200Line(milliseconds: time, event: .keySummary, value: keyCount)) }
        if rejectedKeys > 0 { add(D200Line(milliseconds: time, event: .keyRejected, value: rejectedKeys)) }
        keyCount = 0
        rejectedKeys = 0
    }

    private var elapsed: Int {
        let parts = (now() - started).components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    private func add(_ line: D200Line) {
        if pending.count < Self.pendingLimit { pending.append(line) } else { droppedCount += 1 }
        pump()
    }

    private func endCollection() {
        isCollecting = false
        keyCount = 0
        rejectedKeys = 0
        ticker?.cancel()
        ticker = nil
    }

    // MARK: Output

    /// Copies exactly what the preview shows.
    func copy(with copier: DiagnosticCopier = .system) {
        let outcome: DiagnosticCopier.Outcome = copier.write(preview) ? .copied : .failed
        notice = EditorStatus(kind: outcome == .copied ? .success : .failure, text: outcome.text)
    }

    func save(to url: URL) {
        if let lines = takePending() { jobs.append(.append(lines)) }
        enqueue(.export(url))
    }

    /// Also stops. Unwritten lines are discarded, and a write in progress ends before the files are removed.
    func clear() {
        endCollection()
        epoch += 1
        pending = []
        droppedCount = 0
        jobs.removeAll { if case .append = $0 { true } else { false } }
        tail = []
        preview = ""
        notice = nil
        enqueue(.clear)
    }

    // MARK: Writing

    private func enqueue(_ job: Work) {
        jobs.append(job)
        pump()
    }

    private func takePending() -> [D200Line]? {
        guard !pending.isEmpty else { return nil }
        var lines = pending
        if droppedCount > 0, let last = lines.last {
            let line = D200Line(milliseconds: last.milliseconds, event: .dropped, value: droppedCount)
            lines.insert(line, at: last.event == .stop ? lines.count - 1 : lines.count)
        }
        pending = []
        droppedCount = 0
        return lines
    }

    /// Jobs go first: lines still pending are always newer than any job.
    private func nextWork() -> Work? {
        jobs.isEmpty ? takePending().map(Work.append) : jobs.removeFirst()
    }

    private func pump() {
        guard pumpTask == nil else { return }
        pumpTask = Task {
            while let work = nextWork() { await perform(work) }
            pumpTask = nil
        }
    }

    private func perform(_ work: Work) async {
        let current = epoch
        do {
            switch work {
            case .append(let lines):
                try await store.append(lines)
                guard epoch == current else { return }
                show(tail + lines.map(\.text))
            case .maintain:
                let lines = try await store.maintain(last: Self.previewLimit)
                guard epoch == current else { return }
                show(lines)
            case .clear:
                try await store.clear()
                notice = EditorStatus(kind: .success, text: "진단 기록을 모두 지웠습니다.")
            case .export(let url):
                try await store.export(to: url)
                notice = EditorStatus(kind: .success, text: "진단 기록을 파일로 저장했습니다.")
            }
        } catch {
            guard epoch == current else { return }
            let text: String
            switch work {
            case .append:
                endCollection()
                pending = []
                droppedCount = 0
                text = "진단 기록을 쓰지 못해 수집을 멈췄습니다."
            case .maintain: text = "이전 진단 기록을 읽거나 정리하지 못했습니다."
            case .clear:
                text = "진단 기록을 모두 지우지 못했습니다. 다시 시도하세요."
                show((try? await store.maintain(last: Self.previewLimit)) ?? [])
            case .export: text = "파일로 저장하지 못했습니다. 다른 위치를 골라 보세요."
            }
            notice = EditorStatus(kind: .failure, text: text)
        }
    }

    /// Publishes a few times a second at most, however many events arrive.
    private func show(_ lines: [String]) {
        tail = Array(lines.suffix(Self.previewLimit))
        guard previewTask == nil else { return }
        previewTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            preview = tail.joined(separator: "\n")
            previewTask = nil
        }
    }

    /// For tests: returns when everything requested so far is stored and shown.
    func settle() async {
        while let task = pumpTask ?? previewTask { await task.value }
    }
}

/// A section for a settings `Form`.
struct D200DiagnosticsView: View {
    @ObservedObject var diagnostics: D200Diagnostics
    @State private var asksToClear = false

    var body: some View {
        Section("D200 연결 진단") {
            // On one row, because a modifier on the section could apply to each of its rows.
            LabeledContent("상태", value: diagnostics.isCollecting ? "수집 중" : "꺼짐")
                .onChange(of: diagnostics.notice) { _, notice in
                    if let notice { AccessibilityNotification.Announcement(notice.text).post() }
                }
            HStack(spacing: 10) {
                if diagnostics.isCollecting {
                    Button("즉시 중지") { diagnostics.stop() }
                        .accessibilityIdentifier("d200.diagnostics.stop")
                    Button("방금 멈춤 표시") { diagnostics.markStall() }
                        .accessibilityIdentifier("d200.diagnostics.mark")
                        .help("D200이 멈춘 것을 본 직후에 누르세요.")
                } else {
                    Button("30분 동안 수집") { diagnostics.start() }
                        .accessibilityIdentifier("d200.diagnostics.start")
                }
            }
            SettingsNote("직접 시작할 때만 수집하고 30분 뒤 자동으로 멈춥니다. ColaDeck을 다시 열어도 자동으로 시작하지 않습니다.")
            SettingsNote("시작 후 지난 시간, 연결 단계, 숫자 코드와 개수만 기록합니다. 어떤 키를 언제 눌렀는지와 키 내용은 기록하지 않고, 누른 횟수만 약 1분 단위로 합칩니다.")

            if diagnostics.preview.isEmpty {
                SettingsNote("진단 기록이 없습니다.")
            } else {
                ScrollView {
                    Text(verbatim: diagnostics.preview)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 160)
                .accessibilityLabel("진단 기록 미리보기")
                SettingsNote("최근 \(D200Diagnostics.previewLimit)줄까지 표시합니다.")
            }
            HStack(spacing: 10) {
                Button("보이는 내용 복사") { diagnostics.copy() }
                    .disabled(diagnostics.preview.isEmpty)
                Button("전체 기록 저장…") { save() }
                    .disabled(diagnostics.preview.isEmpty)
                Button("모두 지우기…", role: .destructive) { asksToClear = true }
                    .accessibilityIdentifier("d200.diagnostics.clear")
                    .confirmationDialog("진단 기록을 모두 지울까요?", isPresented: $asksToClear) {
                        Button("모두 지우기", role: .destructive) { diagnostics.clear() }
                        Button("취소", role: .cancel) {}
                    } message: {
                        Text("수집 중이면 함께 멈춥니다. 따로 저장한 파일은 지우지 않습니다.")
                    }
            }
            if let notice = diagnostics.notice {
                Label(notice.text, systemImage: notice.kind == .success
                      ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(notice.kind == .success ? Color.green : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsNote("이 Mac에만 최대 5MB를 보관하고 7일이 지난 기록은 ColaDeck이 실행 중일 때 지웁니다. 백업에 포함하거나 외부로 보내지 않습니다.")
        }
    }

    /// Not `runModal`, which would hold up the rest of the app while the panel is open.
    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "ColaDeck-D200-진단.txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            diagnostics.save(to: url)
        }
    }
}
