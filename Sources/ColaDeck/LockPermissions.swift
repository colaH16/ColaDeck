import Accessibility
import AppKit
import Combine
import DeckCore
import SwiftUI

// AC-049

// MARK: - Catalog

extension LockInput {
    var gesture: String { longPress ? "길게 누르기" : "짧게 누르기" }
}

/// Everything the sheet lists about one board, including pages and folders that no locked route leads to.
struct LockCatalog {
    struct Place: Identifiable {
        let id: UUID
        let name: String
        let isFolder: Bool
        let isStart: Bool
        /// Switched on for the lock screen. Always false for folders, which have no such setting.
        let isOn: Bool
        let isReachable: Bool
        /// Gestures with a stored permission to run, whether or not it has any effect now.
        let grants: Int
        /// Saved gestures that open this folder, directly or through a multi-action.
        let uses: Int

        var status: String {
            var parts: [String] = []
            if isStart {
                parts.append("잠금 시작")
            } else if isReachable {
                parts.append("잠금 중 열림")
            } else if isFolder {
                parts.append(uses == 0 ? "여는 키 없음" : "잠금 중 경로 없음")
            } else {
                parts.append(isOn ? "켜짐 · 경로 없음" : "잠금 중 숨김")
            }
            if uses > 1 { parts.append("공유 \(uses)곳") }
            if grants > 0 { parts.append("실행 허용 \(grants)개") }
            return parts.joined(separator: " · ")
        }
    }

    let board: Board
    let names: [UUID: String]
    /// Pages first, both in board order.
    let places: [Place]

    init(_ board: Board) {
        var grants: [UUID: Int] = [:]
        var uses: [UUID: Int] = [:]
        let ids = board.pages + board.folderIDs
        for page in ids {
            for case let entry? in board.activeSlots(page) {
                for isLong in [false, true] {
                    let action = isLong ? entry.longAction : entry.action
                    if let folder = entry.folderTarget(longPress: isLong) {
                        uses[folder, default: 0] += 1
                    } else if case .multi(let list)? = action {
                        if case .folder(let folder)? = board.multi(list)?.steps.last?.command {
                            uses[folder, default: 0] += 1
                        }
                    } else if LockPolicy.isGranted(action) {
                        grants[page, default: 0] += 1
                    }
                }
            }
        }
        let names = FolderLinks.names(in: board)
        let on = Set(board.lockedPages), pages = Set(board.pages), reachable = board.reachableLockedPages
        places = ids.map { id in
            let isFolder = !pages.contains(id)
            return Place(
                id: id, name: names[id] ?? BoardPlace.label(for: id, in: board), isFolder: isFolder,
                isStart: board.activeLockedStart == id, isOn: on.contains(id),
                // Every folder that can be reached shows at least its back key.
                isReachable: isFolder ? board.activeSlots(id, locked: true).contains { $0 != nil } : reachable.contains(id),
                grants: grants[id] ?? 0, uses: uses[id] ?? 0
            )
        }
        self.board = board
        self.names = names
    }

    /// The occupied slots.
    func keys(on page: UUID) -> [LockKey] {
        let open = board.activeSlots(page, locked: true)
        return board.activeSlots(page).enumerated().compactMap { index, entry in
            entry.map { LockKey(page: page, index: index, entry: $0, isShown: open[index] != nil) }
        }
    }

    func location(_ input: LockInput) -> String {
        let slots = board.activeSlots(input.page)
        let title = slots.indices.contains(input.index) ? slots[input.index]?.tile.listName : nil
        return "\(names[input.page] ?? "폴더") · \(input.index + 1)번 ‘\(title ?? "빈 칸")’ · \(input.gesture)"
    }

    func sorted(_ inputs: Set<LockInput>) -> [LockInput] {
        let order = Dictionary(uniqueKeysWithValues: places.enumerated().map { ($1.id, $0) })
        func rank(_ input: LockInput) -> (Int, Int, Int) {
            (order[input.page] ?? .max, input.index, input.longPress ? 1 : 0)
        }
        return inputs.sorted { rank($0) < rank($1) }
    }

