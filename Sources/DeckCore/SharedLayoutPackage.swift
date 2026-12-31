import Foundation

/// AC-087. A complete layout to give to someone else: every action, list, live value and user icon.
/// Writes version 2, and also reads version 1. Reading looks up, opens and grants nothing.
///
/// The file has no field for logins, tokens or identifiers of the sending Mac. Servers, apps and
/// battery devices get new identifiers on every read, so apps and devices must be chosen again.
public struct SharedLayoutPackage: Sendable {
    static let version = 2
    /// The size limit of a backup. The board inside must also fit the board file.
    static let sizeLimit = 20 * 1024 * 1024

    /// Has no lock permissions at all.
    public let layout: SharedLayout
    public let settings: SharedLayoutSettings?
    /// Each distinct user icon once.
    public let icons: [AppIcon]
    /// What to check or choose again, one item per line.
    public let warnings: [String]
    /// How the sender's lock screen was set up, one item per line. For information only.
    public let lockDefinitions: [String]
    public let isLegacy: Bool

    /// `server` is the board's ID of the server at `address`. `symbols` are the system symbols on this Mac.
    public static func encode(_ board: Board, address: String?, server: UUID?, symbols: Set<String>,
                              settings: SharedLayoutSettings? = nil, home: String = NSHomeDirectory()) throws -> Data {
        guard SharedLayout.isValidAddress(address), let board = try? board.validated() else {
            throw SharedLayoutError.invalid
        }
        var writer = SharedCompleteWriter(board, symbols: symbols, home: home)
        let file = try writer.file(board, address: address, server: server, settings: settings)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(file) else { throw SharedLayoutError.invalid }
        _ = try decode(data, home: home) // Never hand out a file that cannot be read back.
        return data
    }

    public static func decode(_ data: Data, home: String = NSHomeDirectory()) throws -> SharedLayoutPackage {
        struct Header: Decodable {
            let format: String
            let formatVersion: Int
        }
        guard data.count <= sizeLimit else { throw SharedLayoutError.tooLarge }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.format == SharedLayout.format else {
            throw SharedLayoutError.notSharedLayout
        }
        if header.formatVersion == SharedLayout.version {
            let layout = try SharedLayout.decode(data)
            return SharedLayoutPackage(layout: layout, settings: nil, icons: [],
                                       warnings: ["이전 공유 형식입니다. 앱·파일·웹 주소, 단축키와 이미지는 파일에 없습니다."],
                                       lockDefinitions: [], isLegacy: true)
        }
        guard header.formatVersion == version else { throw SharedLayoutError.unsupportedVersion }
        do {
            let file = try decoder.decode(SharedCompleteFile.self, from: data)
            guard SharedLayout.isValidAddress(file.address), file.settings?.isValid ?? true else {
                throw SharedLayoutError.invalid
            }
            var reader = try SharedCompleteReader(file, home: home)
            let board = try reader.board()
            let server = file.address == nil ? nil : file.addressServer.flatMap { reader.servers[$0] }
            return SharedLayoutPackage(
                layout: SharedLayout(board: board, address: file.address, addressServer: server),
                settings: file.settings, icons: file.icons, warnings: reader.warnings(board),
                lockDefinitions: reader.lockDefinitions(board), isLegacy: false)
        } catch {
            // Decoding errors may quote the file.
            throw SharedLayoutError.invalid
        }
    }
}

// MARK: - Writing

private struct SharedCompleteWriter {
    private typealias File = SharedCompleteFile

    /// Positions in order of first use.
    private struct Numbers<Item: Hashable> {
        private(set) var items: [Item] = []
        private(set) var positions: [Item: Int] = [:]

        init(_ items: [Item] = []) { for item in items { _ = number(item) } }

        mutating func number(_ item: Item) -> Int {
            if let known = positions[item] { return known }
            positions[item] = items.count
            items.append(item)
            return items.count - 1
        }
    }

    private let homePath: String
    private let symbols: Set<String>
    private let pages: Numbers<UUID>
    private let folders: Numbers<UUID>
    private let lists: Numbers<UUID>
    private var servers = Numbers<UUID>()
    private var apps = Numbers<AppTarget>()
    private var devices = Numbers<BatteryTarget>()
    private var icons = Numbers<AppIcon>()

