import Foundation

public enum SharedLayoutError: LocalizedError, Equatable, Sendable {
    case notSharedLayout
    case unsupportedVersion
    case tooLarge
    case invalid

    public var errorDescription: String? {
        switch self {
        case .notSharedLayout: "ColaDeck 공유 배치 파일이 아닙니다."
        case .unsupportedVersion: "이 버전에서 지원하지 않는 공유 배치 파일입니다."
        case .tooLarge: "공유 배치 파일이 허용된 크기를 넘었습니다."
        case .invalid: "공유 배치의 내용이 올바르지 않습니다."
        }
    }
}

/// A layout to give to someone else. Not a backup: it holds only what `SharedFile` can express, and
/// both directions rebuild every value from there. Anything else is lost on purpose.
///
/// `encode` and `decode` handle version 1 only. `SharedLayoutPackage` writes complete files and reads both.
public struct SharedLayout: Sendable {
    static let format = "ColaDeckSharedLayout"
    static let version = 1
    static let sizeLimit = 4 * 1024 * 1024
    static let maxPanels = 64 * 16
    private static let maxAddressBytes = 2048

    /// Has new IDs, also for Home Assistant servers, and no lock permissions.
    public let board: Board
    /// For display and mapping only. The caller validates it as a URL.
    public let address: String?
    /// The ID that stands in `board` for the server at `address`. Nil if unknown or not used by any key.
    public let addressServer: UUID?

    /// `server` is the board's ID of the server at `address`.
    public static func encode(_ board: Board, address: String?, server: UUID?,
                              symbols: Set<String>) throws -> Data {
        guard isValidAddress(address), let board = try? board.validated() else { throw SharedLayoutError.invalid }
        var writer = SharedWriter(board, symbols: symbols)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(writer.file(board, address: address, server: server)) else {
            throw SharedLayoutError.invalid
        }
        _ = try decode(data) // Never hand out a file that cannot be read back.
        return data
    }

    public static func decode(_ data: Data) throws -> SharedLayout {
        guard data.count <= sizeLimit else { throw SharedLayoutError.tooLarge }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(SharedHeader.self, from: data), header.format == format else {
            throw SharedLayoutError.notSharedLayout
        }
        guard header.formatVersion == version else { throw SharedLayoutError.unsupportedVersion }
        do {
            let file = try decoder.decode(SharedFile.self, from: data)
            guard isValidAddress(file.address), !file.pages.isEmpty,
                  file.pages.count + file.folders.count <= maxPanels else { throw SharedLayoutError.invalid }
            var reader = SharedReader()
            let board = try reader.board(file)
            let server = file.address == nil ? nil : file.addressServer.flatMap { reader.servers[$0] }
            return SharedLayout(board: board, address: file.address, addressServer: server)
        } catch {
            // Decoding errors may quote the file.
            throw SharedLayoutError.invalid
        }
    }

    static func isValidAddress(_ address: String?) -> Bool {
        guard let address else { return true }
        return (1...maxAddressBytes).contains(address.utf8.count)
            && address.unicodeScalars.allSatisfy { !isHidden($0) && !$0.properties.isWhitespace }
    }

    fileprivate static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// Text from a file must not be able to imitate other lines, or hide anything.
    static func quoted(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            // The joiner within emoji is harmless.
            if isHidden(scalar), scalar.value != 0x200D {
                result += "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return "‘\(result)’"
    }
}

// MARK: - File

private struct SharedHeader: Decodable {
    let format: String
    let formatVersion: Int
}

/// Everything a file can say. Pages, folders, lists and servers are referred to by number.
private struct SharedFile: Codable {
    struct Home: Codable {
        var server: Int
        var entity: String
    }

    enum Action: Codable {
        /// Toggles the device, or only shows a read-only entity.
        case home(Home)
        /// A fixed direction. A case of its own, so older versions refuse the file instead of toggling.
        case power(Home, HAPower)
        case discord(DiscordAction)
        case obs(OBSAction)
        case folder(Int)
        case preset(entity: String, title: String)
        case previousPage
        case nextPage
        case list(Int)
    }