    /// `name` describes an action.
    func gestures(of key: LockKey, name: (KeyAction) -> String) -> [LockGesture] {
        let entry = key.entry
        let isHold = entry.discord?.action.temporary == true
        return [false, true].compactMap { isLong -> LockGesture? in
            guard !isLong || (entry.kind == .regular && !isHold) else { return nil }
            let input = LockInput(page: key.page, index: key.index, longPress: isLong)
            let action = isLong ? entry.longAction : entry.action

            let text: String
            switch entry.kind {
            case .folder: text = entry.child.map { name(.folder($0)) } ?? "폴더"
            case .previous: text = "이전 페이지"
            case .next: text = "다음 페이지"
            case .back: text = "상위 폴더로 이동"
            case .regular:
                if let action {
                    text = name(action)
                } else if isLong, let output = entry.integratedOBS {
                    text = "\(output.title) 종료 (기본 동작)"
                } else {
                    text = "동작 없음"
                }
            }

            let moves: Bool
            switch action {
            case .folder?, .previousPage?, .nextPage?: moves = true
            default: moves = entry.kind != .regular
            }
            var opens: Bool?
            if moves {
                let target = board.destination(from: key.page, index: key.index, locked: true, longPress: isLong)
                // With a single page, the next one is the page itself.
                opens = target != nil && target != key.page
            }
            let title = isHold ? "누르는 동안" : entry.kind == .regular ? input.gesture : "누르기"
            return LockGesture(input: input, title: title, action: text, check: LockPolicy.check(input, in: board),
                               opens: opens)
        }
    }
}

/// What one gesture does and whether it may run while locked. Connections are not considered.
struct LockGesture: Identifiable {
    let input: LockInput
    let title: String
    let action: String
    let check: LockCheck
    /// Whether a page or folder key leads anywhere while locked. Nil for all other actions.
    let opens: Bool?

    var id: LockInput { input }

    /// A permission without effect can still be revoked.
    var isSelectable: Bool { check.granted || check.canGrant }

    var reason: String {
        guard let opens else { return check.reason }
        return "\(check.reason) \(opens ? "지금은 잠금 중에도 이동합니다." : "지금은 잠금 중에 이동하지 않습니다.")"
    }

    fileprivate var badge: (text: String, symbol: String, color: Color) {
        if let opens { return (opens ? "이동함" : "이동 안 함", "arrow.right.circle", opens ? Color.green : Color.secondary) }
        switch (check.granted, check.canGrant) {
        case (true, true): return ("허용", "lock.open.fill", .green)
        case (true, false): return ("허용 · 작동 안 함", "exclamationmark.triangle.fill", .orange)
        case (false, true): return ("허용 안 함", "lock.fill", .secondary)
        case (false, false): return ("허용 불가", "nosign", .secondary)
        }
    }
}

/// One setting about what a key shows while locked.
struct LockSwitch: Identifiable {
    enum Kind: Hashable {
        case visible, sensor, service, appBackground, battery
        /// The state of the device behind the tap, or behind the long press.
        case home(Bool)
    }

    let id: Kind
    let title: String
    /// The stored setting, even if it has no effect.
    let isOn: Bool
    let note: String?
    /// Whatever is on can always be switched off.
    let canSwitch: Bool

    /// For VoiceOver. `block` is why nothing can be changed now, which the sheet shows only at its top.
    func hint(block: String?) -> String {
        [block.map { "지금은 바꿀 수 없습니다. \($0)" }, note].compactMap { $0 }.joined(separator: " ")
    }
}

struct LockKey: Identifiable {
    let page: UUID
    let index: Int
    let entry: Entry
    /// The lock screen shows this key now.
    let isShown: Bool

    var id: Int { index }

    var visibility: String {
        if isShown { return "잠금 화면에 보입니다." }
        if entry.visible { return "잠금 화면에서 갈 수 없어 보이지 않습니다." }
        return entry.kind == .regular ? "잠금 중에는 숨깁니다." : "폴더 안의 키에 따라 자동으로 숨깁니다."
    }