    /// Needs a validated board.
    init(_ board: Board, symbols: Set<String>, home: String) {
        homePath = home
        self.symbols = symbols
        pages = Numbers(board.pages)
        folders = Numbers(board.folderIDs)
        lists = Numbers(board.multis.map(\.id))
    }

    mutating func file(_ board: Board, address: String?, server: UUID?,
                       settings: SharedLayoutSettings?) throws -> SharedCompleteFile {
        let panels = Dictionary(board.restorePanels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let locked = Set(board.lockedPages)
        var used = Set(board.pages.compactMap(board.pageName).map(Board.comparable))
        var pagePanels: [File.Panel] = [], folderPanels: [File.Panel] = []
        for id in board.pages {
            guard let source = panels[id] else { throw SharedLayoutError.invalid }
            var name = board.pageName(id)
            if let original = name {
                let clean = caption(original)
                if clean != original {
                    var candidate = clean, suffix = 1
                    while !used.insert(Board.comparable(candidate)).inserted {
                        suffix += 1
                        candidate = "\(SharedLayoutPrivacy.hidden) \(suffix)"
                    }
                    name = candidate
                }
            }
            pagePanels.append(try panel(source, name: name, locked: locked.contains(id)))
        }
        for id in board.folderIDs {
            guard let source = panels[id] else { throw SharedLayoutError.invalid }
            folderPanels.append(try panel(source, name: source.name.map(caption), locked: false))
        }
        let actions = try board.multis.map { try list($0) }
        return File(
            format: SharedLayout.format, formatVersion: SharedLayoutPackage.version, address: address,
            addressServer: address == nil ? nil : server.flatMap { servers.positions[$0] }, grid: board.grid,
            start: try number(board.normalStart, in: pages),
            lockedStart: try board.activeLockedStart.map { try number($0, in: pages) },
            usesCommonTiming: board.usesCommonTiming, timing: board.timing,
            pages: pagePanels, folders: folderPanels, lists: actions,
            apps: apps.items.map { File.App(path: path($0.path), bundleID: $0.isWebApp ? nil : $0.bundleID) },
            devices: devices.items.map(\.kind), icons: icons.items, settings: settings)
    }

    private func path(_ path: String) -> String { SharedLayoutPrivacy.path(path, home: homePath) }
    private func caption(_ text: String) -> String { SharedLayoutPrivacy.caption(text, home: homePath) }

    private func number(_ id: UUID, in numbers: Numbers<UUID>) throws -> Int {
        guard let number = numbers.positions[id] else { throw SharedLayoutError.invalid }
        return number
    }

    private mutating func home(_ server: UUID, _ entity: String) -> SharedCompleteFile.Home {
        File.Home(server: servers.number(server), entity: entity)
    }

    private mutating func panel(_ source: Board.Panel, name: String?, locked: Bool) throws -> SharedCompleteFile.Panel {
        var panel = File.Panel(name: name, climate: nil, locked: locked ? true : nil, slots: [])
        if let climate = source.source { panel.climate = home(climate.serverID, climate.entityID) }
        for entry in source.slots {
            if let entry { panel.slots.append(try key(entry)) } else { panel.slots.append(nil) }
        }
        return panel
    }

    private mutating func key(_ entry: Entry) throws -> SharedCompleteFile.Key {
        let raw = entry.tile.symbol
        // Another name may come from a damaged or edited file, and could say anything.
        let symbol = raw.isEmpty || symbols.contains(raw) ? raw : "questionmark.app"
        var key = File.Key(title: caption(entry.tile.title), subtitle: entry.tile.subtitle.map(caption),
                           symbol: symbol, color: entry.tile.colorIndex, kind: entry.kind)
        key.icon = entry.tile.appIcon.map { icons.number($0) }
        key.folder = try entry.child.map { try number($0, in: folders) }
        key.tap = try entry.action.map { try action($0) }
        key.hold = try entry.longAction.map { try action($0) }
        if entry.suppressDefaultLong { key.suppressDefaultHold = true }
        key.cancelHold = entry.cancelOverride
        if let display = entry.display {
            key.display = File.Display(kind: display.kind, source: home(display.serverID, display.entityID),
                                       attribute: display.attribute, thresholdHours: display.thresholdHours)
        }
        key.service = entry.serviceDisplay
        key.showStatus = entry.showStatus
        if let background = entry.appBackground {
            key.background = File.Background(app: apps.number(background.target), running: background.running,
                                             stopped: background.stopped)
        }
        if let battery = entry.battery {
            // Stored battery rules require a target. An unfinished editor draft cannot be exported.
            guard let target = battery.target else { throw SharedLayoutError.invalid }
            key.battery = File.Battery(device: devices.number(target), icon: battery.icon, palette: battery.background)
        }
        key.issue = entry.importIssue
        key.draft = try entry.importDraft.map { try draft($0) }
        let locks = Self.locks(entry)
        if !locks.isEmpty { key.locks = locks }
        return key
    }

    private static func locks(_ entry: Entry) -> [SharedCompleteFile.Lock] {
        var locks: [File.Lock] = []
        func add(_ lock: File.Lock, _ isOn: Bool?) { if isOn == true { locks.append(lock) } }
        add(.visible, entry.kind == .regular && entry.visible)
        add(.control, entry.action.map { $0.withoutLockedExecution != nil })
        add(.holdControl, entry.longAction.map { $0.withoutLockedExecution != nil })
        add(.status, entry.homeStatusLocked)
        add(.holdStatus, entry.longHomeStatusLocked)
        add(.value, entry.display?.showLocked)
        add(.background, entry.appBackground?.showLocked)
        add(.battery, entry.battery?.showLocked)
        add(.service, entry.serviceLocked)
        return locks
    }

    private mutating func action(_ action: KeyAction) throws -> SharedCompleteFile.Action {
        switch action {
        case .ha(let binding):
            let target = home(binding.serverID, binding.entityID)
            return binding.power == .toggle ? .home(target) : .power(target, binding.power)
        case .discord(let binding): return .discord(binding.action)
        case .obs(let output): return .obs(output)
        case .folder(let id): return .folder(try number(id, in: folders))
        // The climate is the one of the folder.
        case .preset(let preset): return .preset(entity: preset.item.entityID, title: caption(preset.item.title))
        case .previousPage: return .previousPage
        case .nextPage: return .nextPage
        case .local(let action): return .local(local(action))
        case .quota(let binding): return .quota(binding.target)
        case .multi(let id): return .list(try number(id, in: lists))
        }
    }

    private mutating func local(_ action: LocalAction) -> SharedCompleteFile.Local {
        switch action {
        case .app(let value): return .app(path(value))
        case .openApp(let app): return .openApp(apps.number(app))
        case .quit(let app): return .quit(apps.number(app))
        case .file(let value): return .file(path(value))
        case .folder(let value): return .folder(path(value))
        case .url(let address):
            return SharedLayoutPrivacy.isSafe(address: address) ? .url(address, trimmed: false)
                : .url(SharedLayoutPrivacy.origin(of: address), trimmed: true)
        case .media(let media): return .media(media)
        case .shortcut(let binding):
            switch binding.target {
            case .current: return .shortcut(binding.chord, .current)
            case .application(let bundleID, let value):
                let id = bundleID.hasPrefix(AppTarget.webPrefix) ? nil : bundleID
                return .shortcut(binding.chord, .application(bundleID: id, path: path(value)))
            }
        }
    }

    /// `earlier` holds the IDs of the steps before this one.
    private mutating func command(_ command: MultiCommand, earlier: [UUID]) throws -> SharedCompleteFile.Command {
        switch command {
        case .delay(let tenths): return .delay(tenths)
        case .ha(let server, let entity, let power): return .home(home(server, entity), power)
        case .discord(let voice): return .discord(voice)
        case .obs(let output): return .obs(output)
        case .folder(let id): return .folder(try number(id, in: folders))
        case .page(let id): return .page(try number(id, in: pages))
        case .local(let action, let wait): return .local(local(action), wait: wait)
        case .shortcut(let chord, let id):
            guard let step = earlier.firstIndex(of: id) else { throw SharedLayoutError.invalid }
            return .shortcut(chord, step: step)
        }
    }

    private mutating func list(_ source: MultiAction) throws -> SharedCompleteFile.List {
        var list = File.List(name: caption(source.name), preflight: source.requiresTargetPreflight, steps: [])
        for (index, step) in source.steps.enumerated() {
            let earlier = source.steps.prefix(index).map(\.id)
            list.steps.append(File.Step(command: try command(step.command, earlier: earlier),
                                        continueOnFailure: step.continueOnFailure))
        }
        return list
    }

    private mutating func draft(_ draft: ImportDraft) throws -> SharedCompleteFile.Draft {
        switch draft {
        case .media(let action): return .media(action)
        case .multi(let source):
            var steps: [File.DraftStep] = []
            for (index, step) in source.enumerated() {
                var item = File.DraftStep(kind: step.kind, command: nil, chord: step.suggestedChord)
                if let next = step.command, !Self.hasUnsafeAddress(next) {
                    item.command = try command(next, earlier: source.prefix(index).map(\.id))
                }
                steps.append(item)
            }
            return .steps(File.DraftSteps(steps: steps))
        }
    }

    private static func hasUnsafeAddress(_ command: MultiCommand) -> Bool {
        guard case .local(.url(let address), _) = command else { return false }
        return !SharedLayoutPrivacy.isSafe(address: address)
    }
}

// MARK: - Reading

/// Checks numbers and privacy rules. `Board.validated()` checks names, entities, paths, links and depth.
private struct SharedCompleteReader {
    private typealias File = SharedCompleteFile