    struct Display: Codable {
        var kind: DisplayKind
        var source: Home
        var attribute: String?
        var thresholdHours: Int?
    }

    struct Key: Codable {
        var title: String
        var subtitle: String?
        var symbol: String
        var color: Int
        var kind: KeyKind
        var folder: Int?
        var tap: Action?
        var hold: Action?
        var suppressDefaultHold: Bool?
        var display: Display?
        var service: ServiceDisplay?
        var showStatus: Bool?
        /// The key did something that cannot be shared, and now does nothing.
        var unsupported: Bool?
    }

    struct Panel: Codable {
        var name: String?
        var climate: Home?
        var slots: [Key?]
    }

    enum Command: Codable {
        case delay(Int)
        case home(Home, MultiPower)
        case discord(MultiVoice)
        case obs(MultiOutput)
        case folder(Int)
        case page(Int)
    }

    struct Step: Codable {
        var command: Command
        var continueOnFailure: Bool
    }

    struct List: Codable {
        var name: String
        var preflight: Bool?
        var steps: [Step]
    }

    var format: String
    var formatVersion: Int
    var address: String?
    var addressServer: Int?
    var grid: DeckGrid
    var pages: [Panel]
    var folders: [Panel]
    var lists: [List]
}

// Reject invalid dimensions before allocating per-key or step storage.
// JSONDecoder supplies the element count even for arrays consisting solely of nulls.
private extension KeyedDecodingContainer {
    func bounded<T: Decodable>(_ key: Key, count: ClosedRange<Int>) throws -> [T] {
        var elements = try nestedUnkeyedContainer(forKey: key)
        guard let n = elements.count, count.contains(n) else { throw SharedLayoutError.invalid }
        var result = [T]()
        result.reserveCapacity(n)
        for _ in 0..<n { result.append(try elements.decode(T.self)) }
        return result
    }
}

private extension SharedFile.Panel {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        climate = try c.decodeIfPresent(SharedFile.Home.self, forKey: .climate)
        slots = try c.bounded(.slots, count: 15...15)
    }
}

private extension SharedFile.List {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        preflight = try c.decodeIfPresent(Bool.self, forKey: .preflight)
        steps = try c.bounded(.steps, count: 2...10)
    }
}

private extension SharedFile {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        addressServer = try c.decodeIfPresent(Int.self, forKey: .addressServer)
        grid = try c.decode(DeckGrid.self, forKey: .grid)
        pages = try c.bounded(.pages, count: 1...64)
        folders = try c.bounded(.folders, count: 0...(SharedLayout.maxPanels - pages.count))
        lists = try c.decode([List].self, forKey: .lists)
    }
}

private extension ServiceDisplay {
    var isShareable: Bool {
        switch self {
        case .fixed, .microphone, .deafen, .recording, .replay: true
        case .claudeMax, .claudePro, .codex: false
        }
    }
}

private extension MultiAction {
    /// Leaving out single steps would change what a list does, so it is shared whole or not at all.
    var isShareable: Bool {
        steps.allSatisfy { step in
            switch step.command {
            case .delay, .ha, .discord, .obs, .folder, .page: true
            case .local, .shortcut: false
            }
        }
    }
}

// MARK: - Writing

private struct SharedWriter {
    private let pages: [UUID: Int]
    private let folders: [UUID: Int]
    private let lists: [UUID: Int]
    private var servers: [UUID: Int] = [:]

    private let symbols: Set<String>

    /// Needs a validated board and the system symbols available on the exporting Mac.
    init(_ board: Board, symbols: Set<String>) {
        self.symbols = symbols
        func numbered(_ ids: [UUID]) -> [UUID: Int] {
            Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }
        pages = numbered(board.pages)
        folders = numbered(board.folderIDs)
        lists = numbered(board.multis.filter(\.isShareable).map(\.id))
    }

