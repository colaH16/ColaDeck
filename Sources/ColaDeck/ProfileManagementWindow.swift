import Accessibility
import AppKit
import DeckCore
import SwiftUI

// MARK: - Connection

/// Whether a kind of deck is in use now. Says nothing about the profile assigned to it.
enum ProfileDeckLink: Equatable {
    case off, connecting, inUse, connected, recovering, settling

    var title: String {
        switch self {
        case .off: "연결 안 됨"
        case .connecting: "연결 또는 복구 중"
        case .inUse: "USB 사용 중"
        case .connected: "연결됨"
        case .recovering: "자동 복구 중"
        case .settling: "처리 중"
        }
    }

    var symbol: String {
        switch self {
        case .off: "cable.connector.slash"
        case .connecting, .recovering, .settling: "arrow.triangle.2.circlepath"
        case .inUse, .connected: "cable.connector"
        }
    }

    /// Taking the profile away ends something. A connection that is already closing does not count.
    var isLive: Bool { self != .off && self != .settling }

    /// Only reads what the controllers already know. Never searches or opens USB.
    @MainActor
    static func current(_ deck: DeckID, of device: DeckController) -> ProfileDeckLink {
        switch deck.kind {
        case .mk2:
            if device.recovering { return .recovering }
            if device.stopping { return .settling }
            return device.isConnected ? .inUse : .off
        case .d200:
            if device.d200Together.isConnected { return .connected }
            if device.d200Controller.canDisconnect || device.d200Together.isActive { return .connecting }
            return device.d200Controller.busy ? .settling : .off
        }
    }
}

// MARK: - Draft

/// The names and assignments of all visible profiles at one moment.
struct ProfileSnapshot {
    var profiles: [ProfileID]
    var names: [ProfileID: String]
    /// Decks without a profile are left out.
    var assignments: [DeckID: ProfileID]
    /// Names of profiles that are not visible yet.
    var reserved: Set<String> = []
    /// Their boards cannot be used now, so no other deck may start to use them.
    var unusable: Set<ProfileID> = []
    /// Decks to connect when ColaDeck opens. Kept while a deck has no profile.
    var launch: Set<DeckID> = []

    /// Whether both lead to the same table. A board that becomes unusable does not make an edit outdated.
    func matches(_ other: ProfileSnapshot) -> Bool {
        profiles == other.profiles && names == other.names && assignments == other.assignments
            && reserved == other.reserved && launch == other.launch
    }
}

/// The saved choice to connect a kind of deck when ColaDeck opens. Only read then, so storing it never touches
/// a connection.
enum ProfileLaunch {
    static func key(_ kind: DeckGrid) -> String {
        switch kind {
        case .mk2: StartupPolicy.usbKey
        case .d200: StartupPolicy.d200Key
        }
    }

    static func read(_ defaults: UserDefaults) -> Set<DeckID> {
        Set(ProfileManagementDraft.decks.filter { defaults.bool(forKey: key($0.kind)) })
    }

    static func store(_ changes: [DeckID: Bool], in defaults: UserDefaults) {
        for (deck, isOn) in changes { defaults.set(isOn, forKey: key(deck.kind)) }
    }
}

extension ProfileSnapshot {
    /// Reveals no profile and changes nothing.
    @MainActor
    init(_ workspace: EditorWorkspace, launch: Set<DeckID> = []) {
        let visible = workspace.profiles
        var names: [ProfileID: String] = [:], assignments: [DeckID: ProfileID] = [:]
        for id in visible { names[id] = workspace.model(id).profileName }
        for deck in ProfileManagementDraft.decks { assignments[deck] = workspace.assignment(on: deck) }
        self.init(profiles: visible, names: names, assignments: assignments,
                  reserved: Set(workspace.models.filter { !visible.contains($0.grid) }.map { $0.profileName }),
                  unusable: Set(workspace.models.filter { $0.isProtected || $0.diagnostic != nil }.map { $0.grid }),
                  launch: launch)
    }
}