    private enum Place {
        case key(UUID, Int)
        case list(String, Int)
    }

    private let file: SharedCompleteFile
    private let home: String
    private(set) var servers: [Int: UUID] = [:]
    private var pages: [UUID] = []
    private var folders: [UUID] = []
    private var lists: [UUID] = []
    private let apps: [AppTarget]
    private let devices: [BatteryTarget]
    private var usedIcons = Set<Int>()
    private var notes: [(place: Place, text: String)] = []
    private var locks: [(place: Place, text: String)] = []
    private var hasPaths = false

    init(_ file: SharedCompleteFile, home: String) throws {
        self.file = file
        self.home = home
        apps = try file.apps.map { app in
            // An identity that matches no app on any disk, until the user chooses one.
            let bundleID = app.bundleID ?? AppTarget.webPrefix + UUID().uuidString
            let target = AppTarget(path: try Self.path(app.path, home: home), bundleID: bundleID,
                                   identity: "shared-" + UUID().uuidString, isWebApp: app.bundleID == nil)
            guard target.isValid else { throw SharedLayoutError.invalid }
            return target
        }
        devices = file.devices.map { kind in
            let id = (UUID().uuidString + UUID().uuidString).lowercased().filter { $0 != "-" }
            return BatteryTarget(kind: kind, id: id)
        }
    }