    mutating func file(_ board: Board, address: String?, server: UUID?) throws -> SharedFile {
        let panels = Dictionary(board.restorePanels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var file = SharedFile(format: SharedLayout.format, formatVersion: SharedLayout.version, address: address,
                              grid: board.grid, pages: [], folders: [], lists: [])
        var used = Set(board.pages.compactMap(board.pageName).map(Board.comparable))
        var replacement = 0
        for id in board.pages {
            guard let source = panels[id] else { throw SharedLayoutError.invalid }
            var safeName = board.pageName(id)
            if let name = safeName, caption(name) != name {
                var candidate: String
                repeat {
                    replacement += 1
                    candidate = "비공개 \(replacement)"
                } while !used.insert(Board.comparable(candidate)).inserted
                safeName = candidate
            }
            file.pages.append(panel(source, name: safeName))
        }
        for id in board.folderIDs {
            guard let source = panels[id] else { throw SharedLayoutError.invalid }
            file.folders.append(panel(source, name: source.name))
        }
        for source in board.multis where source.isShareable { file.lists.append(try list(source)) }
        if address != nil { file.addressServer = server.flatMap { servers[$0] } }
        return file
    }

    private mutating func home(_ server: UUID, _ entity: String) -> SharedFile.Home {
        let number = servers[server] ?? servers.count
        servers[server] = number
        return SharedFile.Home(server: number, entity: entity)
    }

    // A caption may itself have been populated with a path or URL. Names still
    // require human review for private information, even after this filter.
    private func caption(_ value: String) -> String {
        if value.contains("://") || value.lowercased().hasPrefix("www.")
            || value.hasPrefix("/") || value.hasPrefix("~/") || value.hasPrefix("\\\\") {
            return "비공개"
        }
        return value
    }

    private mutating func panel(_ source: Board.Panel, name: String?) -> SharedFile.Panel {
        var panel = SharedFile.Panel(name: name.map(caption), slots: [])
        if let climate = source.source { panel.climate = home(climate.serverID, climate.entityID) }
        for entry in source.slots {
            if let entry { panel.slots.append(key(entry)) } else { panel.slots.append(nil) }
        }
        return panel
    }

    private mutating func key(_ entry: Entry) -> SharedFile.Key {
        let raw = entry.tile.symbol
        let symbol = raw.isEmpty || symbols.contains(raw) ? raw : "questionmark.app"
        var key = SharedFile.Key(title: caption(entry.tile.title), subtitle: entry.tile.subtitle.map(caption),
                                 symbol: symbol, color: entry.tile.colorIndex, kind: entry.kind)
        key.folder = entry.child.flatMap { folders[$0] }
        key.tap = action(entry.action)
        key.hold = action(entry.longAction)
        // A lost long press must not bring back the one built into the tap action.
        if entry.suppressDefaultLong || (entry.longAction != nil && key.hold == nil) { key.suppressDefaultHold = true }
        if let display = entry.display {
            key.display = SharedFile.Display(kind: display.kind, source: home(display.serverID, display.entityID),
                                             attribute: display.attribute, thresholdHours: display.thresholdHours)
        }
        key.service = entry.serviceDisplay.map { $0.isShareable ? $0 : .fixed }
        key.showStatus = entry.showStatus
        let hadAction = entry.action != nil || entry.longAction != nil || entry.importIssue != nil
        if hadAction, key.tap == nil, key.hold == nil { key.unsupported = true }
        return key
    }

    private mutating func action(_ action: KeyAction?) -> SharedFile.Action? {
        switch action {
        case .ha(let binding)?:
            let target = home(binding.serverID, binding.entityID)
            return binding.power == .toggle ? .home(target) : .power(target, binding.power)
        case .discord(let binding)?: return .discord(binding.action)
        case .obs(let output)?: return .obs(output)
        case .folder(let id)?: return folders[id].map { .folder($0) }
        // The climate is the one of the folder.
        case .preset(let preset)?: return .preset(entity: preset.item.entityID, title: caption(preset.item.title))
        case .previousPage?: return .previousPage
        case .nextPage?: return .nextPage
        case .multi(let id)?: return lists[id].map { .list($0) }
        case .local?, .quota?, nil: return nil
        }
    }

    private mutating func list(_ source: MultiAction) throws -> SharedFile.List {
        var list = SharedFile.List(name: caption(source.name), preflight: source.requiresTargetPreflight, steps: [])
        for step in source.steps {
            let command: SharedFile.Command
            switch step.command {
            case .delay(let tenths): command = .delay(tenths)
            case .ha(let server, let entity, let power): command = .home(home(server, entity), power)
            case .discord(let voice): command = .discord(voice)
            case .obs(let output): command = .obs(output)
            case .folder(let id):
                guard let number = folders[id] else { throw SharedLayoutError.invalid }
                command = .folder(number)
            case .page(let id):
                guard let number = pages[id] else { throw SharedLayoutError.invalid }
                command = .page(number)
            case .local, .shortcut: throw SharedLayoutError.invalid
            }
            list.steps.append(SharedFile.Step(command: command, continueOnFailure: step.continueOnFailure))
        }
        return list
    }
}

// MARK: - Reading

/// Checks numbers only. `Board.validated()` checks names, entities, slots, links, cycles and depth.
private struct SharedReader {
    private(set) var servers: [Int: UUID] = [:]
    private var pages: [UUID] = []
    private var folders: [UUID] = []
    private var lists: [UUID] = []