/// What the window shows and edits. Nothing outside changes with it.
struct ProfileManagementDraft {
    /// Two decks of one kind share an assignment.
    static let decks: [DeckID] = [.mk2, .d200]

    struct Effect: Equatable {
        let text: String
        var isWarning = false
    }

    private var base: ProfileSnapshot
    private(set) var latest: ProfileSnapshot
    private(set) var names: [ProfileID: String]
    private(set) var assignments: [DeckID: ProfileID]
    /// Belongs to the kind of deck, not to its profile, so another assignment leaves it alone.
    private(set) var launch: Set<DeckID>

    init(_ snapshot: ProfileSnapshot) {
        base = snapshot
        latest = snapshot
        names = snapshot.names
        assignments = snapshot.assignments
        launch = snapshot.launch
    }

    var profiles: [ProfileID] { base.profiles }

    var isDirty: Bool { changesProfiles || launch != base.launch }

    /// Names or assignments. Without these, the workspace has nothing to apply.
    var changesProfiles: Bool {
        assignments != base.assignments || profiles.contains { cleaned($0) != base.names[$0] }
    }

    /// Only what the user changed.
    var launchChanges: [DeckID: Bool] {
        var result: [DeckID: Bool] = [:]
        for deck in launch.symmetricDifference(base.launch) { result[deck] = launch.contains(deck) }
        return result
    }

    /// The profiles changed elsewhere during the edit, so applying it could undo that change.
    var isStale: Bool { !latest.matches(base) }

    var canApply: Bool { isDirty && !isStale && isValid }

    var isValid: Bool {
        profiles.allSatisfy { nameIssue($0) == nil } && Self.decks.allSatisfy { deck in
            guard let id = assignments[deck], id != base.assignments[deck] else { return true }
            return !latest.unusable.contains(id)
        }
    }

    /// Follows changes from elsewhere, but never replaces what the user has entered.
    mutating func receive(_ snapshot: ProfileSnapshot) {
        if isDirty { latest = snapshot } else { self = Self(snapshot) }
    }

    // MARK: Editing

    mutating func setName(_ name: String, for id: ProfileID) {
        guard profiles.contains(id) else { return }
        names[id] = name
    }

    /// A deck has one profile or none, so the same choice again removes it.
    mutating func toggle(_ id: ProfileID, on deck: DeckID) {
        guard canToggle(id, on: deck) else { return }
        assignments[deck] = assignments[deck] == id ? nil : id
    }

    /// Removing a profile that cannot be used, or restoring its saved assignment, stays possible.
    func canToggle(_ id: ProfileID, on deck: DeckID) -> Bool {
        profiles.contains(id)
            && (assignments[deck] == id || base.assignments[deck] == id || !latest.unusable.contains(id))
    }

    mutating func toggleLaunch(_ deck: DeckID) {
        guard canToggleLaunch(deck) else { return }
        launch.formSymmetricDifference([deck])
    }

    /// Without a profile, the choice can be cleared or restored, but not newly made.
    func canToggleLaunch(_ deck: DeckID) -> Bool {
        launch.contains(deck) || base.launch.contains(deck) || assignments[deck] != nil
    }

    /// Kept, but without effect until the deck has a profile again.
    func isLaunchPaused(_ deck: DeckID) -> Bool { launch.contains(deck) && assignments[deck] == nil }

    // MARK: Names

    private func cleaned(_ id: ProfileID) -> String? { names[id].flatMap(ProfilePreferences.cleaned) }

    /// As they will be stored. Only complete while all names are valid.
    var cleanedNames: [ProfileID: String] {
        var result: [ProfileID: String] = [:]
        for id in profiles { result[id] = cleaned(id) }
        return result
    }

    func nameIssue(_ id: ProfileID) -> String? {
        guard let name = cleaned(id) else { return "이름을 입력하세요." }
        if profiles.contains(where: { $0 != id && cleaned($0) == name }) { return "다른 프로필과 이름이 같습니다." }
        return base.reserved.contains(name) ? "아직 추가하지 않은 프로필의 이름입니다." : nil
    }