    /// A state that nobody chose has no setting of its own.
    var automaticNote: String? {
        guard entry.serviceDisplay == nil, let service = entry.effectiveService else { return nil }
        return DisplayInformation(service) == .discord
            ? "자동 상태 표시는 따로 끌 수 없으며, 음소거 실행을 허용하면 잠금 중에도 보일 수 있습니다."
            : "자동 표시는 잠금 중에 보이지 않습니다. 허용하려면 편집기에서 ‘표시 항목’을 직접 고르세요."
    }

    var switches: [LockSwitch] {
        /// `obstacle` is anything besides the key itself that hides the information.
        func disclosure(_ kind: LockSwitch.Kind, _ title: String, isOn: Bool, obstacle: String? = nil, hint: String? = nil) -> LockSwitch {
            let block: String?
            if !entry.visible {
                block = entry.kind == .regular ? "‘잠금 중 표시’를 먼저 켜세요." : "키가 자동으로 숨겨져 있습니다."
            } else {
                block = obstacle
            }
            var note = block
            if isOn {
                note = block.map { "켰지만 지금은 보이지 않습니다. \($0)" }
                    ?? (isShown ? nil : "켰지만 잠금 화면에서 갈 수 없습니다.")
            }
            return LockSwitch(id: kind, title: title, isOn: isOn, note: note ?? hint, canSwitch: isOn || block == nil)
        }

        var result: [LockSwitch] = []
        if entry.kind == .regular {
            result.append(LockSwitch(id: .visible, title: "잠금 중 표시", isOn: entry.visible, note: visibility,
                                     canSwitch: true))
        }
        if let display = entry.display {
            result.append(disclosure(.sensor, "\(display.kind.menuTitle) 표시", isOn: display.showLocked))
        }
        if let background = entry.appBackground {
            result.append(disclosure(.appBackground, "배경에 앱 실행 상태 표시", isOn: background.showLocked))
        }
        if let battery = entry.battery {
            result.append(disclosure(.battery, "주변 기기 배터리 잔량 표시", isOn: battery.showLocked,
                                     hint: "배터리 아이콘과 배경에 함께 적용됩니다."))
        }
        if entry.choosesService, let service = entry.serviceDisplay, service != .fixed {
            let title = service.quotaTarget == nil ? service.editorTitle : "\(service.editorTitle) 사용량"
            result.append(disclosure(.service, "\(title) 표시", isOn: entry.serviceLocked == true))
        }
        for isLong in [false, true] {
            switch isLong ? entry.longAction : entry.action {
            case .ha?, .preset?: break
            default: continue
            }
            // Asks the rule itself what would happen with the setting on.
            var trial = entry
            if isLong { trial.longHomeStatusLocked = true } else { trial.homeStatusLocked = true }
            let isHidden = !trial.homeStatusAllowed(longPress: isLong)
            result.append(disclosure(
                .home(isLong), "\(isLong ? "길게" : "짧게") 누르기 기기 상태 표시",
                isOn: isLong ? entry.longHomeStatusLocked : entry.homeStatusLocked,
                obstacle: isHidden ? "같은 기기의 동적 정보가 잠금 중 숨겨져 있습니다. 먼저 표시하세요." : nil,
                hint: isLong && entry.action != nil ? "짧게 누르기 동작이 있어 길게 누르기의 기기 상태는 기본 아이콘에 표시되지 않습니다." : nil
            ))
        }
        return result
    }

    func change(_ kind: LockSwitch.Kind, to isOn: Bool) -> LockChange {
        switch kind {
        case .visible: .visible(page, index, isOn)
        case .sensor: .sensor(page, index, isOn)
        case .appBackground: .appBackground(page, index, isOn)
        case .battery: .battery(page, index, isOn)
        case .service: .service(page, index, isOn)
        case .home(let isLong): .home(LockInput(page: page, index: index, longPress: isLong), isOn)
        }
    }
}

// MARK: - Session

/// Selects, plans and confirms. Changes the board only through `save`, and only after an answer given in
/// the same unlocked session for the same board.
@MainActor
final class LockPermissionsSession: ObservableObject {
    /// A plan that waits for an answer. The ID keeps a late answer away from another question.
    struct Question: Identifiable {
        let id = UUID()
        let plan: LockPlan
    }