    mutating func board(_ file: SharedFile) throws -> Board {
        var base = Board(first: [], grid: file.grid)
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
            panels.append(try panel(source, id: id, name: source.name))
        }
        var actions: [MultiAction] = []
        for (id, source) in zip(lists, file.lists) { actions.append(try list(source, id: id)) }
        return try base.restoring(panels, pages: pages, names: names, locked: [], start: nil,
                                  lists: actions, appending: false)
    }

    private func item(_ number: Int, of ids: [UUID]) throws -> UUID {
        guard ids.indices.contains(number) else { throw SharedLayoutError.invalid }
        return ids[number]
    }

    private mutating func server(_ number: Int) -> UUID {
        if let known = servers[number] { return known }
        let id = UUID()
        servers[number] = id
        return id
    }

    private mutating func panel(_ source: SharedFile.Panel, id: UUID, name: String?) throws -> Board.Panel {
        let climate = source.climate.map { HABinding(serverID: server($0.server), entityID: $0.entity) }
        var slots: [Entry?] = []
        for key in source.slots {
            if let key { slots.append(try entry(key, climate: climate)) } else { slots.append(nil) }
        }
        return Board.Panel(id: id, slots: slots, name: name, source: climate)
    }

    private mutating func entry(_ key: SharedFile.Key, climate: HABinding?) throws -> Entry {
        var tile = Tile(title: key.title, symbol: key.symbol, colorIndex: key.color)
        tile.subtitle = key.subtitle
        var entry = Entry(tile: tile, kind: key.kind)
        entry.child = try key.folder.map { try item($0, of: folders) }
        entry.action = try action(key.tap, climate: climate)
        entry.longAction = try action(key.hold, climate: climate)
        entry.suppressDefaultLong = key.suppressDefaultHold ?? false
        if let display = key.display {
            entry.display = KeyDisplay(kind: display.kind, serverID: server(display.source.server),
                                       entityID: display.source.entity, attribute: display.attribute,
                                       thresholdHours: display.thresholdHours)
        }
        guard key.service?.isShareable ?? true else { throw SharedLayoutError.invalid }
        entry.serviceDisplay = key.service
        entry.showStatus = key.showStatus
        if key.unsupported == true { entry.importIssue = .unsupported }
        return entry
    }