    // MARK: Effects

    /// Decks in use that would lose their profile and therefore their connection.
    func disconnected(_ link: (DeckID) -> ProfileDeckLink) -> Set<DeckID> {
        Set(Self.decks.filter { base.assignments[$0] != nil && assignments[$0] == nil && link($0).isLive })
    }

    func effects(_ link: (DeckID) -> ProfileDeckLink) -> [Effect] {
        var result: [Effect] = []
        for id in profiles {
            guard let old = base.names[id], let new = cleaned(id), old != new else { continue }
            result.append(Effect(text: "이름 변경: ‘\(old)’ → ‘\(new)’"))
        }
        for deck in Self.decks where assignments[deck] != base.assignments[deck] {
            let isLive = link(deck).isLive, title = deck.kind.managedTitle
            guard let id = assignments[deck] else {
                result.append(Effect(text: isLive
                    ? "\(title): 진행 중인 입력을 취소하고 연결을 해제해 USB를 반납합니다. 자동 복구도 취소합니다."
                    : "\(title): 사용하는 프로필이 없어집니다. 다시 지정하기 전에는 연결할 수 없습니다.", isWarning: isLive))
                if isLive, deck.kind == .d200 { result.append(Effect(text: Self.macroWarning, isWarning: true)) }
                continue
            }
            let name = cleaned(id) ?? base.names[id] ?? ""
            result.append(Effect(text: isLive
                ? "\(title): 연결을 유지하고 바로 ‘\(name)’ 프로필의 키를 표시하고 실행합니다. 진행 중인 입력은 취소합니다."
                : "\(title): ‘\(name)’ 프로필을 지정합니다. 지금 연결하지는 않습니다."))
        }
        for deck in Self.decks { result += launchEffects(deck) }
        return result
    }

    private func launchEffects(_ deck: DeckID) -> [Effect] {
        let title = deck.kind.managedTitle
        let connected = base.launch.contains(deck) && base.assignments[deck] != nil
        let connects = launch.contains(deck) && assignments[deck] != nil
        // Also when a remembered choice takes effect again with a new profile.
        if connects, !connected {
            let mode = deck.kind == .d200 ? "일반 연결로 " : ""
            let effect = Effect(text: "\(title): 다음에 앱을 실행할 때부터 \(mode)자동 연결합니다. 이 설정은 지금 연결을 바꾸지 않습니다.")
            return deck.kind == .d200 ? [effect, Effect(text: Self.launchWarning, isWarning: true)] : [effect]
        }
        if launch.contains(deck) != base.launch.contains(deck) {
            return [Effect(text: launch.contains(deck)
                ? "\(title): 자동 연결을 켜 두지만, 프로필을 지정할 때까지 자동 연결하지 않습니다."
                : "\(title): 앱을 실행할 때 자동 연결하지 않습니다. 이 설정은 지금 연결을 바꾸지 않습니다.")]
        }
        return connected && !connects
            ? [Effect(text: "\(title): 자동 연결 설정은 유지하지만, 프로필을 다시 지정할 때까지 자동 연결하지 않습니다.")] : []
    }

    /// In the window before and while the choice is made, because nothing asks again at launch.
    static let launchWarning =
        "D200은 앱을 실행할 때 다시 묻지 않고 일반 연결합니다. 연결되기 전이나 연결에 실패했을 때, 연결이 끊긴 뒤에는 기본 키보드 매크로가 다른 앱에 입력될 수 있습니다. ‘D200 연결됨’이 나올 때까지 D200의 키를 누르지 마세요."

    static let macroWarning =
        "D200 연결을 해제하면 보호가 끝나 기본 키보드 매크로가 다른 앱에 입력될 수 있습니다. 작업을 저장하고, 해제한 뒤에는 D200의 키를 누르지 마세요."
}

extension DeckGrid {
    /// The name of a kind of deck next to profile names. The same as in the device settings.
    var managedTitle: String { DeviceSettingsRow.name(self) }
}

