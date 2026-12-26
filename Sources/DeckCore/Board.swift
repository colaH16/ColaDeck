import Foundation

public enum KeyKind: String, CaseIterable, Codable, Equatable, Sendable {
    case regular, folder, next, previous, back
}

public enum BoardError: Error, Equatable, Sendable {
    case unknownPage
    case invalidIndex
    case protectedBackKey
    /// Keys or multi-actions still open the folder; see `Board.references(to:)` and `Board.multis(opening:)`.
    case folderInUse
    case unknownMulti
    /// Keys still run the multi-action; see `Board.multiReferences(to:)`.
    case multiInUse
    case panelLimitExceeded
    case depthLimitExceeded
    case invalidStructure
}

public struct Entry: Codable, Equatable, Sendable {
    public var tile: Tile
    public var kind: KeyKind
    /// User-controlled for regular keys; derived by `Board` for all other kinds.
    public var visible: Bool
    /// The folder opened by a `.folder` key. `Board.set` reads nil as "keep the current folder,
    /// or create one", and ignores this field for other kinds.
    public var child: UUID?
    /// Tap action, or an exclusive temporary Discord hold. Regular keys only.
    public var action: KeyAction?
    /// Long-press action. Regular keys only.
    public var longAction: KeyAction?
    /// Disables the long press built into some actions, such as stopping a recording.
    public var suppressDefaultLong = false
    /// Whether holding too long cancels the long press; nil inherits `Board.timing`.
    /// Regular keys only, and without effect while `Board.usesCommonTiming` is false.
    public var cancelOverride: Bool?
    /// A live value to show. Every kind fits every key, whatever the key does and wherever it is.
    public var display: KeyDisplay? = nil
    /// The Discord or OBS state, or account usage, to show; nil follows the action. Never set together with `display`.
    public var serviceDisplay: ServiceDisplay? = nil
    /// Whether that state may appear while locked. True only for a visible key with a chosen state;
    /// a state that merely follows the action gets no permission from this.
    public var serviceLocked: Bool? = nil
    /// Whether to caption the key with its ordinary status; nil means yes.
    /// A second caption in `tile` always takes its place.
    public var showStatus: Bool? = nil

    public init(tile: Tile, kind: KeyKind = .regular, visible: Bool = false) {
        self.tile = tile
        self.kind = kind
        self.visible = visible
    }
}

/// A key gesture that opens a folder or runs a multi-action.
public struct FolderReference: Hashable, Sendable {
    /// The page or folder that holds the key.
    public let page: UUID
    public let index: Int
    public let isLong: Bool
}

/// Root pages and shared folders of 15 keys each. Any number of keys may open the same folder,
/// but links never form a cycle. A folder without links is kept until it is deleted.
/// Call `validated()` after decoding, before any other use.
public struct Board: Codable, Equatable, Sendable {
    private struct Panel: Codable, Equatable, Sendable {
        let id: UUID
        var slots: [Entry?]
        /// Set for every folder, and never for a page.
        var name: String?
        /// The climate whose presets this folder may hold.
        var source: HABinding?

        init(id: UUID, slots: [Entry?] = Board.blankSlots, name: String? = nil, source: HABinding? = nil) {
            self.id = id
            self.slots = slots
            self.name = name
            self.source = source
        }

        static func folder(id: UUID = UUID(), named name: String, source: HABinding? = nil) -> Panel {
            var panel = Panel(id: id, name: name, source: source)
            let tile = Tile(title: "뒤로", symbol: "chevron.left", colorIndex: 0)
            panel.slots[0] = Entry(tile: tile, kind: .back, visible: true)
            return panel
        }

        var links: [UUID] { slots.flatMap { $0?.links ?? [] } }

        /// Relies on the derived visibility of folder keys. Navigation alone does not count.
        var hasVisibleKey: Bool {
            slots.contains { $0?.visible == true && ($0?.kind == .regular || $0?.kind == .folder) }
        }
    }