    mutating func board() throws -> Board {
        var base = Board(first: [], grid: file.grid)
        base.timing = file.timing
        base.usesCommonTiming = file.usesCommonTiming
        let added: [Board.NewPanel] = file.pages.dropFirst().map { _ in (id: UUID(), name: nil, keys: []) }
        if !added.isEmpty { try base.append(added) }
        pages = base.pages
        folders = file.folders.map { _ in UUID() }
        lists = file.lists.map { _ in UUID() }

        var names: [UUID: String] = [:]
        var panels: [Board.Panel] = []
        for (id, source) in zip(pages, file.pages) {
            names[id] = source.name
            panels.append(try panel(source, id: id, name: nil))
        }
        for (id, source) in zip(folders, file.folders) {
            guard source.locked != true else { throw SharedLayoutError.invalid }
            panels.append(try panel(source, id: id, name: source.name))
        }
        var actions: [MultiAction] = []
        for (id, source) in zip(lists, file.lists) { actions.append(try list(source, id: id)) }
        // Nothing may travel along unseen.
        guard usedIcons.count == file.icons.count else { throw SharedLayoutError.invalid }
        if let start = file.lockedStart { _ = try item(start, of: pages) }
        var board = try base.restoring(panels, pages: pages, names: names, locked: [], start: nil,
                                       lists: actions, appending: false)
        if file.start != 0 { try board.setStart(try item(file.start, of: pages), locked: false) }
        return board
    }

    // MARK: Notes

    private static func label(_ place: Place, _ board: Board) -> String {
        switch place {
        case .key(let panel, let index): "\(SharedLayout.quoted(board.pageLabel(panel))) · \(index + 1)번"
        case .list(let name, let step): "다중 동작 \(SharedLayout.quoted(name)) · \(step + 1)단계"
        }
    }