// MARK: - Session

@MainActor
final class ProfileManagementSession: ObservableObject {
    struct Host {
        let snapshot: @MainActor () -> ProfileSnapshot
        let link: @MainActor (DeckID) -> ProfileDeckLink
        let console: @MainActor () -> ConsoleSession
        let apply: @MainActor ([ProfileID: String], [DeckID: ProfileID]) -> Bool
        let storeLaunch: @MainActor ([DeckID: Bool]) -> Void
    }

    @Published private(set) var draft: ProfileManagementDraft
    @Published private(set) var notice: EditorStatus?
    @Published var isAsking = false
    /// The decks that the open question is about.
    @Published private(set) var asked: Set<DeckID> = []
    private let host: Host

    init(host: Host) {
        self.host = host
        draft = ProfileManagementDraft(host.snapshot())
    }

    /// Drops all unapplied input. For opening, closing and an outdated edit.
    func reload() {
        draft = ProfileManagementDraft(host.snapshot())
        notice = nil
        asked = []
        isAsking = false
    }

    func refresh() { draft.receive(host.snapshot()) }

    func setName(_ name: String, for id: ProfileID) {
        // A field can report its text again without a change.
        guard draft.names[id] != name else { return }
        notice = nil
        draft.setName(name, for: id)
    }

    func toggle(_ id: ProfileID, on deck: DeckID) {
        notice = nil
        draft.toggle(id, on: deck)
    }

    func toggleLaunch(_ deck: DeckID) {
        notice = nil
        draft.toggleLaunch(deck)
    }

    /// Asks first if a deck in use would be disconnected.
    func apply() {
        guard isReady() else { return }
        let ending = draft.disconnected { host.link($0) }
        guard ending.isEmpty else {
            asked = ending
            isAsking = true
            return
        }
        perform(ending)
    }

    func confirm() {
        let accepted = asked
        cancelQuestion()
        guard !accepted.isEmpty, isReady() else { return }
        let ending = draft.disconnected { host.link($0) }
        // Another deck may have been connected while the question was open.
        guard ending.isSubset(of: accepted) else {
            return fail("확인하는 동안 연결 상태가 바뀌어 적용하지 않았습니다. 내용을 확인하고 다시 적용하세요.")
        }
        perform(ending)
    }

    func cancelQuestion() {
        asked = []
        isAsking = false
    }

    /// Checks against the present state, not against the last one drawn.
    private func isReady() -> Bool {
        notice = nil
        refresh()
        guard draft.isDirty else { return false }
        guard host.console() == .unlocked else {
            fail("Mac의 잠금이 풀린 상태인지 확인할 수 없어 적용하지 않았습니다.")
            return false
        }
        guard !draft.isStale else {
            fail("프로필이나 자동 연결 설정이 다른 곳에서 바뀌어 적용하지 않았습니다.")
            return false
        }
        guard draft.isValid else {
            fail("이름과 지정한 프로필의 상태를 확인하세요. 적용하지 않았습니다.")
            return false
        }
        return true
    }

    private func perform(_ ending: Set<DeckID>) {
        let launchChanges = draft.launchChanges
        // Applying the same profiles again could still interrupt a deck in use, so a launch choice alone never does.
        guard !draft.changesProfiles || host.apply(draft.cleanedNames, draft.assignments) else {
            refresh()
            return fail("변경을 적용하지 못했습니다. 입력한 내용은 그대로 있습니다.")
        }
        if !launchChanges.isEmpty { host.storeLaunch(launchChanges) }
        draft = ProfileManagementDraft(host.snapshot())
        // The end of a connection is not known here. The table shows it.
        notice = EditorStatus(kind: .success, text: ending.isEmpty
            ? "적용했습니다." : "적용하고 기기 연결 해제를 요청했습니다. ‘지금 연결’에서 확인하세요.")
    }

    private func fail(_ text: String) { notice = EditorStatus(kind: .failure, text: text) }