    @Published private(set) var catalog: LockCatalog
    /// As of the last check. Nothing about the board may be shown while this is false.
    @Published private(set) var isUnlocked: Bool
    @Published private(set) var selected: Set<LockInput> = []
    @Published private(set) var question: Question?
    @Published private(set) var notice: EditorStatus?

    private let model: EditorModel
    private let console: @MainActor () -> ConsoleSession
    private let save: @MainActor (LockPlan, () -> Bool) -> Bool
    private var layout: AnyCancellable?
    /// Grows with every lock, unlock, sleep and wake, so one that is already over still counts.
    private var epoch = 0

    private static let interrupted = EditorStatus(
        kind: .warning, text: "잠금 또는 잠자기 상태가 바뀌어 적용하지 않았습니다. 다시 고르고 확인하세요."
    )
    private static let outdated = EditorStatus(
        kind: .warning, text: "배치가 바뀌어 선택과 확인을 취소했습니다. 다시 확인하세요."
    )

    /// `save` gets the confirmed plan and a check to repeat right before writing.
    init(model: EditorModel, console: @escaping @MainActor () -> ConsoleSession = { ConsoleSession.current() },
         save: (@MainActor (LockPlan, () -> Bool) -> Bool)? = nil) {
        self.model = model
        self.console = console
        self.save = save ?? { model.applyLockPlan($0, unlocked: $1) }
        catalog = LockCatalog(model.layout)
        isUnlocked = console() == .unlocked
        layout = model.$layout.removeDuplicates().dropFirst().sink { [weak self] in self?.follow($0) }
    }

    // MARK: State

    /// Why no change can be saved now, or nil.
    var block: String? {
        if let reason = model.saveAllBlock { return reason }
        return model.needsReview ? "저장하지 않은 입력이 있습니다. 먼저 저장하거나 되돌리세요." : nil
    }

    private func follow(_ board: Board) {
        catalog = LockCatalog(board)
        if drop() { notice = Self.outdated }
    }

    /// Returns whether there was anything to drop.
    private func drop() -> Bool {
        let hadAny = question != nil || !selected.isEmpty
        if question != nil { question = nil }
        if !selected.isEmpty { selected = [] }
        return hadAny
    }

    /// Reads the console now. Any difference from before ends the selection and the open question.
    @discardableResult
    func check() -> Bool {
        let current = console() == .unlocked
        if current != isUnlocked {
            isUnlocked = current
            interrupt()
        }
        return current
    }

    /// Call for every lock, unlock, sleep and wake, even if the console is unlocked again by now.
    func sessionChanged() {
        interrupt()
        check()
    }

    private func interrupt() {
        epoch += 1
        // An older notice may name keys. This one stays through the unlock, where the user can read it.
        let new = drop() || notice == Self.interrupted ? Self.interrupted : nil
        if notice != new { notice = new }
    }

    // MARK: Selection

    func select(_ input: LockInput, _ isOn: Bool) {
        guard isOn else {
            selected.remove(input)
            return
        }
        guard check() else { return }
        let status = LockPolicy.check(input, in: catalog.board)
        if status.granted || status.canGrant { selected.insert(input) }
    }

    func clearSelection() { selected = [] }

    /// Why the selection cannot be allowed or revoked as a whole, or nil.
    func selectionBlock(allowing isOn: Bool) -> String? {
        let checks = selected.map { LockPolicy.check($0, in: catalog.board) }
        guard !checks.isEmpty else { return "바꿀 입력을 먼저 고르세요." }
        let granted = checks.filter(\.granted).count
        guard granted == 0 || granted == checks.count else {
            return "이미 허용한 입력과 허용하지 않은 입력은 함께 바꿀 수 없습니다. 한쪽만 고르세요."
        }
        guard isOn else { return granted == 0 ? "허용하지 않은 입력입니다." : nil }
        return granted > 0 ? "이미 허용한 입력입니다." : checks.first { !$0.canGrant }?.reason
    }

    // MARK: Changes