    func warnings(_ board: Board) -> [String] {
        var lines: [String] = []
        if !servers.isEmpty { lines.append("Home Assistant 기기는 새 연결로 바뀌었습니다. 현재 연결을 지정하거나 키에서 다시 고르세요.") }
        if !apps.isEmpty { lines.append("앱 실행·종료·배경의 대상 앱은 이 Mac에서 다시 골라야 동작합니다.") }
        if hasPaths { lines.append("앱·파일·폴더 위치는 확인하지 않았습니다. ‘~’는 파일을 여는 사람의 홈 폴더입니다.") }
        return lines + notes.map { "\(Self.label($0.place, board)) · \($0.text)" }
    }

    func lockDefinitions(_ board: Board) -> [String] {
        var lines: [String] = []
        for (id, page) in zip(pages, file.pages) where page.locked == true {
            lines.append("\(SharedLayout.quoted(board.pageLabel(id))) · 잠금 페이지")
        }
        if let start = file.lockedStart, pages.indices.contains(start) {
            lines.append("잠금 시작 · \(SharedLayout.quoted(board.pageLabel(pages[start])))")
        }
        return lines + locks.map { "\(Self.label($0.place, board)) · \($0.text)" }
    }

    // MARK: Values

    private func item<T>(_ number: Int, of items: [T]) throws -> T {
        guard items.indices.contains(number) else { throw SharedLayoutError.invalid }
        return items[number]
    }

    private mutating func server(_ number: Int) -> UUID {
        if let known = servers[number] { return known }
        let id = UUID()
        servers[number] = id
        return id
    }

    /// Refuses what the writer would have replaced.
    private static func path(_ path: String, home: String) throws -> String {
        guard SharedLayoutPrivacy.path(path, home: nil) == path else { throw SharedLayoutError.invalid }
        return SharedLayoutPrivacy.expanded(path, home: home)
    }

    private mutating func path(_ path: String) throws -> String {
        hasPaths = true
        return try Self.path(path, home: home)
    }

    private mutating func panel(_ source: SharedCompleteFile.Panel, id: UUID, name: String?) throws -> Board.Panel {
        let climate = source.climate.map { HABinding(serverID: server($0.server), entityID: $0.entity) }
        var slots: [Entry?] = []
        for (index, key) in source.slots.enumerated() {
            if let key { slots.append(try entry(key, climate: climate, at: .key(id, index))) } else { slots.append(nil) }
        }
        return Board.Panel(id: id, slots: slots, name: name, source: climate)
    }

    private mutating func entry(_ key: SharedCompleteFile.Key, climate: HABinding?, at place: Place) throws -> Entry {
        var tile = Tile(title: key.title, symbol: key.symbol, colorIndex: key.color)
        tile.subtitle = key.subtitle
        if let icon = key.icon {
            tile.appIcon = try item(icon, of: file.icons)
            usedIcons.insert(icon)
        }
        var entry = Entry(tile: tile, kind: key.kind)
        entry.child = try key.folder.map { try item($0, of: folders) }
        if let tap = key.tap { entry.action = try action(tap, climate: climate, at: place) }
        if let hold = key.hold { entry.longAction = try action(hold, climate: climate, at: place) }
        entry.suppressDefaultLong = key.suppressDefaultHold ?? false
        entry.cancelOverride = key.cancelHold
        if let display = key.display {
            entry.display = KeyDisplay(kind: display.kind, serverID: server(display.source.server),
                                       entityID: display.source.entity, attribute: display.attribute,
                                       thresholdHours: display.thresholdHours)
        }
        entry.serviceDisplay = key.service
        entry.showStatus = key.showStatus
        if let background = key.background {
            entry.appBackground = AppBackground(target: try item(background.app, of: apps),
                                                running: background.running, stopped: background.stopped)
        }
        if let battery = key.battery {
            let target = try item(battery.device, of: devices)
            entry.battery = BatteryRule(target: target, icon: battery.icon, background: battery.palette)
            notes.append((place, "배터리를 표시할 \(target.kind.title)를 다시 고르세요."))
        }
        entry.importIssue = key.issue
        entry.importDraft = try key.draft.map { try draft($0, at: place) }
        if key.issue != nil { notes.append((place, "공유 전부터 동작이 정해지지 않은 키입니다.")) }
        if let definitions = key.locks {
            guard !definitions.isEmpty, Set(definitions).count == definitions.count else { throw SharedLayoutError.invalid }
            locks.append((place, definitions.map(\.title).joined(separator: ", ")))
        }
        return entry
    }