    private mutating func action(_ action: SharedFile.Action?, climate: HABinding?) throws -> KeyAction? {
        switch action {
        case .home(let home)?: return .ha(HABinding(serverID: server(home.server), entityID: home.entity))
        case .power(let home, let power)?:
            return .ha(HABinding(serverID: server(home.server), entityID: home.entity, power: power))
        case .discord(let action)?: return .discord(DiscordBinding(action))
        case .obs(let output)?: return .obs(output)
        case .folder(let number)?: return .folder(try item(number, of: folders))
        case .preset(let entity, let title)?:
            guard let climate else { throw SharedLayoutError.invalid }
            return .preset(ClimatePreset(serverID: climate.serverID, climateID: climate.entityID,
                                         item: HAPreset(entityID: entity, title: title)))
        case .previousPage?: return .previousPage
        case .nextPage?: return .nextPage
        case .list(let number)?: return .multi(try item(number, of: lists))
        case nil: return nil
        }
    }

    private mutating func list(_ source: SharedFile.List, id: UUID) throws -> MultiAction {
        var steps: [MultiStep] = []
        for step in source.steps {
            let command: MultiCommand
            switch step.command {
            case .delay(let tenths): command = .delay(tenths)
            case .home(let home, let power): command = .ha(server(home.server), home.entity, power)
            case .discord(let voice): command = .discord(voice)
            case .obs(let output): command = .obs(output)
            case .folder(let number): command = .folder(try item(number, of: folders))
            case .page(let number): command = .page(try item(number, of: pages))
            }
            steps.append(MultiStep(command: command, continueOnFailure: step.continueOnFailure))
        }
        var list = MultiAction(id: id, name: source.name, steps: steps)
        list.requiresTargetPreflight = source.preflight
        return list
    }
}

// MARK: - Disclosure

extension SharedLayout {
    /// Every text and action in `board`, one item per line, to show before exporting or importing.
    /// Leaves out `address`.
    public var disclosure: [String] { details(for: board.grid).lines }

    public func details(for grid: DeckGrid) -> (lines: [String], serverNumbers: [UUID: Int]) {
        var writer = DisclosureWriter(board)
        let lines = writer.lines(board, grid: grid)
        return (lines, writer.servers)
    }
}

private struct DisclosureWriter {
    private var labels: [UUID: String] = [:]
    private var lists: [UUID: String] = [:]
    private(set) var servers: [UUID: Int] = [:]

    init(_ board: Board) {
        for id in board.pages { labels[id] = "페이지 " + Self.quoted(board.pageLabel(id)) }
        for panel in board.restorePanels {
            if let name = panel.name { labels[panel.id] = "폴더 " + Self.quoted(name) }
        }
        for list in board.multis { lists[list.id] = "다중 동작 " + Self.quoted(list.name) }
    }

    mutating func lines(_ board: Board, grid: DeckGrid) -> [String] {
        var lines: [String] = []
        for panel in board.restorePanels {
            let label = name(panel.id)
            if let climate = panel.source {
                lines.append("\(label) · 프리셋 기기 \(home(climate.serverID, climate.entityID))")
            } else {
                lines.append(label)
            }
            for (index, entry) in panel.slots.enumerated() {
                guard let entry else { continue }
                let place = "\(label) · \(index + 1)번" + (index < grid.keyCount ? "" : " (보관)")
                lines.append(([place] + details(entry)).joined(separator: " · "))
            }
        }
        for list in board.multis {
            let label = lists[list.id] ?? "다중 동작"
            lines.append(label)
            for (index, step) in list.steps.enumerated() {
                let suffix = step.continueOnFailure ? " · 실패해도 계속" : ""
                lines.append("\(label) · \(index + 1)단계 · \(text(step.command))\(suffix)")
            }
        }
        return lines
    }

    private static func quoted(_ text: String) -> String { SharedLayout.quoted(text) }

    private static func path(_ path: String) -> String {
        quoted(SharedLayoutPrivacy.abbreviated(path, home: NSHomeDirectory()))
    }