    func requestSelection(allowing isOn: Bool) {
        guard begin() else { return }
        if let reason = selectionBlock(allowing: isOn) { return warn(reason) }
        ask(.execute(selected, isOn))
    }

    /// Works out the change and asks. Nothing is saved yet.
    func request(_ change: LockChange) {
        if begin() { ask(change) }
    }

    private func ask(_ change: LockChange) {
        do {
            question = Question(plan: try LockPolicy.plan(change, in: model.layout))
        } catch {
            warn(error.localizedDescription)
        }
    }

    func cancel() {
        if question != nil { question = nil }
    }

    func confirm(_ id: UUID) {
        guard let asked = question, asked.id == id else { return }
        question = nil
        guard begin() else { return }
        guard asked.plan.before == model.layout else {
            notice = Self.outdated
            return
        }
        let started = epoch
        // Saving can ask another question, which gives the session time to change.
        let isSaved = save(asked.plan) { self.console() == .unlocked && self.epoch == started }
        notice = isSaved ? EditorStatus(kind: .success, text: "잠금 권한을 저장했습니다.") : model.status
        check()
        if !isSaved, epoch != started { notice = Self.interrupted }
    }

    private func begin() -> Bool {
        question = nil
        notice = nil
        guard check() else {
            warn("Mac 잠금을 푼 뒤 다시 시도하세요.")
            return false
        }
        guard let block else { return true }
        warn(block)
        return false
    }

    private func warn(_ text: String) { notice = EditorStatus(kind: .warning, text: text) }
}

/// Reports locks and sleep that begin and end between two checks of the console.
@MainActor
private final class LockEvents: NSObject {
    private var onChange: (() -> Void)?

    func start(_ change: @escaping () -> Void) {
        guard onChange == nil else { return }
        onChange = change
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changed), name: name, object: nil)
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            // Otherwise held back while another app is active.
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(changed), name: Notification.Name(name), object: nil,
                suspensionBehavior: .deliverImmediately
            )
        }
    }

    func stop() {
        onChange = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func changed() { onChange?() }
}

// MARK: - Connections

/// Whether the services behind a key are ready, which no lock permission tells. Only reads what the clients
/// know already, and never shows a value, a device state or an identifier.
@MainActor
struct LockConnectionNote: View {
    struct Readiness: Equatable {
        let title: String
        let color: Color

        init(_ title: String, _ color: Color) {
            self.title = title
            self.color = color
        }

        init(_ link: LinkState) { self.init(link.title, link.color) }
    }

    let entry: Entry
    let device: DeckController

    init(entry: Entry, device: DeckController) {
        self.entry = entry
        self.device = device
    }