    private mutating func action(_ action: SharedCompleteFile.Action, climate: HABinding?, at place: Place) throws -> KeyAction {
        switch action {
        case .home(let home): return .ha(HABinding(serverID: server(home.server), entityID: home.entity))
        case .power(let home, let power):
            return .ha(HABinding(serverID: server(home.server), entityID: home.entity, power: power))
        case .discord(let action): return .discord(DiscordBinding(action))
        case .obs(let output): return .obs(output)
        case .folder(let number): return .folder(try item(number, of: folders))
        case .preset(let entity, let title):
            guard let climate else { throw SharedLayoutError.invalid }
            return .preset(ClimatePreset(serverID: climate.serverID, climateID: climate.entityID,
                                         item: HAPreset(entityID: entity, title: title)))
        case .previousPage: return .previousPage
        case .nextPage: return .nextPage
        case .local(let action): return .local(try local(action, at: place))
        case .quota(let target): return .quota(QuotaBinding(target))
        case .list(let number): return .multi(try item(number, of: lists))
        }
    }

    private mutating func local(_ action: SharedCompleteFile.Local, at place: Place) throws -> LocalAction {
        switch action {
        case .app(let value): return .app(try path(value))
        case .openApp(let number): return .openApp(try item(number, of: apps))
        case .quit(let number): return .quit(try item(number, of: apps))
        case .file(let value): return .file(try path(value))
        case .folder(let value): return .folder(try path(value))
        case .url(let address, let trimmed):
            guard SharedLayoutPrivacy.isSafe(address: address) else { throw SharedLayoutError.invalid }
            if trimmed { notes.append((place, "비밀 값이 있을 수 있어 웹 주소의 뒷부분을 뺐습니다. 주소를 다시 지정하세요.")) }
            return .url(address)
        case .media(let media): return .media(media)
        case .shortcut(let chord, .current): return .shortcut(ShortcutBinding(chord: chord))
        case .shortcut(let chord, .application(let bundleID, let value)):
            guard bundleID?.hasPrefix(AppTarget.webPrefix) != true else { throw SharedLayoutError.invalid }
            let id = bundleID ?? AppTarget.webPrefix + UUID().uuidString
            return .shortcut(ShortcutBinding(chord: chord, target: .application(bundleID: id, path: try path(value))))
        }
    }

    private mutating func command(_ command: SharedCompleteFile.Command, earlier: [UUID], at place: Place) throws -> MultiCommand {
        switch command {
        case .delay(let tenths): return .delay(tenths)
        case .home(let home, let power): return .ha(server(home.server), home.entity, power)
        case .discord(let voice): return .discord(voice)
        case .obs(let output): return .obs(output)
        case .folder(let number): return .folder(try item(number, of: folders))
        case .page(let number): return .page(try item(number, of: pages))
        case .local(let action, let wait): return .local(try local(action, at: place), wait: wait)
        case .shortcut(let chord, let step): return .shortcut(chord, openedBy: try item(step, of: earlier))
        }
    }

    private mutating func list(_ source: SharedCompleteFile.List, id: UUID) throws -> MultiAction {
        var steps: [MultiStep] = []
        for (index, step) in source.steps.enumerated() {
            let command = try command(step.command, earlier: steps.map(\.id), at: .list(source.name, index))
            steps.append(MultiStep(command: command, continueOnFailure: step.continueOnFailure))
        }
        var list = MultiAction(id: id, name: source.name, steps: steps)
        let isLocal = steps.contains { if case .local = $0.command { true } else { false } }
        // Nothing of a list runs before every target on this Mac was found.
        list.requiresTargetPreflight = isLocal ? true : source.preflight
        return list
    }

    private mutating func draft(_ draft: SharedCompleteFile.Draft, at place: Place) throws -> ImportDraft {
        switch draft {
        case .media(let action): return .media(action)
        case .steps(let source):
            var steps: [ImportDraftStep] = []
            for step in source.steps {
                let earlier = steps.map(\.id)
                let next = try step.command.map { try command($0, earlier: earlier, at: place) }
                steps.append(ImportDraftStep(id: UUID(), kind: step.kind, command: next, suggestedChord: step.chord))
            }
            return .multi(steps)
        }
    }
}