    private static let slotCount = 15
    /// Limits pages and ordinary folders when an edit adds a panel, and all panels of files from
    /// before v5. Climate preset folders count only toward `maxStoredPanels`.
    private static let maxPanels = 64
    /// The absolute limit. Converting an old board can add a preset folder for each key.
    private static let maxStoredPanels = maxPanels * (1 + slotCount)
    private static let legacyMaxDepth = 8 // A root page has depth 1.
    /// One more than before v5, because converted climate presets open as a folder.
    private static let maxDepth = legacyMaxDepth + 1
    private static let maxNameLength = 64
    private static let blankSlots = [Entry?](repeating: nil, count: slotCount)
    private static let firstPageID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Root pages in navigation order.
    public private(set) var pages: [UUID]
    public private(set) var normalStart: UUID
    public private(set) var lockedStart: UUID
    /// False for boards converted from v2 through v4, which keep their old timing until the user switches.
    public var usesCommonTiming = true
    /// While `usesCommonTiming` is false, this is only what the switch would start with.
    /// Checked by `validated()`.
    public var timing: LongPressSettings {
        get { storedTiming ?? (usesCommonTiming ? .omittedDefaults : LongPressSettings()) }
        set { storedTiming = newValue }
    }
    /// Nil only right after decoding a file without it. `validated()` fills it in, so later saves
    /// and the switch to common timing keep the values, and boards with the same settings are equal.
    private var storedTiming: LongPressSettings? = LongPressSettings()
    /// Stored in depth-first order from the pages, followed by folders that no page leads to.
    private var panels: [Panel]
    /// The shared multi-actions in the order they were added, including those that no key runs.
    public private(set) var multis: [MultiAction] {
        get { storedMultis ?? [] }
        set { storedMultis = newValue.isEmpty ? nil : newValue }
    }
    /// Nil instead of empty, so boards without multi-actions are stored as they were before these existed.
    private var storedMultis: [MultiAction]?

    private enum CodingKeys: String, CodingKey {
        case pages, normalStart, lockedStart, usesCommonTiming
        case storedTiming = "timing"
        case panels
        case storedMultis = "multis"
    }

    /// Creates a single root page of hidden regular keys, ignoring tiles past the last slot.
    /// Invalid tiles are kept rather than lost, and are reported by `validated()`.
    public init(first: [Tile?]) {
        var slots = Self.blankSlots
        for (index, tile) in first.prefix(Self.slotCount).enumerated() {
            slots[index] = tile.map { Entry(tile: (try? $0.validated()) ?? $0) }
        }
        pages = [Self.firstPageID]
        normalStart = Self.firstPageID
        lockedStart = Self.firstPageID
        panels = [Panel(id: Self.firstPageID, slots: slots)]
    }

    // MARK: - Queries

    /// Every folder, including those that no key opens.
    public var folderIDs: [UUID] {
        panels.map(\.id).filter { !pages.contains($0) }
    }

    public func contains(_ id: UUID) -> Bool {
        panel(id) != nil
    }

    /// Returns nil for pages and unknown IDs.
    public func folderName(_ id: UUID) -> String? {
        panel(id)?.name
    }

    /// The climate a preset folder belongs to, without presets or permissions.
    public func climateSource(_ id: UUID) -> HABinding? {
        panel(id)?.source
    }

    /// The keys that open this folder directly. Multi-actions that end in it are in `multis(opening:)`.
    public func references(to id: UUID) -> [FolderReference] {
        references { $0.link(longPress: $1) == id }
    }

    /// The first panel that opens this folder. Shared folders can have others.
    /// Keys that open it directly come before multi-actions.
    public func parent(of id: UUID) -> UUID? {
        if let panel = panels.first(where: { $0.links.contains(id) }) { return panel.id }
        let lists = Set(multis(opening: id).map(\.id))
        return panels.first { panel in
            panel.slots.contains { entry in entry?.multis.contains(where: lists.contains) == true }
        }?.id
    }

    public func multi(_ id: UUID) -> MultiAction? {
        multis.first { $0.id == id }
    }

    /// The keys that run this multi-action.
    public func multiReferences(to id: UUID) -> [FolderReference] {
        references { $0.multi(longPress: $1) == id }
    }

    /// The multi-actions that end in this folder, whether or not a key runs them.
    public func multis(opening folder: UUID) -> [MultiAction] {
        multis.filter { $0.folder == folder }
    }

    /// The folder or page that a multi-action ends in, or nil if it has none or no key on `page` runs it.
    /// Kept apart from `destination`, since only a finished run may go there, and never while locked.
    public func multiDestination(from page: UUID, action id: UUID) -> UUID? {
        guard panel(page)?.slots.contains(where: { $0?.multis.contains(id) == true }) == true else { return nil }
        return multi(id)?.destination
    }

    /// Always returns 15 slots; unknown panels, and panels no locked route leads to, are blank.
    public func slots(_ id: UUID, locked: Bool = false) -> [Entry?] {
        guard let panel = panel(id), panel.slots.count == Self.slotCount else { return Self.blankSlots }
        guard locked else { return panel.slots }
        guard isOpenWhileLocked(id) else { return Self.blankSlots }
        return panel.slots.map { entry in entry?.visible == true ? entry : nil }
    }