    var body: some View {
        let routes = Self.routes(of: entry)
        if !routes.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(routes) { line($0) }
            }
        }
    }

    @ViewBuilder private func line(_ route: ConnectionRoute) -> some View {
        switch route {
        case .service(.home):
            let servers = Self.servers(of: entry)
            LockLink(title: LinkedService.home.title, client: device.home) {
                Self.home($0.linkState, server: $0.serverID, needed: servers)
            }
        case .service(.discord):
            LockLink(title: LinkedService.discord.title, client: device.discord) { Readiness($0.linkState) }
        case .service(.obs):
            LockLink(title: LinkedService.obs.title, client: device.obs) { Readiness($0.linkState) }
        case .quota:
            let accounts = Self.accounts(of: entry)
            LockLink(title: "AI 사용량", client: device.quota) { quota in
                Self.quota(accounts.map { quota.status($0) })
            }
        }
    }

    // MARK: Rules

    /// The services of both gestures and of the shown information, each once.
    static func routes(of entry: Entry) -> [ConnectionRoute] {
        var found = [entry.action, entry.longAction].compactMap { $0.flatMap { ConnectionRoute($0.service) } }
        if entry.display != nil { found.append(.service(.home)) }
        switch entry.effectiveService.flatMap({ DisplayInformation($0) }) {
        case .homeAssistant?: found.append(.service(.home))
        case .discord?: found.append(.service(.discord))
        case .obs?: found.append(.service(.obs))
        case .aiUsage?: found.append(.quota)
        case .battery?, nil: break
        }
        var seen: Set<ConnectionRoute> = []
        return found.filter { seen.insert($0).inserted }
    }

    static func servers(of entry: Entry) -> Set<UUID> {
        var servers = Set([entry.action, entry.longAction].compactMap { action -> UUID? in
            switch action {
            case .ha(let binding)?: binding.serverID
            case .preset(let preset)?: preset.serverID
            default: nil
            }
        })
        if let display = entry.display { servers.insert(display.serverID) }
        return servers
    }

    static func accounts(of entry: Entry) -> [QuotaTarget] {
        var targets = Set([entry.action, entry.longAction].compactMap { action -> QuotaTarget? in
            if case .quota(let binding)? = action { binding.target } else { nil }
        })
        if let target = entry.effectiveService?.quotaTarget { targets.insert(target) }
        return QuotaSettingsSession.accounts.filter { targets.contains(.all) || targets.contains($0) }
    }

    /// A connection to another server does not help this key.
    static func home(_ link: LinkState, server: UUID?, needed: Set<UUID>) -> Readiness {
        guard link == .connected, needed.contains(where: { $0 != server }) else { return Readiness(link) }
        return Readiness("다른 서버에 연결됨", .orange)
    }

    static func quota(_ statuses: [QuotaStatus]) -> Readiness {
        if statuses.contains(where: { $0.effective == nil || $0.selected.error != nil }) {
            return Readiness(LinkState.attention)
        }
        if statuses.allSatisfy({ $0.selected.sample != nil }) { return Readiness("준비됨", .green) }
        return statuses.contains { $0.selected.loading } ? Readiness("확인 중", .yellow)
            : Readiness("아직 확인 안 됨", .secondary)
    }
}

/// Observes only the client of one service.
@MainActor
private struct LockLink<Client: ObservableObject>: View {
    let title: String
    @ObservedObject var client: Client
    let read: @MainActor (Client) -> LockConnectionNote.Readiness