    // MARK: Question

    var questionTitle: String {
        let titles = ProfileManagementDraft.decks.filter(asked.contains).map(\.kind.managedTitle)
        return "\(titles.joined(separator: ", ")) 연결을 해제할까요?"
    }

    var questionMessage: String {
        var parts = ["사용하는 프로필이 없어져 진행 중인 입력을 취소하고 USB를 반납합니다. 자동 복구도 취소하며, 프로필을 다시 지정해도 바로 연결하지 않습니다."]
        if asked.contains(.d200) { parts.append(ProfileManagementDraft.macroWarning) }
        return parts.joined(separator: "\n\n")
    }
}

extension ProfileManagementSession.Host {
    static func live(_ device: DeckController) -> Self {
        Self(snapshot: { ProfileSnapshot(device.workspace, launch: ProfileLaunch.read(.standard)) },
             link: { ProfileDeckLink.current($0, of: device) },
             console: { ConsoleSession.current() },
             apply: { device.workspace.applyManagement(names: $0, assignments: $1) },
             storeLaunch: { ProfileLaunch.store($0, in: .standard) })
    }
}

// MARK: - Window

/// Manages names and assignments apart from the editor. Closing it drops everything that was not applied.
@MainActor
struct ProfileManagementWindow: View {
    static let id = "profiles"
    fileprivate static weak var anchor: NSView?

    /// All commands use this. There is only one window, and a minimized one comes back with its input.
    static func open(with openWindow: OpenWindowAction) {
        if let window = anchor?.window, window.isMiniaturized { window.deminiaturize(nil) }
        openWindow(id: id)
    }

    // The table depends on all of these. None of them is changed before ‘적용’.
    @ObservedObject private var device: DeckController
    @ObservedObject private var workspace: EditorWorkspace
    @ObservedObject private var mk2: EditorModel
    @ObservedObject private var d200: EditorModel
    @ObservedObject private var d200Controller: D200Controller
    @ObservedObject private var d200Together: D200Together
    @StateObject private var session: ProfileManagementSession
    // Only to notice a change in the startup settings or by a restore. The session reads and stores the choices.
    @AppStorage(StartupPolicy.usbKey) private var launchesMK2 = false
    @AppStorage(StartupPolicy.d200Key) private var launchesD200 = false
    @Environment(\.dismissWindow) private var dismissWindow

    init(device: DeckController) {
        _device = ObservedObject(wrappedValue: device)
        _workspace = ObservedObject(wrappedValue: device.workspace)
        _mk2 = ObservedObject(wrappedValue: device.workspace.mk2)
        _d200 = ObservedObject(wrappedValue: device.workspace.d200)
        _d200Controller = ObservedObject(wrappedValue: device.d200Controller)
        _d200Together = ObservedObject(wrappedValue: device.d200Together)
        _session = StateObject(wrappedValue: ProfileManagementSession(host: .live(device)))
    }