    /// Where a key leads. `path` holds the panels the user came through, from the root page to
    /// the one before `id`. If it is empty, Back and page keys use the first route to `id`.
    /// While locked, a path that contains a step not allowed while locked leads nowhere.
    public func destination(
        from id: UUID, index: Int, locked: Bool, longPress: Bool = false, path: [UUID] = []
    ) -> UUID? {
        guard !locked || path.isEmpty || isRouteOpenWhileLocked(path + [id]) else { return nil }
        let slots = slots(id, locked: locked)
        guard slots.indices.contains(index), let entry = slots[index] else { return nil }
        if let target = entry.link(longPress: longPress) {
            return canEnter(from: id, index: index, longPress: longPress, locked: locked) ? target : nil
        }
        if entry.kind == .regular {
            switch longPress ? entry.longAction : entry.action {
            case .nextPage?: return page(from: path.first ?? id, offset: 1, locked: locked)
            case .previousPage?: return page(from: path.first ?? id, offset: -1, locked: locked)
            default: return nil
            }
        }
        guard !longPress else { return nil }
        switch entry.kind {
        case .regular, .folder: return nil
        case .back: return path.isEmpty ? parent(of: id, locked: locked) : path.last.flatMap { panel($0)?.id }
        case .next: return page(from: path.first ?? id, offset: 1, locked: locked)
        case .previous: return page(from: path.first ?? id, offset: -1, locked: locked)
        }
    }

    /// Whether this key opens a folder right now. Always false for keys that do not open one.
    /// While locked, a preset folder opens only from a key that may control its climate.
    public func canEnter(from id: UUID, index: Int, longPress: Bool, locked: Bool) -> Bool {
        let slots = slots(id, locked: locked)
        guard slots.indices.contains(index), let entry = slots[index],
              let target = entry.link(longPress: longPress).flatMap(panel) else { return false }
        return !locked || Self.opensWhileLocked(entry, target, longPress: longPress)
    }