    private static func color(_ rgb: Int) -> String {
        let digits = String(rgb, radix: 16, uppercase: true)
        return "#" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits
    }

    private func name(_ id: UUID) -> String { labels[id] ?? "알 수 없는 위치" }

    private mutating func home(_ server: UUID, _ entity: String) -> String {
        let number = servers[server] ?? servers.count + 1
        servers[server] = number
        return "Home Assistant \(number) \(entity)"
    }

    private mutating func details(_ entry: Entry) -> [String] {
        var parts = [Self.quoted(entry.tile.title)]
        if let subtitle = entry.tile.subtitle { parts.append("둘째 줄 \(Self.quoted(subtitle))") }
        if let icon = entry.tile.appIcon {
            parts.append("사용자 이미지 \(icon.width)×\(icon.height)")
        } else {
            parts.append(entry.tile.symbol.isEmpty ? "아이콘 없음" : "아이콘 \(entry.tile.symbol)")
        }
        parts.append("색상 \(entry.tile.colorIndex + 1)")
        switch entry.kind {
        case .regular: break
        case .folder: parts.append((entry.child.map(name) ?? "폴더") + " 열기")
        case .next: parts.append("다음 페이지")
        case .previous: parts.append("이전 페이지")
        case .back: parts.append("뒤로")
        }
        if let action = entry.action { parts.append("짧게: \(text(action))") }
        if let action = entry.longAction { parts.append("길게: \(text(action))") }
        if entry.suppressDefaultLong { parts.append("기본 길게 동작 끔") }
        if let display = entry.display {
            var line = "표시: \(text(display.kind)) \(home(display.serverID, display.entityID))"
            if let attribute = display.attribute { line += " \(attribute)" }
            if let hours = display.thresholdHours { line += " 기준 \(hours)시간" }
            parts.append(line)
        }
        if let service = entry.serviceDisplay { parts.append("표시: \(text(service))") }
        if let cancels = entry.cancelOverride { parts.append(cancels ? "오래 누르면 취소" : "오래 눌러도 취소 안 함") }
        if let background = entry.appBackground {
            parts.append("배경: 앱 \(Self.path(background.target.path)) 실행 중 \(Self.color(background.running)) · 종료 \(Self.color(background.stopped))")
        }
        if let battery = entry.battery {
            var line = "배터리: \(battery.target?.kind.title ?? "기기 미지정")"
            if battery.icon { line += " 아이콘" }
            if let palette = battery.background {
                line += " 배경 " + [palette.normal, palette.low, palette.critical].map(Self.color).joined(separator: "/")
            }
            parts.append(line)
        }
        if entry.showStatus == false { parts.append("상태 문구 숨김") }
        if entry.importIssue != nil { parts.append("동작 지정 필요") }
        switch entry.importDraft {
        case .media(let action)?: parts.append("미완성 동작: " + (action.map { text($0) } ?? "미디어 키 미지정"))
        case .multi(let steps)?:
            for (index, step) in steps.enumerated() {
                let label = step.command.map { text($0) }
                    ?? "미지정" + (step.suggestedChord.map { " (단축키 \($0.label))" } ?? "")
                parts.append("미완성 \(index + 1)단계: \(label)")
            }
        case nil: break
        }
        return parts
    }

    private mutating func text(_ action: KeyAction) -> String {
        switch action {
        case .ha(let binding): return home(binding.serverID, binding.directedLabel)
        case .preset(let preset):
            return "프리셋 \(Self.quoted(preset.item.title)) \(home(preset.serverID, preset.item.entityID))"
        case .discord(let binding):
            switch binding.action {
            case .mute: return "Discord 마이크 음소거 전환"
            case .deafen: return "Discord 헤드셋 음소거 전환"
            case .talk: return "Discord 누르는 동안 말하기"
            case .silence: return "Discord 누르는 동안 음소거"
            }
        case .obs(let output):
            switch output {
            case .launch: return "OBS 실행"
            case .buffer: return "OBS 리플레이 버퍼"
            case .record: return "OBS 녹화"
            }
        case .folder(let id): return "\(name(id)) 열기"
        case .previousPage: return "이전 페이지"
        case .nextPage: return "다음 페이지"
        case .multi(let id): return "\(lists[id] ?? "다중 동작") 실행"
        case .local(let action): return text(action)
        case .quota(let binding):
            return "사용량 갱신 " + (binding.target.quotaDisplay.map { text($0) } ?? "전체 계정")
        }
    }