    var body: some View {
        Group {
            if workspace.needsChoice {
                ContentUnavailableView("먼저 편집할 프로필을 고르세요", systemImage: "square.stack.3d.up",
                                       description: Text("ColaDeck 편집 창에서 프로필을 고른 뒤 여기서 관리할 수 있습니다."))
            } else {
                content
            }
        }
        .frame(minWidth: 560, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .background(ProfileWindowAnchor().frame(width: 0, height: 0))
        // The scene can keep its state while the window is closed.
        .onAppear { session.reload() }
        .onDisappear { session.reload() }
        .onChange(of: Inputs(ProfileSnapshot(workspace))) { session.refresh() }
        .onChange(of: [launchesMK2, launchesD200]) { session.refresh() }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
        .alert(session.questionTitle, isPresented: $session.isAsking) {
            Button("연결 해제 및 적용", role: .destructive) { session.confirm() }
            // Return must not confirm: it could come from a macro of the D200 itself.
            Button("취소", role: .cancel) { session.cancelQuestion() }.keyboardShortcut(.defaultAction)
        } message: {
            Text(session.questionMessage)
        }
    }

    /// Tells when the session has to read the profiles again.
    private struct Inputs: Equatable {
        let snapshot: ProfileSnapshot

        init(_ snapshot: ProfileSnapshot) { self.snapshot = snapshot }

        static func == (old: Inputs, new: Inputs) -> Bool {
            old.snapshot.matches(new.snapshot) && old.snapshot.unusable == new.snapshot.unusable
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("프로필과 기기")
                            .font(.title2.bold())
                            .accessibilityAddTraits(.isHeader)
                        SettingsNote("이름을 바꾸고 각 기기에서 쓸 프로필을 고르세요. 한 기기에는 프로필을 하나만 지정합니다. 선택한 칸을 다시 누르면 지정을 해제합니다.")
                    }
                    if session.draft.isStale { staleBanner }
                    table
                    // Always here, so that it can be read before the choice is made.
                    Label(ProfileManagementDraft.launchWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("profiles.launch.warning")
                    effects
                    VStack(alignment: .leading, spacing: 4) {
                        SettingsNote("지정과 연결은 별개입니다. 프로필을 지정하거나 자동 연결을 켜도 지금 바로 연결하지 않습니다.")
                        SettingsNote("자동 연결은 이 Mac에서 기기 종류마다 따로 기억하며, 다른 프로필을 지정해도 그대로입니다.")
                        SettingsNote("같은 종류의 기기 두 대는 지정한 프로필을 함께 씁니다. 이름은 32자까지 저장합니다.")
                        if session.draft.profiles.count < ProfileID.allCases.count {
                            SettingsNote("프로필을 추가하려면 편집 창의 프로필 메뉴에서 ‘프로필 추가’를 고르세요.")
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
    }

    private var staleBanner: some View {
        HStack(spacing: 12) {
            Label("편집하는 동안 프로필이나 자동 연결 설정이 다른 곳에서 바뀌었습니다. 최신 내용을 불러오면 여기서 입력한 내용은 사라집니다.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("최신 내용 불러오기") { session.reload() }
                .fixedSize()
                .accessibilityIdentifier("profiles.reload")
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }

    // MARK: Table

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text("프로필 이름")
                ForEach(ProfileManagementDraft.decks, id: \.self) { deck in
                    Text(deck.kind.managedTitle).frame(width: 130).gridColumnAlignment(.center)
                }
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            Divider()
            ForEach(session.draft.profiles, id: \.self) { id in
                row(id)
                Divider()
            }
            ForEach(ProfileManagementDraft.decks, id: \.self) { deck in launchRow(deck) }
            Divider()
            GridRow {
                Text("지금 연결").foregroundStyle(.secondary)
                ForEach(ProfileManagementDraft.decks, id: \.self) { deck in
                    let link = ProfileDeckLink.current(deck, of: device)
                    Label(link.title, systemImage: link.symbol)
                        .foregroundStyle(link.isLive ? Color.primary : Color.secondary)
                        .frame(width: 130)
                        .accessibilityLabel("\(deck.kind.managedTitle) 지금 연결")
                        .accessibilityValue(link.title)
                }
            }
            .font(.callout)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }

    private func row(_ id: ProfileID) -> some View {
        let issue = session.draft.nameIssue(id)
        return GridRow {
            VStack(alignment: .leading, spacing: 4) {
                TextField("이름", text: Binding(get: { session.draft.names[id] ?? "" },
                                              set: { session.setName($0, for: id) }))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("프로필 이름")
                    .accessibilityHint(issue ?? "")
                    .accessibilityIdentifier("profiles.name.\(id.rawValue)")
                if let issue {
                    Text(issue).font(.caption).foregroundStyle(.red)
                }
                if session.draft.latest.unusable.contains(id) {
                    Text("배치를 확인해야 해서 새로 지정할 수 없습니다.").font(.caption).foregroundStyle(.orange)
                }
            }
            ForEach(ProfileManagementDraft.decks, id: \.self) { deck in cell(id, deck) }
        }
    }

    private func cell(_ id: ProfileID, _ deck: DeckID) -> some View {
        checkbox(session.draft.assignments[deck] == id,
                 label: "\(session.draft.names[id] ?? ""), \(deck.kind.managedTitle)에서 사용",
                 identifier: "profiles.use.\(id.rawValue).\(deck.kind.rawValue)") { session.toggle(id, on: deck) }
            .disabled(!session.draft.canToggle(id, on: deck))
    }

    /// One row for each kind of deck, with its checkbox in the column of that kind.
    private func launchRow(_ deck: DeckID) -> some View {
        let title = deck.kind.managedTitle
        let note = session.draft.isLaunchPaused(deck) ? "지정한 프로필이 없어 일시 중지됨"
            : session.draft.canToggleLaunch(deck) ? "" : "먼저 프로필을 지정하세요."
        return GridRow {
            VStack(alignment: .leading, spacing: 2) {
                Text("앱 실행 시 자동 연결")
                Text(title).font(.caption).foregroundStyle(.secondary)
                if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.orange) }
            }
            .fixedSize(horizontal: false, vertical: true)
            // The checkbox says all of this.
            .accessibilityHidden(true)
            ForEach(ProfileManagementDraft.decks, id: \.self) { column in
                if column == deck {
                    checkbox(session.draft.launch.contains(deck), label: "\(title), 앱 실행 시 자동 연결",
                             hint: deck.kind == .d200 ? "\(note) \(ProfileManagementDraft.launchWarning)" : note,
                             identifier: "profiles.launch.\(deck.kind.rawValue)") { session.toggleLaunch(deck) }
                        .disabled(!session.draft.canToggleLaunch(deck))
                } else {
                    Color.clear.frame(width: 130, height: 1).accessibilityHidden(true)
                }
            }
        }
    }

    private func checkbox(_ isOn: Bool, label: String, hint: String = "", identifier: String,
                          toggle: @escaping @MainActor () -> Void) -> some View {
        Toggle("", isOn: Binding(get: { isOn }, set: { if $0 != isOn { toggle() } }))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityLabel(label)
            .accessibilityHint(hint)
            .accessibilityIdentifier(identifier)
            .frame(width: 130, height: 32)
            // Behind the checkbox, so that a click on it counts only once.
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.accentColor.opacity(isOn ? 0.18 : 0.001))
                    .contentShape(Rectangle())
                    .onTapGesture { toggle() }
                    .accessibilityHidden(true)
            }
    }

    // MARK: Effects and commands

    private var effects: some View {
        let lines = session.draft.effects { ProfileDeckLink.current($0, of: device) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("적용하면").font(.headline).accessibilityAddTraits(.isHeader)
            if lines.isEmpty { SettingsNote("바뀌는 내용이 없습니다.") }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Label {
                    Text(verbatim: line.text).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: line.isWarning ? "exclamationmark.triangle.fill" : "arrow.right.circle")
                }
                .font(.callout)
                .foregroundStyle(line.isWarning ? Color.orange : Color.primary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = session.notice {
                let failed = notice.kind == .failure
                Label(notice.text, systemImage: failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(failed ? Color.red : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else if session.draft.isDirty {
                Label("적용하지 않은 변경이 있습니다. 창을 닫으면 사라집니다.", systemImage: "pencil.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button(session.draft.isDirty ? "취소" : "닫기") { dismissWindow(id: Self.id) }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("profiles.cancel")
            // No default button: Return could come from a macro of the D200 itself.
            Button("적용") { session.apply() }
                .buttonStyle(.borderedProminent)
                .disabled(!session.draft.canApply)
                .accessibilityIdentifier("profiles.apply")
        }
        .padding(14)
    }
}

/// Only finds the window again while it is minimized.
private struct ProfileWindowAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let anchor = NSView(frame: .zero)
        ProfileManagementWindow.anchor = anchor
        return anchor
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