    /// The accounts whose usage is shown by keys on any page or in a folder reachable from one.
    /// Keys that only refresh usage do not count, and `.all` is never included.
    /// While locked, only visible keys with a chosen state and its lock permission count, and only
    /// on pages that visible keys lead to from `lockedStart`.
    public func quotaAccounts(locked: Bool) -> Set<QuotaTarget> {
        let known = Dictionary(panels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var accounts: Set<QuotaTarget> = []
        /// The page steps offered by each visited panel and the folders it opens. They are relative
        /// to the root page the user came from, so a shared folder needs only one visit.
        var steps: [UUID: Set<Int>] = [:]

        func visit(_ id: UUID) -> Set<Int> {
            if let finished = steps[id] { return finished }
            steps[id] = [] // Ends cycles in unchecked boards.
            var found: Set<Int> = []
            for case let entry? in known[id]?.slots ?? [] {
                let isShown = !locked || (entry.visible && entry.serviceDisplay != nil && entry.serviceLocked == true)
                if isShown, let account = entry.effectiveService?.quotaTarget { accounts.insert(account) }
                for longPress in [false, true] {
                    if !locked || entry.visible, let step = entry.pageStep(longPress: longPress) { found.insert(step) }
                    // Multi-actions never run while locked.
                    if !locked, let folder = entry.multi(longPress: longPress).flatMap(multi)?.folder {
                        found.formUnion(visit(folder))
                    }
                    // The rule of `canEnter`, without searching a route to `id` again: the walk is one.
                    guard let target = entry.link(longPress: longPress).flatMap({ known[$0] }),
                          !locked || Self.opensWhileLocked(entry, target, longPress: longPress)
                    else { continue }
                    found.formUnion(visit(target.id))
                }
            }
            steps[id] = found
            return found
        }

        guard locked else {
            for page in pages { _ = visit(page) }
            return accounts
        }
        var reached: Set<Int> = []
        var queue = pages.indices.filter { pages[$0] == lockedStart }
        while let index = queue.popLast() {
            guard reached.insert(index).inserted else { continue }
            queue += visit(pages[index]).map { (index + $0 + pages.count) % pages.count }
        }
        return accounts
    }

    // MARK: - Edits

    public mutating func addPage() throws -> UUID {
        let id = UUID()
        var draft = self
        draft.pages.append(id)
        try draft.add([Panel(id: id)])
        self = try draft.validated()
        return id
    }

    /// Start pages must be root pages.
    public mutating func setStart(_ page: UUID, locked: Bool) throws {
        guard pages.contains(page) else { throw BoardError.unknownPage }
        var draft = self
        if locked {
            draft.lockedStart = page
        } else {
            draft.normalStart = page
        }
        self = try draft.validated()
    }

    /// Replaces a slot. A folder that loses its last key is kept, and can be linked again.
    /// Presets embedded in a climate binding are rejected; only importing an old file converts them.
    /// A back key's tile may be edited, but its kind may not change.
    public mutating func set(_ entry: Entry?, at index: Int, on page: UUID) throws {
        let position = try position(of: page, containing: [index])
        let old = panels[position].slots[index]
        guard (old?.kind == .back) == (entry?.kind == .back) else {
            throw BoardError.protectedBackKey
        }

        var draft = self
        var new = entry
        if let entry {
            if entry.kind != .folder {
                new?.child = nil
            } else if entry.child == nil {
                if let child = old?.child {
                    new?.child = child
                } else {
                    // A folder is managed by its name, so it has one even if its key shows none.
                    let folder = Panel.folder(named: try entry.tile.validated().firstCaption ?? "폴더")
                    try draft.add([folder])
                    new?.child = folder.id
                }
            }
        }
        draft.panels[position].slots[index] = new
        self = try draft.validated()
    }

    /// Moves a key within its page, requiring an empty destination.
    public mutating func move(from source: Int, to destination: Int, on page: UUID) throws {
        let position = try position(of: page, containing: [source, destination])
        guard panels[position].slots[source] != nil else { throw DeckError.emptySource(source) }
        guard panels[position].slots[destination] == nil else { throw DeckError.occupiedDestination(destination) }
        try swapSlots(source, destination, on: page)
    }

    /// Exchanges two slots of a page, either of which may be empty.
    public mutating func swapSlots(_ first: Int, _ second: Int, on page: UUID) throws {
        let position = try position(of: page, containing: [first, second])
        var draft = self
        draft.panels[position].slots.swapAt(first, second)
        self = try draft.validated()
    }

    // MARK: - Folder edits

    /// Creates a folder that no key opens yet. With `climate`, it can hold that climate's presets.
    public mutating func createFolder(name: String, climate: HABinding? = nil) throws -> UUID {
        let folder = Panel.folder(named: name, source: try climate.map(Self.source))
        var draft = self
        try draft.add([folder])
        self = try draft.validated()
        return folder.id
    }

    /// Names need not be unique. Keys that open the folder keep their own titles.
    public mutating func renameFolder(_ id: UUID, name: String) throws {
        let position = try folderPosition(of: id)
        var draft = self
        draft.panels[position].name = name
        self = try draft.validated()
    }

    /// Deletes a folder and its keys, but not the folders they open.
    /// Throws `folderInUse` while any key or multi-action, even an unused one, still opens it.
    public mutating func deleteFolder(_ id: UUID) throws {
        let position = try folderPosition(of: id)
        guard references(to: id).isEmpty, multis(opening: id).isEmpty else { throw BoardError.folderInUse }
        var draft = self
        draft.panels.remove(at: position)
        self = try draft.validated()
    }

    /// Copies a folder and every folder reachable from it. Nothing opens the copy yet, and
    /// folders shared within the original are shared within the copy. Multi-actions belong to the
    /// whole board: copied keys run the same ones, which still end in the original folders.
    public mutating func duplicateFolder(_ id: UUID, name: String) throws -> UUID {
        _ = try folderPosition(of: id)
        let copyID = UUID()
        var copies = [id: copyID]
        var queue = [id]
        while let next = queue.popLast() {
            for target in panel(next)?.links ?? [] where copies[target] == nil {
                copies[target] = UUID()
                queue.append(target)
            }
        }
        func relinked(_ action: KeyAction?) -> KeyAction? {
            if case .folder(let target)? = action, let copy = copies[target] { return .folder(copy) }
            return action
        }
        var added: [Panel] = []
        for panel in panels {
            guard let copy = copies[panel.id] else { continue }
            let slots = panel.slots.map { entry -> Entry? in
                guard var entry else { return nil }
                entry.child = entry.child.flatMap { copies[$0] }
                entry.action = relinked(entry.action)
                entry.longAction = relinked(entry.longAction)
                return entry
            }
            added.append(Panel(id: copy, slots: slots, name: panel.id == id ? name : panel.name, source: panel.source))
        }
        var draft = self
        try draft.add(added)
        self = try draft.validated()
        return copyID
    }

    // MARK: - Bulk import

    /// A page, or a folder if it has a name. The ID must be new to the board; keys may link to it.
    typealias NewPanel = (id: UUID, name: String?, keys: [(index: Int, entry: Entry)])

    /// Appends filled pages and folders for `ElgatoImport`, all or nothing. Validates the whole board
    /// only once, where separate edits would do so for every key. Slots cannot be filled twice, and
    /// a back entry can only replace the back key that each folder starts with.
    mutating func append(_ added: [NewPanel]) throws {
        var draft = self
        draft.pages += added.filter { $0.name == nil }.map { $0.id }
        try draft.add(added.map { new -> Panel in
            var panel = new.name.map { Panel.folder(id: new.id, named: $0) } ?? Panel(id: new.id)
            var filled: Set<Int> = []
            for (index, entry) in new.keys {
                guard panel.slots.indices.contains(index) else { throw BoardError.invalidIndex }
                guard filled.insert(index).inserted else { throw DeckError.occupiedDestination(index) }
                guard (panel.slots[index]?.kind == .back) == (entry.kind == .back) else {
                    throw BoardError.protectedBackKey
                }
                panel.slots[index] = entry
            }
            return panel
        })
        self = try draft.validated()
    }

    // MARK: - Multi-action edits

    /// Adds a multi-action, or replaces the one with the same ID for every key that runs it.
    public mutating func saveMulti(_ list: MultiAction) throws {
        var draft = self
        if let index = multis.firstIndex(where: { $0.id == list.id }) {
            draft.multis[index] = list
        } else {
            draft.multis.append(list)
        }
        self = try draft.validated()
    }

    /// Throws `multiInUse` while any key still runs it.
    public mutating func deleteMulti(_ id: UUID) throws {
        guard multi(id) != nil else { throw BoardError.unknownMulti }
        guard multiReferences(to: id).isEmpty else { throw BoardError.multiInUse }
        var draft = self
        draft.multis.removeAll { $0.id == id }
        self = try draft.validated()
    }

    // MARK: - Validation

    /// Checks the whole board and returns it in canonical order with derived visibility.
    public func validated() throws -> Board {
        var location: String?
        return try validated(location: &location)
    }

    /// If this throws, `location` is the panel or slot being checked, by position only.
    func validated(location: inout String?) throws -> Board {
        location = nil
        guard timing.isValid else { throw BoardError.invalidStructure }
        guard panels.count <= Self.maxStoredPanels else { throw BoardError.panelLimitExceeded }
        let roots = Set(pages)
        guard roots.count == pages.count, roots.contains(normalStart), roots.contains(lockedStart) else {
            throw BoardError.invalidStructure
        }
        var positions: [UUID: Int] = [:]
        for (index, panel) in panels.enumerated() {
            guard positions.updateValue(index, forKey: panel.id) == nil else {
                location = "panels[\(index)]"
                throw BoardError.invalidStructure
            }
        }
        var lists = multis
        var knownLists: [UUID: MultiAction] = [:]
        for (index, list) in lists.enumerated() {
            location = "multis[\(index)]"
            lists[index].name = try Self.validName(list.name)
            guard list.isValid, knownLists.updateValue(list, forKey: list.id) == nil else {
                throw BoardError.invalidStructure
            }
            if let target = list.destination {
                guard positions[target] != nil, roots.contains(target) == (list.folder == nil) else {
                    throw BoardError.invalidStructure
                }
            }
        }
        /// The number of levels at and below each finished panel. Visiting a shared folder only
        /// once keeps the walk linear, however many routes lead to it.
        var heights: [UUID: Int] = [:]
        var visibleFolders: Set<UUID> = []
        var active: Set<UUID> = []
        var ordered: [Panel] = []

        func visit(_ id: UUID) throws -> Panel {
            guard let source = positions[id], active.insert(id).inserted else { throw BoardError.invalidStructure }
            defer { active.remove(id) }
            // Bounds the recursion. Routes through finished folders are checked by height below.
            guard active.count <= Self.maxDepth else { throw BoardError.depthLimitExceeded }

            var panel = panels[source]
            let isPage = roots.contains(id)
            location = "panels[\(source)]"
            guard panel.slots.count == Self.slotCount,
                  panel.slots.filter({ $0?.kind == .back }).count == (isPage ? 0 : 1),
                  (panel.name == nil) == isPage, !isPage || panel.source == nil
            else { throw BoardError.invalidStructure }
            panel.name = try panel.name.map(Self.validName)
            if let climate = panel.source {
                guard try Self.source(climate) == climate else { throw BoardError.invalidStructure }
            }

            let position = ordered.count
            ordered.append(panel)
            var height = 1
            for index in panel.slots.indices {
                guard var entry = panel.slots[index] else { continue }
                let place = "panels[\(source)].slots[\(index)]"
                location = place
                entry.tile = try entry.tile.validated()
                try Self.validateActions(of: &entry, in: panel.source)
                guard entry.display?.isValid ?? true else { throw BoardError.invalidStructure }
                if entry.kind != .regular { entry.visible = entry.kind != .folder }
                guard entry.hasValidService else { throw BoardError.invalidStructure }
                // The folder at the end of a multi-action counts like a direct link.
                let ends = try entry.multis.compactMap { id -> UUID? in
                    guard let list = knownLists[id] else { throw BoardError.invalidStructure }
                    return list.folder
                }
                for target in entry.links + ends {
                    location = place
                    guard !roots.contains(target), let targetPosition = positions[target] else {
                        throw BoardError.invalidStructure
                    }
                    let isVisible: Bool
                    if let known = heights[target] {
                        height = max(height, known + 1)
                        isVisible = visibleFolders.contains(target)
                    } else {
                        isVisible = try visit(target).hasVisibleKey
                        height = max(height, (heights[target] ?? 0) + 1)
                    }
                    // A folder key can never open a preset folder while locked.
                    if entry.kind == .folder {
                        entry.visible = isVisible && panels[targetPosition].source == nil
                    }
                }
                // An edit inside the folder can hide its key. That must not fail, but ends the permission.
                if entry.serviceLocked == true, !entry.visible { entry.serviceLocked = false }
                panel.slots[index] = entry
            }
            // Every folder is at least one level below a page.
            guard height <= (isPage ? Self.maxDepth : Self.maxDepth - 1) else {
                location = "panels[\(source)]"
                throw BoardError.depthLimitExceeded
            }
            heights[id] = height
            if panel.hasVisibleKey { visibleFolders.insert(id) }
            ordered[position] = panel
            return panel
        }

        for page in pages {
            location = nil
            _ = try visit(page)
        }
        for panel in panels where heights[panel.id] == nil {
            _ = try visit(panel.id)
        }
        location = nil

        var result = self
        result.timing = timing
        result.multis = lists
        result.panels = ordered
        return result
    }

    /// Checks which action may be where, and that no permission exceeds the key's visibility.
    private static func validateActions(of entry: inout Entry, in source: HABinding?) throws {
        guard entry.kind == .regular else {
            guard entry.action == nil, entry.longAction == nil, !entry.suppressDefaultLong,
                  entry.cancelOverride == nil,
                  (entry.child != nil) == (entry.kind == .folder) else { throw BoardError.invalidStructure }
            return
        }
        guard entry.child == nil else { throw BoardError.invalidStructure }

        for action in [entry.action, entry.longAction] {
            switch action {
            case .ha(let binding)?:
                try binding.validate(visible: entry.visible)
                // Presets have been keys of their own since v5.
                guard binding == binding.bare else { throw BoardError.invalidStructure }
            case .discord(let binding)?:
                guard !binding.muteWhileLocked || binding.permits(locked: true, visible: entry.visible),
                      !binding.action.temporary || entry.longAction == nil
                else { throw BoardError.invalidStructure }
            case .local(let action)?:
                // Syntax only: a target that is missing right now must not block the whole board.
                guard action.isValid else { throw BoardError.invalidStructure }
            case .quota(let binding)?:
                guard !binding.allowLocked || entry.visible else { throw BoardError.invalidStructure }
            default:
                break
            }
        }

        if case .preset? = entry.longAction { throw BoardError.invalidStructure }
        if case .preset(var preset)? = entry.action {
            preset.item.title = preset.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            // The preset keeps a name of its own on a key without a title. `validate` requires one.
            guard var climate = source,
                  preset.serverID == climate.serverID, preset.climateID == climate.entityID,
                  entry.tile.title.isEmpty || preset.item.title == entry.tile.title,
                  preset.item.visible == entry.visible
            else { throw BoardError.invalidStructure }
            climate.presets[0] = preset.item
            try climate.validate(visible: true)
            entry.action = .preset(preset)
        }
    }

    /// The rule for names of folders and multi-actions.
    static func validName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maxNameLength).contains(trimmed.count), trimmed.utf8.count <= Tile.maxTitleBytes else {
            throw DeckError.invalidTitle
        }
        return trimmed
    }

    // MARK: - Importing boards from before v5

    /// Checks a board by the rules used before v5, where each folder belonged to one key, then
    /// names those folders and moves the presets of every climate key into a folder of their own.
    mutating func importLegacyFolders(location: inout String?) throws {
        var draft = try legacyValidated(location: &location)
        var names: [UUID: String] = [:]
        var folders: [Panel] = []
        for position in draft.panels.indices {
            for index in draft.panels[position].slots.indices {
                guard var entry = draft.panels[position].slots[index] else { continue }
                if let child = entry.child {
                    names[child] = entry.tile.title
                } else if let binding = entry.ha, binding.isClimate {
                    let folder = try Self.presetFolder(named: entry.tile.title, for: binding)
                    folders.append(folder)
                    entry.ha = binding.bare
                    entry.longAction = .folder(folder.id)
                    draft.panels[position].slots[index] = entry
                }
            }
        }
        for position in draft.panels.indices {
            draft.panels[position].name = names[draft.panels[position].id]
        }
        draft.panels += folders
        self = try draft.validated(location: &location)
    }

    private func legacyValidated(location: inout String?) throws -> Board {
        location = nil
        guard panels.count <= Self.maxPanels else { throw BoardError.panelLimitExceeded }
        guard pages.contains(normalStart), pages.contains(lockedStart) else {
            throw BoardError.invalidStructure
        }
        var remaining: [UUID: Panel] = [:]
        var positions: [UUID: Int] = [:]
        for (index, panel) in panels.enumerated() {
            guard panel.name == nil, panel.source == nil,
                  remaining.updateValue(panel, forKey: panel.id) == nil else {
                location = "panels[\(index)]"
                throw BoardError.invalidStructure
            }
            positions[panel.id] = index
        }
        var ordered: [Panel] = []

        func visit(_ id: UUID, depth: Int) throws {
            guard depth <= Self.legacyMaxDepth else { throw BoardError.depthLimitExceeded }
            // Each panel can be claimed once, which rejects missing, shared and cyclic links.
            guard var panel = remaining.removeValue(forKey: id),
                  panel.slots.count == Self.slotCount,
                  panel.slots.filter({ $0?.kind == .back }).count == (depth == 1 ? 0 : 1)
            else { throw BoardError.invalidStructure }

            let source = positions[id] ?? 0
            let position = ordered.count
            ordered.append(panel)
            for index in panel.slots.indices {
                guard var entry = panel.slots[index] else { continue }
                location = "panels[\(source)].slots[\(index)]"
                entry.tile = try entry.tile.legacyValidated()
                guard entry.action == nil || entry.kind == .regular,
                      entry.longAction == nil, !entry.suppressDefaultLong, entry.cancelOverride == nil,
                      entry.display == nil, entry.serviceDisplay == nil, entry.serviceLocked == nil,
                      entry.showStatus == nil, entry.tile.subtitle == nil,
                      (entry.child != nil) == (entry.kind == .folder)
                else { throw BoardError.invalidStructure }
                switch entry.action {
                case nil, .obs?:
                    break
                case .ha(let binding)?:
                    try binding.validate(visible: entry.visible)
                case .discord(let binding)?:
                    guard !binding.muteWhileLocked || binding.permits(locked: true, visible: entry.visible) else {
                        throw BoardError.invalidStructure
                    }
                default:
                    throw BoardError.invalidStructure
                }
                panel.slots[index] = entry
                if let child = entry.child { try visit(child, depth: depth + 1) }
            }
            ordered[position] = panel
        }

        for page in pages {
            location = nil
            try visit(page, depth: 1)
        }
        location = nil
        guard remaining.isEmpty else { throw BoardError.invalidStructure }

        var result = self
        result.panels = ordered
        return result
    }

    /// Turns the presets of a valid climate binding into keys at the same positions.
    private static func presetFolder(named name: String, for binding: HABinding) throws -> Panel {
        var panel = Panel.folder(named: name, source: try source(binding))
        for (slot, cell) in binding.presetCells.enumerated() {
            guard var item = binding.presets[slot] else { continue }
            item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let symbol = item.entityID.hasPrefix("scene.") ? "sparkles" : "play.fill"
            var entry = Entry(tile: Tile(title: item.title, symbol: symbol, colorIndex: 2), visible: item.visible)
            entry.action = .preset(ClimatePreset(serverID: binding.serverID, climateID: binding.entityID, item: item))
            panel.slots[cell] = entry
        }
        return panel
    }

    // MARK: - Helpers

    /// Reduces a climate binding to the identity stored with its preset folder.
    private static func source(_ binding: HABinding) throws -> HABinding {
        let source = HABinding(serverID: binding.serverID, entityID: binding.entityID)
        guard source.isClimate else { throw BoardError.invalidStructure }
        try source.validate(visible: true)
        return source
    }

    private func panel(_ id: UUID) -> Panel? {
        panels.first { $0.id == id }
    }

    /// Every gesture, given as whether it is the long press, that matches.
    private func references(where matches: (Entry, Bool) -> Bool) -> [FolderReference] {
        panels.flatMap { panel in
            panel.slots.enumerated().flatMap { index, entry in
                [false, true].filter { isLong in entry.map { matches($0, isLong) } ?? false }
                    .map { FolderReference(page: panel.id, index: index, isLong: $0) }
            }
        }
    }

    private mutating func add(_ added: [Panel]) throws {
        let all = panels + added
        guard all.count <= Self.maxStoredPanels,
              all.filter({ $0.source == nil }).count <= Self.maxPanels
        else { throw BoardError.panelLimitExceeded }
        panels = all
    }

    /// Whether this key opens `target` while locked, assuming the key itself can be reached.
    private static func opensWhileLocked(_ entry: Entry?, _ target: Panel, longPress: Bool) -> Bool {
        guard let entry, entry.visible, entry.link(longPress: longPress) == target.id,
              target.hasVisibleKey else { return false }
        guard let climate = target.source else { return true }
        guard entry.kind == .regular, let binding = entry.ha else { return false }
        return binding.controlLocked && binding.serverID == climate.serverID && binding.entityID == climate.entityID
    }

    private static func opensWhileLocked(_ panel: Panel, _ target: Panel) -> Bool {
        panel.slots.contains {
            opensWhileLocked($0, target, longPress: false) || opensWhileLocked($0, target, longPress: true)
        }
    }

    /// Whether any locked route leads from a root page to this panel.
    private func isOpenWhileLocked(_ id: UUID) -> Bool {
        var seen: Set = [id]
        var queue = [id]
        while let next = queue.popLast() {
            if pages.contains(next) { return true }
            guard let target = panel(next) else { continue }
            for panel in panels where !seen.contains(panel.id) && Self.opensWhileLocked(panel, target) {
                seen.insert(panel.id)
                queue.append(panel.id)
            }
        }
        return false
    }

    private func isRouteOpenWhileLocked(_ route: [UUID]) -> Bool {
        guard let root = route.first, pages.contains(root) else { return false }
        return zip(route, route.dropFirst()).allSatisfy { source, target in
            guard let source = panel(source), let target = panel(target) else { return false }
            return Self.opensWhileLocked(source, target)
        }
    }

    private func parent(of id: UUID, locked: Bool) -> UUID? {
        guard locked else { return parent(of: id) }
        guard let target = panel(id) else { return nil }
        return panels.first { Self.opensWhileLocked($0, target) && isOpenWhileLocked($0.id) }?.id
    }

    /// Steps through root pages with wraparound, starting at a root that leads to `id`.
    private func page(from id: UUID, offset: Int, locked: Bool) -> UUID? {
        var root = id
        for _ in 1..<Self.maxDepth {
            guard let parent = parent(of: root, locked: locked) else { break }
            root = parent
        }
        guard let index = pages.firstIndex(of: root) else { return nil }
        return pages[(index + offset + pages.count) % pages.count]
    }

    private func position(of page: UUID, containing indices: [Int]) throws -> Int {
        guard let position = panels.firstIndex(where: { $0.id == page }) else {
            throw BoardError.unknownPage
        }
        guard indices.allSatisfy(panels[position].slots.indices.contains) else {
            throw BoardError.invalidIndex
        }
        return position
    }

    private func folderPosition(of id: UUID) throws -> Int {
        guard !pages.contains(id) else { throw BoardError.unknownPage }
        return try position(of: id, containing: [])
    }
}