    private func text(_ action: LocalAction) -> String {
        switch action {
        case .app(let path): return "앱 열기 \(Self.path(path))"
        case .openApp(let app): return "앱 열기 \(Self.path(app.path)) \(app.isWebApp ? "웹 앱" : app.bundleID)"
        case .quit(let app): return "앱 종료 \(Self.path(app.path)) \(app.isWebApp ? "웹 앱" : app.bundleID)"
        case .file(let path): return "파일 열기 \(Self.path(path))"
        case .folder(let path): return "Mac 폴더 열기 \(Self.path(path))"
        case .url(let address): return "웹 주소 열기 \(Self.quoted(address))"
        case .media(let media): return text(media)
        case .shortcut(let binding):
            switch binding.target {
            case .current: return "단축키 \(binding.chord.label) → 사용 중인 앱"
            case .application(let bundleID, let path):
                return "단축키 \(binding.chord.label) → \(Self.path(path)) \(bundleID)"
            }
        }
    }

    private func text(_ media: MediaAction) -> String {
        switch media {
        case .playPause: "미디어 재생·일시 정지"
        case .previous: "미디어 이전 곡"
        case .next: "미디어 다음 곡"
        case .volumeUp: "음량 높이기"
        case .volumeDown: "음량 낮추기"
        case .mute: "소리 끄기"
        }
    }

    private mutating func text(_ command: MultiCommand) -> String {
        switch command {
        case .delay(let tenths): return "\(tenths / 10).\(tenths % 10)초 대기"
        case .ha(let server, let entity, let power):
            let verb = switch power {
            case .on: "켜기"
            case .off: "끄기"
            case .toggle: "전환"
            case .run: "실행"
            }
            return "\(home(server, entity)) \(verb)"
        case .discord(let voice):
            switch voice {
            case .mute: return "Discord 마이크 끄기"
            case .unmute: return "Discord 마이크 켜기"
            case .deafen: return "Discord 헤드셋 끄기"
            case .undeafen: return "Discord 헤드셋 켜기"
            }
        case .obs(let output):
            switch output {
            case .startRecord: return "OBS 녹화 시작"
            case .splitRecord: return "OBS 녹화 파일 나누기"
            case .stopRecord: return "OBS 녹화 중지"
            case .startBuffer: return "OBS 리플레이 버퍼 시작"
            case .saveBuffer: return "OBS 리플레이 저장"
            case .stopBuffer: return "OBS 리플레이 버퍼 중지"
            }
        case .folder(let id), .page(let id): return "\(name(id)) 열기"
        case .local(let action, let wait): return text(action) + (wait ? " · 앱이 앞에 올 때까지 대기" : "")
        case .shortcut(let chord, _): return "단축키 \(chord.label) → 앞 단계에서 연 앱"
        }
    }

    private func text(_ kind: DisplayKind) -> String {
        switch kind {
        case .sensor: "센서"
        case .temperature: "온도"
        case .humidity: "습도"
        case .filterHours: "필터 사용 시간"
        case .filterAlert: "필터 교체 알림"
        }
    }

    private func text(_ service: ServiceDisplay) -> String {
        switch service {
        case .fixed: "고정"
        case .microphone: "Discord 마이크"
        case .deafen: "Discord 헤드셋"
        case .recording: "OBS 녹화"
        case .replay: "OBS 리플레이"
        case .claudeMax: "Claude Max 사용량"
        case .claudePro: "Claude Pro 사용량"
        case .codex: "Codex 사용량"
        }
    }
}