    var body: some View {
        let state = read(client)
        HStack(spacing: 5) {
            Image(systemName: "circle.fill")
                .font(.system(size: 6))
                .foregroundStyle(state.color)
                .accessibilityHidden(true)
            Text("연결 · \(title) \(state.title)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .help("서비스 연결 상태입니다. 잠금 권한과는 별개입니다.")
    }
}

// MARK: - Sheet

/// Shows what every key may show and do while locked, and changes it after a confirmation.
@MainActor
struct LockPermissions: View {
    @ObservedObject private var model: EditorModel
    private let device: DeckController
    @StateObject private var session: LockPermissionsSession
    @State private var selection: UUID?
    @State private var events = LockEvents()
    @Environment(\.dismiss) private var dismiss

    init(model: EditorModel, device: DeckController) {
        _model = ObservedObject(wrappedValue: model)
        self.device = device
        _session = StateObject(wrappedValue: LockPermissionsSession(model: model))
    }

    private var places: [LockCatalog.Place] { session.catalog.places }

    /// The first page takes the place of one that was deleted.
    private var place: LockCatalog.Place? { places.first { $0.id == selection } ?? places.first }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if session.isUnlocked {
                if let block = session.block {
                    blockNote(block)
                    Divider()
                }
                HStack(spacing: 0) {
                    list.frame(width: 240)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                selectionBar
            } else {
                ContentUnavailableView("잠금 중 숨김", systemImage: "lock.fill",
                                       description: Text("Mac 잠금을 풀면 권한이 다시 보입니다."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 820, height: 640)
        .onAppear {
            if selection == nil { selection = model.page }
            events.start { [session] in session.sessionChanged() }
            session.check()
        }
        .onDisappear { events.stop() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                session.check()
            }
        }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
        .sheet(item: question) { asked in
            LockReview(plan: asked.plan, onCancel: { session.cancel() }, onConfirm: { session.confirm(asked.id) })
        }
    }

    private var question: Binding<LockPermissionsSession.Question?> {
        Binding(get: { session.question }, set: { if $0 == nil { session.cancel() } })
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("잠금 권한")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                SettingsNote("잠금 중에 보이는 정보와 실행할 수 있는 입력입니다. 바꾸기 전에 항상 확인합니다.")
            }
            Spacer(minLength: 12)
            Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    private func blockNote(_ reason: String) -> some View {
        let unsaved = model.unsavedLocations.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 3) {
            Label("보기 전용 · \(reason)", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
            if !unsaved.isEmpty {
                Text(verbatim: unsaved).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(unsaved)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: Places

    private var list: some View {
        let folders = places.filter(\.isFolder)
        return List(selection: $selection) {
            Section("페이지") { ForEach(places.filter { !$0.isFolder }) { row($0) } }
            if !folders.isEmpty { Section("폴더") { ForEach(folders) { row($0) } } }
        }
        .accessibilityLabel("페이지와 폴더")
        .accessibilityIdentifier("lock.places")
    }

    private func row(_ place: LockCatalog.Place) -> some View {
        HStack(spacing: 8) {
            Image(systemName: place.isFolder ? "folder" : "rectangle")
                .foregroundStyle(place.isReachable ? Color.green : Color.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: place.name).lineLimit(1).help(place.name)
                Text(verbatim: place.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
        .tag(place.id)
    }

    @ViewBuilder private var detail: some View {
        if let place {
            let keys = session.catalog.keys(on: place.id)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        placeSection(place)
                        if keys.isEmpty { SettingsNote("할당한 키가 없습니다.") }
                        ForEach(keys) { key in
                            LockKeyCard(session: session, key: key, device: device, block: session.block,
                                        isEdited: place.id == model.page && key.index == model.selection,
                                        name: { name($0) })
                        }
                    }
                    .padding(16)
                }
                .onAppear {
                    if place.id == model.page, keys.contains(where: { $0.id == model.selection }) {
                        proxy.scrollTo(model.selection, anchor: .center)
                    }
                }
            }
            .id(place.id)
        }
    }

    @ViewBuilder private func placeSection(_ place: LockCatalog.Place) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: place.name).font(.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim: place.status).font(.caption).foregroundStyle(.secondary)
            if place.isFolder {
                if place.uses > 0 {
                    DisclosureGroup("여는 위치 \(place.uses)곳 · 권한은 모두 함께 바뀝니다") {
                        ForEach(Array(FolderUsage.active(of: place.id, in: session.catalog.board).enumerated()),
                                id: \.offset) { _, usage in
                            SettingsNote(usage.text(names: session.catalog.names))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.callout)
                }
            } else {
                let isEmpty = session.catalog.board.lockableKeyCount(place.id) == 0
                let hint: String = session.block.map { "지금은 바꿀 수 없습니다. \($0)" }
                    ?? (isEmpty ? "잠금 중 보이는 키가 없습니다." : "")
                Toggle("이 페이지를 잠금 중 표시", isOn: Binding(
                    get: { place.isOn }, set: { session.request(.page(place.id, $0)) }
                ))
                .toggleStyle(.switch)
                .disabled(session.block != nil || (isEmpty && !place.isOn))
                .accessibilityHint(hint)
                .accessibilityIdentifier("lock.page")
                if isEmpty { SettingsNote("잠금 중 보이는 키가 없습니다. 키의 ‘잠금 중 표시’를 먼저 켜세요.") }
            }
        }
    }

    /// Adds the device name if the editor knows it.
    private func name(_ action: KeyAction) -> String {
        let text = model.summary(of: action)
        guard case .ha(let binding) = action,
              let title = model.entityTitle(of: binding.entityID, on: binding.serverID) else { return text }
        return "\(text) · \(title)"
    }

    // MARK: Selection

    private var selectionBar: some View {
        let allowing = session.selectionBlock(allowing: true), revoking = session.selectionBlock(allowing: false)
        return VStack(alignment: .leading, spacing: 8) {
            if let notice = session.notice {
                Label(notice.text, systemImage: notice.kind == .success ? "checkmark.circle.fill" : "info.circle.fill")
                    .font(.callout)
                    .foregroundStyle(notice.kind == .success ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if session.selected.isEmpty {
                    SettingsNote("실행 권한을 바꿀 입력을 고르세요. 여러 페이지와 폴더에서 함께 고를 수 있습니다.")
                } else {
                    selectedMenu
                    Button("선택 해제") { session.clearSelection() }
                    // Only a mixed selection has no change at all.
                    if let allowing, revoking != nil { SettingsNote(allowing) }
                }
                Spacer(minLength: 8)
                Button("허용 취소…") { session.requestSelection(allowing: false) }
                    .disabled(session.block != nil || revoking != nil)
                    .help(session.block ?? revoking ?? "고른 입력을 잠금 중에 실행하지 못하게 합니다.")
                    .accessibilityIdentifier("lock.revoke")
                Button("실행 허용…") { session.requestSelection(allowing: true) }
                    .disabled(session.block != nil || allowing != nil)
                    .help(session.block ?? allowing ?? "고른 입력을 잠금 중에도 실행할 수 있게 합니다.")
                    .accessibilityIdentifier("lock.allow")
            }
        }
        .padding(14)
    }

    /// Also names what is selected on other pages.
    private var selectedMenu: some View {
        Menu("\(session.selected.count)개 선택") {
            ForEach(session.catalog.sorted(session.selected), id: \.self) { input in
                Button("\(session.catalog.location(input)) 빼기") { session.select(input, false) }
            }
        }
        .fixedSize()
        .help("고른 입력을 확인하고 하나씩 뺍니다.")
    }
}

// MARK: - Key

private struct LockKeyCard: View {
    @ObservedObject var session: LockPermissionsSession
    let key: LockKey
    let device: DeckController
    /// Why no change can be saved now, or nil.
    let block: String?
    /// Selected in the editor behind the sheet.
    let isEdited: Bool
    let name: (KeyAction) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            title
            if key.entry.kind != .regular { SettingsNote("자동 표시 · \(key.visibility)") }
            ForEach(key.switches) { row($0) }
            if let note = key.automaticNote { SettingsNote(note) }
            Divider()
            ForEach(session.catalog.gestures(of: key, name: name)) { row($0) }
            LockConnectionNote(entry: key.entry, device: device)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.5)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(key.index + 1)번 키 \(key.entry.tile.listName)")
    }

    private var title: some View {
        let symbol = key.entry.tile.symbol
        return HStack(spacing: 8) {
            Image(systemName: symbol.isEmpty ? "textformat" : symbol)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(verbatim: "\(key.index + 1)번 · \(key.entry.tile.listName)").font(.callout.bold()).lineLimit(1)
            if isEdited { Text("편집기에서 선택함").font(.caption).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
    }

    private func row(_ item: LockSwitch) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(item.title, isOn: Binding(
                get: { item.isOn }, set: { session.request(key.change(item.id, to: $0)) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(block != nil || !item.canSwitch)
            .accessibilityHint(item.hint(block: block))
            if let note = item.note { SettingsNote(note).accessibilityHidden(true) }
        }
    }

    private func row(_ gesture: LockGesture) -> some View {
        let badge = gesture.badge
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if gesture.isSelectable {
                Toggle("\(gesture.title) \(gesture.action) 고르기", isOn: Binding(
                    get: { session.selected.contains(gesture.input) }, set: { session.select(gesture.input, $0) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .frame(width: 18)
            } else {
                Color.clear.frame(width: 18, height: 1).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(gesture.title) · \(gesture.action)").font(.callout)
                SettingsNote(gesture.reason)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Label(badge.text, systemImage: badge.symbol)
                .font(.caption)
                .foregroundStyle(badge.color)
                .fixedSize()
        }
    }
}

// MARK: - Review

private struct LockReview: View {
    let plan: LockPlan
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("잠금 권한을 바꿀까요?", systemImage: "lock.trianglebadge.exclamationmark.fill")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("바뀌는 위치와 함께 달라지는 내용입니다. 확인하기 전에는 아무것도 바꾸지 않습니다.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(plan.details.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
            .accessibilityLabel("변경 내용")
            HStack {
                Spacer()
                Button("취소", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button("변경 적용", action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("lock.confirm")
            }
        }
        .padding(20)
        .frame(width: 540, height: 440)
    }
}