private extension Entry {
    /// The folder this key opens with the given gesture.
    func link(longPress: Bool) -> UUID? {
        switch kind {
        case .folder:
            return longPress ? nil : child
        case .regular:
            if case .folder(let id)? = longPress ? longAction : action { return id }
            return nil
        case .next, .previous, .back:
            return nil
        }
    }

    var links: [UUID] {
        [false, true].compactMap { link(longPress: $0) }
    }

    /// The multi-action this key runs with the given gesture. Not a link: where it ends is up to the run.
    func multi(longPress: Bool) -> UUID? {
        guard kind == .regular, case .multi(let id)? = longPress ? longAction : action else { return nil }
        return id
    }

    var multis: [UUID] {
        [false, true].compactMap { multi(longPress: $0) }
    }

    /// The offset of the root page this key leads to with the given gesture, as in `Board.destination`.
    func pageStep(longPress: Bool) -> Int? {
        switch kind {
        case .next: return longPress ? nil : 1
        case .previous: return longPress ? nil : -1
        case .regular:
            switch longPress ? longAction : action {
            case .nextPage?: return 1
            case .previousPage?: return -1
            default: return nil
            }
        case .folder, .back: return nil
        }
    }
}

private extension HABinding {
    var isClimate: Bool { entityID.hasPrefix("climate.") }

    /// The binding without presets or preset positions.
    var bare: HABinding {
        HABinding(serverID: serverID, entityID: entityID, controlLocked: controlLocked)
    }
}
