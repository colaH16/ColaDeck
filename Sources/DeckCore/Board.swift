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
    /// Multi-actions, even unused ones, still end in the page; see `Board.multis(toPage:)`.
    case pageInUse
    /// The normal start and the active locked start cannot be deleted.
    case protectedStart
    /// Only a page that is switched on for the lock screen can be the locked start.
    case pageNotLocked
    /// A page without visible keys cannot be switched on for the lock screen.
    case noLockableKeys
    case duplicatePageName
    /// The name reads like the number shown for unnamed pages, such as "페이지 2".
    case reservedPageName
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
    public var action: KeyAction? {
        didSet {
            // Permission to tell the state of one device must not carry over to another.
            if let old = oldValue?.homeTarget, old != action?.homeTarget { homeStatusLocked = false }
        }
    }
    /// Long-press action. Regular keys only.
    public var longAction: KeyAction? {
        didSet {
            if let old = oldValue?.homeTarget, old != longAction?.homeTarget { longHomeStatusLocked = false }
        }
    }
    /// Whether the state of the Home Assistant device behind `action` may appear while locked. Separate from
    /// the permission to control it, from `KeyDisplay.showLocked` and from `serviceLocked`.
    /// `homeStatusAllowed(longPress:)` tells whether it is in effect.
    public var homeStatusLocked: Bool = false
    /// The same for the device behind `longAction`.
    public var longHomeStatusLocked: Bool = false
    /// Disables the long press built into some actions, such as stopping a recording.
    public var suppressDefaultLong = false
    /// Whether holding too long cancels the long press; nil inherits `Board.timing`.
    /// Regular keys only, and without effect while `Board.usesCommonTiming` is false.
    public var cancelOverride: Bool?
    /// A live value to show. Every kind fits every key, whatever the key does and wherever it is.
    public var display: KeyDisplay? = nil
    public var appBackground: AppBackground? = nil
    public var battery: BatteryRule? = nil
    /// The Discord or OBS state, or account usage, to show; nil follows the action. Never set together with `display`.
    public var serviceDisplay: ServiceDisplay? = nil
    /// Whether that state may appear while locked. True only for a visible key with a chosen state;
    /// a state that merely follows the action gets no permission from this.
    public var serviceLocked: Bool? = nil
    /// Whether to caption the key with its ordinary status; nil means yes.
    /// A second caption in `tile` always takes its place.
    public var showStatus: Bool? = nil
    /// Why an imported key does nothing yet. Regular keys only; `Board.set` clears it once the key has an action.
    public var importIssue: ImportIssue? = nil
    public var importDraft: ImportDraft? = nil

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
    struct Panel: Codable, Equatable, Sendable {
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
        func hasVisibleKey(in grid: DeckGrid) -> Bool {
            slots.prefix(grid.keyCount).contains { $0?.visible == true && ($0?.kind == .regular || $0?.kind == .folder) }
        }
    }

    /// Names and lock settings of the root pages, stored since v6. Every field is required, and every
    /// page has exactly one record.
    private struct PageSettings: Codable, Equatable, Sendable {
        struct Page: Codable, Equatable, Sendable {
            let id: UUID
            /// Empty for a page that is shown by its number.
            var name = ""
            /// Switched on for the lock screen, whether or not a locked route leads there.
            var locked = false
        }

        /// False means that nothing is shown while locked. `Board.lockedStart` is then only a leftover.
        var hasLockedStart: Bool
        /// In page order once validated.
        var pages: [Page]
    }

    /// Collects the panels that keys lead to, and the page steps offered by each of them. Steps are
    /// relative to the root page the user came from, so a shared folder needs only one visit.
    private struct Walk {
        let panels: [UUID: Panel]
        /// The folder at the end of each multi-action. Empty while locked, when none of them runs.
        let listFolders: [UUID: UUID]
        let locked: Bool
        let grid: DeckGrid
        /// Has a value for exactly the visited panels.
        private(set) var steps: [UUID: Set<Int>] = [:]

        init(_ board: Board, locked: Bool) {
            panels = Dictionary(board.panels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            listFolders = locked ? [:] : Dictionary(
                board.multis.compactMap { list in list.folder.map { (list.id, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
            grid = board.grid
            self.locked = locked
        }

        @discardableResult
        mutating func visit(_ id: UUID) -> Set<Int> {
            if let finished = steps[id] { return finished }
            steps[id] = [] // Ends cycles in unchecked boards.
            var found: Set<Int> = []
            for case let entry? in (panels[id]?.slots ?? []).prefix(grid.keyCount) where !locked || entry.visible {
                for longPress in [false, true] {
                    if let step = entry.pageStep(longPress: longPress) { found.insert(step) }
                    if let list = entry.multi(longPress: longPress), let folder = listFolders[list] {
                        found.formUnion(visit(folder))
                    }
                    guard let link = entry.link(longPress: longPress), let target = panels[link],
                          !locked || Board.opensWhileLocked(entry, target, longPress: longPress, grid: grid)
                    else { continue }
                    found.formUnion(visit(link))
                }
            }
            steps[id] = found
            return found
        }

        /// Visits every root page that `start` leads to, stepping through `order` with wraparound.
        mutating func roots(from start: UUID, in order: [UUID]) -> Set<UUID> {
            var reached: Set<Int> = []
            var queue = order.firstIndex(of: start).map { [$0] } ?? []
            while let index = queue.popLast() {
                guard reached.insert(index).inserted else { continue }
                queue += visit(order[index]).map { (index + $0 + order.count) % order.count }
            }
            return Set(reached.map { order[$0] })
        }
    }

    /// Everything that visible keys lead to from the active locked start.
    private struct LockedGraph: Sendable {
        var roots: Set<UUID> = []
        /// The roots and the folders below them.
        var panels: Set<UUID> = []
        /// The first reachable panel that opens each folder.
        var parents: [UUID: UUID] = [:]
    }

    /// Derived by `validated()`, so it plays no part in comparing boards.
    private struct LockedCache: Equatable, Sendable {
        var graph: LockedGraph?

        static func == (_: LockedCache, _: LockedCache) -> Bool { true }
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
    /// Precedes the number of an unnamed page.
    private static let pageWord = "페이지"
    private static let blankSlots = [Entry?](repeating: nil, count: slotCount)
    private static let firstPageID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// AC-070. Only D200 needs a marker. Unmarked boards, including v1–v6, are MK.2.
    private var storedGrid: DeckGrid?
    public var grid: DeckGrid { storedGrid ?? .mk2 }

    /// Adapt the runtime view while keeping all fifteen storage positions on every panel.
    /// An inaccessible Back key must be moved by the user on the source model first.
    public func forGrid(_ grid: DeckGrid) throws -> Board {
        var board = try validated()
        guard grid != board.grid else { return board }
        board.storedGrid = grid == .mk2 ? nil : grid
        return try board.validated()
    }

    /// Root pages in navigation order.
    public private(set) var pages: [UUID]
    public private(set) var normalStart: UUID
    /// Always a root page, but only in effect while `activeLockedStart` is not nil.
    public private(set) var lockedStart: UUID
    /// Nil only in files from before v6, until `migratePageSettings()`. `validated()` rejects that.
    private var pageSettings: PageSettings?
    /// Not stored. Edits replace it by ending in `validated()`.
    private var lockedCache = LockedCache()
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
        case pages, normalStart, lockedStart, pageSettings, usesCommonTiming
        case storedTiming = "timing"
        case panels
        case storedGrid = "grid"
        case storedMultis = "multis"
    }

    /// Creates a single root page of hidden regular keys, ignoring tiles past the last slot.
    /// The page is off for the lock screen, and there is no active locked start.
    /// Invalid tiles are kept rather than lost, and are reported by `validated()`.
    public init(first: [Tile?], grid: DeckGrid = .mk2) {
        storedGrid = grid == .mk2 ? nil : grid
        var slots = Self.blankSlots
        for (index, tile) in first.prefix(Self.slotCount).enumerated() {
            slots[index] = tile.map { Entry(tile: (try? $0.validated()) ?? $0) }
        }
        pages = [Self.firstPageID]
        normalStart = Self.firstPageID
        lockedStart = Self.firstPageID
        pageSettings = PageSettings(hasLockedStart: false, pages: [PageSettings.Page(id: Self.firstPageID)])
        panels = [Panel(id: Self.firstPageID, slots: slots)]
    }

    // MARK: - Pages

    var hasPageSettings: Bool { pageSettings != nil }

    /// The page shown first while locked, or nil if nothing is shown then.
    public var activeLockedStart: UUID? {
        pageSettings?.hasLockedStart == true ? lockedStart : nil
    }

    /// The pages switched on for the lock screen in page order, even those that no locked route leads to.
    /// While locked, page keys step through these only.
    public var lockedPages: [UUID] {
        pageSettings?.pages.filter(\.locked).map(\.id) ?? []
    }

    /// The pages that visible keys lead to from the active locked start, including itself.
    public var reachableLockedPages: Set<UUID> { lockedGraph.roots }

    /// The name given by the user. Nil for unnamed pages, folders and unknown IDs.
    public func pageName(_ id: UUID) -> String? {
        pageSettings?.pages.first { $0.id == id }.flatMap { $0.name.isEmpty ? nil : $0.name }
    }

    /// The name of a page, or its current number if it has none.
    public func pageLabel(_ id: UUID) -> String {
        if let name = pageName(id) { return name }
        if let index = pages.firstIndex(of: id) { return "\(Self.pageWord) \(index + 1)" }
        return folderName(id) ?? "찾을 수 없는 페이지"
    }

    /// How many keys of a page may show while locked, whether or not the page is switched on.
    /// Counts page keys, and folder keys by what is inside. Zero for anything but a root page.
    public func lockableKeyCount(_ id: UUID) -> Int {
        guard pages.contains(id) else { return 0 }
        return panel(id)?.slots.prefix(grid.keyCount).filter { $0?.visible == true }.count ?? 0
    }

    /// Whether a key on this page, or in a folder it leads to, moves to another page.
    /// While locked, only pages that are switched on count, but this one need not be reachable.
    public func hasPageExit(_ id: UUID, locked: Bool) -> Bool {
        let order = locked ? lockedPages : pages
        guard order.contains(id) else { return false }
        var walk = Walk(self, locked: locked)
        let steps = walk.visit(id)
        if order.count > 1, !steps.isEmpty { return true }
        guard !locked else { return false }
        let leaving = Set(multis.filter { $0.folder == nil && $0.destination != nil && $0.destination != id }.map(\.id))
        return panels.contains { panel in
            walk.steps[panel.id] != nil && panel.slots.prefix(grid.keyCount).contains { entry in
                entry?.multis.contains(where: leaving.contains) == true
            }
        }
    }

    /// The multi-actions that end in this page, whether or not a key runs them.
    public func multis(toPage page: UUID) -> [MultiAction] {
        multis.filter { list in list.steps.contains { $0.command == .page(page) } }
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
        if let panel = panels.first(where: {
            $0.slots.prefix(grid.keyCount).contains { $0?.links.contains(id) == true }
        }) { return panel.id }
        let lists = Set(multis(opening: id).map(\.id))
        return panels.first { panel in
            panel.slots.prefix(grid.keyCount).contains { entry in entry?.multis.contains(where: lists.contains) == true }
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
        guard panel(page)?.slots.prefix(grid.keyCount).contains(where: { $0?.multis.contains(id) == true }) == true else { return nil }
        return multi(id)?.destination
    }

    /// Runtime view. Retained storage never produces a physical key.
    public func activeSlots(_ id: UUID, locked: Bool = false) -> [Entry?] {
        let entries = slots(id, locked: locked)
        return grid == .mk2 ? entries : Array(entries.prefix(grid.keyCount))
    }

    /// Editor/storage view. Always 15 slots, with retained keys masked while locked.
    public func slots(_ id: UUID, locked: Bool = false) -> [Entry?] {
        guard let panel = panel(id), panel.slots.count == Self.slotCount else { return Self.blankSlots }
        guard locked else { return panel.slots }
        guard lockedGraph.panels.contains(id) else { return Self.blankSlots }
        return panel.slots.enumerated().map { index, entry in
            index < grid.keyCount && entry?.visible == true ? entry : nil
        }
    }

    /// Where a key leads. `path` holds the panels the user came through, from the root page to
    /// the one before `id`. If it is empty, Back and page keys use the first route to `id`.
    /// While locked, a path that contains a step not allowed while locked leads nowhere.
    public func destination(
        from id: UUID, index: Int, locked: Bool, longPress: Bool = false, path: [UUID] = []
    ) -> UUID? {
        guard !locked || path.isEmpty || isRouteOpenWhileLocked(path + [id]) else { return nil }
        let slots = activeSlots(id, locked: locked)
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
        let slots = activeSlots(id, locked: locked)
        guard slots.indices.contains(index), let entry = slots[index],
              let target = entry.link(longPress: longPress).flatMap(panel) else { return false }
        return !locked || Self.opensWhileLocked(entry, target, longPress: longPress, grid: grid)
    }

    /// The accounts whose usage is shown by keys on any page or in a folder reachable from one.
    /// Keys that only refresh usage do not count, and `.all` is never included.
    /// While locked, only visible keys with a chosen state and its lock permission count, and only
    /// where visible keys lead to from `activeLockedStart`.
    public func quotaAccounts(locked: Bool) -> Set<QuotaTarget> {
        let reached: Set<UUID>
        if locked {
            reached = lockedGraph.panels
        } else {
            var walk = Walk(self, locked: false)
            for page in pages { walk.visit(page) }
            reached = Set(walk.steps.keys)
        }
        var accounts: Set<QuotaTarget> = []
        for panel in panels where reached.contains(panel.id) {
            for case let entry? in panel.slots.prefix(grid.keyCount) {
                let isShown = !locked || (entry.visible && entry.serviceDisplay != nil && entry.serviceLocked == true)
                if isShown, let account = entry.effectiveService?.quotaTarget { accounts.insert(account) }
            }
        }
        return accounts
    }

    // MARK: - Edits

    /// Adds an unnamed page at the end, off for the lock screen.
    public mutating func addPage() throws -> UUID {
        let id = UUID()
        var draft = self
        draft.appendPages([id])
        try draft.add([Panel(id: id)])
        self = try draft.validated()
        return id
    }

    /// Start pages must be root pages, and the locked one must also be switched on for the lock screen.
    public mutating func setStart(_ page: UUID, locked: Bool) throws {
        guard !locked else { return try setLockedStart(page) }
        guard pages.contains(page) else { throw BoardError.unknownPage }
        var draft = self
        draft.normalStart = page
        self = try draft.validated()
    }

    /// Nil shows nothing while locked, but leaves the pages that are switched on as they are.
    public mutating func setLockedStart(_ id: UUID?) throws {
        var draft = self
        if let id {
            guard pages.contains(id) else { throw BoardError.unknownPage }
            guard lockedPages.contains(id) else { throw BoardError.pageNotLocked }
            draft.lockedStart = id
        }
        draft.pageSettings?.hasLockedStart = id != nil
        self = try draft.validated()
    }

    /// Switches a page on or off for the lock screen. Without an active locked start, a page that is
    /// switched on becomes it. Switching off the active one leaves none; no other page takes its place.
    public mutating func setPageLocked(_ id: UUID, enabled: Bool) throws {
        guard pages.contains(id) else { throw BoardError.unknownPage }
        guard !enabled || lockableKeyCount(id) > 0 else { throw BoardError.noLockableKeys }
        var draft = self
        draft.updatePage(id) { $0.locked = enabled }
        if enabled, activeLockedStart == nil {
            draft.lockedStart = id
            draft.pageSettings?.hasLockedStart = true
        } else if !enabled, activeLockedStart == id {
            draft.pageSettings?.hasLockedStart = false
        }
        self = try draft.validated()
    }

    /// Brings back the lock settings of `earlier` that validation dropped between the edits of a single
    /// save, for pages that have visible keys again. Switches on nothing that was off in `earlier`.
    /// Only for edits that never change these settings themselves.
    public mutating func keepLockedPages(of earlier: Board) throws {
        guard earlier.grid == grid else { throw BoardError.invalidStructure }
        let known = Set(lockedPages)
        let lost = earlier.lockedPages.filter { !known.contains($0) && lockableKeyCount($0) > 0 }
        guard !lost.isEmpty else { return }
        var draft = self
        for id in lost { draft.updatePage(id) { $0.locked = true } }
        if activeLockedStart == nil, let start = earlier.activeLockedStart, lost.contains(start) {
            draft.lockedStart = start
            draft.pageSettings?.hasLockedStart = true
        }
        self = try draft.validated()
    }

    /// A blank name returns the page to its number. Other names must be unique, ignoring case and
    /// character width, and must not look like a number that any page could have.
    public mutating func renamePage(_ id: UUID, to name: String) throws {
        guard pages.contains(id) else { throw BoardError.unknownPage }
        var draft = self
        draft.updatePage(id) { $0.name = name }
        self = try draft.validated()
    }

    /// `index` is the position the page has afterwards.
    public mutating func movePage(_ id: UUID, to index: Int) throws {
        guard let source = pages.firstIndex(of: id) else { throw BoardError.unknownPage }
        guard pages.indices.contains(index) else { throw BoardError.invalidIndex }
        var draft = self
        draft.pages.remove(at: source)
        draft.pages.insert(id, at: index)
        self = try draft.validated()
    }

    /// Deletes a page and its keys, but not the folders and multi-actions they use.
    public mutating func deletePage(_ id: UUID) throws {
        guard pages.contains(id) else { throw BoardError.unknownPage }
        guard id != normalStart, id != activeLockedStart else { throw BoardError.protectedStart }
        guard multis(toPage: id).isEmpty else { throw BoardError.pageInUse }
        var draft = self
        draft.pages.removeAll { $0 == id }
        draft.panels.removeAll { $0.id == id }
        draft.pageSettings?.pages.removeAll { $0.id == id }
        // Not in effect here, but it must stay a root page.
        if lockedStart == id { draft.lockedStart = normalStart }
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
            if entry.kind == .folder {
                // `validated()` ends the permission of a key that was shown and is not anymore. The caller's
                // value says nothing about that: a permission given to a hidden key is kept, but one that was
                // given while the key was shown does not follow it to a folder that hides it.
                let isShown = new?.child.flatMap { draft.panel($0) }.map { $0.source == nil && $0.hasVisibleKey(in: grid) } ?? false
                let keepsDisplay = old?.kind == .folder && old?.visible == true && old?.display == entry.display
                new?.visible = isShown || keepsDisplay
            }
            if entry.kind != .regular || entry.action != nil || entry.longAction != nil { new?.importIssue = nil }
            if new?.importIssue == nil { new?.importDraft = nil }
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

    /// Copies a stored key or exchanges it with the destination, possibly on another panel.
    /// Validate the final graph once. An intermediate removal could revoke folder or page permissions.
    public mutating func transferKey(from source: Int, on origin: UUID, to destination: Int, on target: UUID,
                                     moving: Bool) throws {
        let from = try position(of: origin, containing: [source])
        let to = try position(of: target, containing: [destination])
        guard let original = panels[from].slots[source] else { throw DeckError.emptySource(source) }
        let replaced = panels[to].slots[destination]
        guard original.kind != .back, replaced?.kind != .back else { throw BoardError.protectedBackKey }
        var draft = self
        draft.panels[to].slots[destination] = original
        if moving { draft.panels[from].slots[source] = replaced }
        self = try draft.validated()
    }

    /// AC-072. Copy only the dependencies of one saved key. A fixed page is outside
    /// that graph, even if a destination page happens to have the same identifier.
    public mutating func copyKey(from source: Board, panel: UUID, index: Int,
                                 to destination: UUID, at slot: Int) throws {
        guard source.grid != grid else { throw BoardError.invalidStructure }
        let source = try source.validated()
        let from = try source.position(of: panel, containing: [index])
        guard let original = source.panels[from].slots[index] else { throw DeckError.emptySource(index) }
        var draft = try validated()
        let to = try draft.position(of: destination, containing: [slot])
        guard original.kind != .back, draft.panels[to].slots[slot]?.kind != .back else {
            throw BoardError.protectedBackKey
        }

        let folders = Dictionary(uniqueKeysWithValues: source.panels.map { ($0.id, $0) })
        let lists = Dictionary(uniqueKeysWithValues: source.multis.map { ($0.id, $0) })
        var folderIDs: [UUID: UUID] = [:]
        var needed = Set<UUID>()
        var queue = [original]
        while let entry = queue.popLast() {
            var targets = entry.links
            for id in entry.multis where needed.insert(id).inserted {
                guard let list = lists[id] else { throw BoardError.unknownMulti }
                if let folder = list.folder { targets.append(folder) }
                else if list.destination != nil { throw BoardError.unknownPage }
            }
            for target in targets where folderIDs[target] == nil {
                guard let folder = folders[target], folder.name != nil else { throw BoardError.unknownPage }
                folderIDs[target] = UUID()
                queue += folder.slots.compactMap { $0 }
            }
        }

        var listIDs: [UUID: UUID] = [:]
        var copies: [MultiAction] = []
        for list in source.multis where needed.contains(list.id) {
            let copy = try list.restoredCopy(folderIDs)
            listIDs[list.id] = copy.id
            copies.append(copy)
        }
        func cloned(_ original: Entry) throws -> Entry {
            var key = original
            guard try key.relink(panels: folderIDs, lists: listIDs, trusted: true).isEmpty else {
                throw BoardError.invalidStructure
            }
            // Cross-model copies never inherit the source's lock grants.
            key.visible = false
            key.homeStatusLocked = false
            key.longHomeStatusLocked = false
            key.serviceLocked = nil
            key.display?.showLocked = false
            key.appBackground?.showLocked = false
            key.battery?.showLocked = false
            if let safe = key.action?.withoutLockedExecution { key.action = safe }
            if let safe = key.longAction?.withoutLockedExecution { key.longAction = safe }
            if case .preset(var preset) = key.action {
                preset.item.visible = false
                key.action = .preset(preset)
            }
            return key
        }
        let added = try source.panels.compactMap { folder -> Panel? in
            guard let id = folderIDs[folder.id] else { return nil }
            return Panel(id: id, slots: try folder.slots.map { try $0.map(cloned) },
                         name: folder.name, source: folder.source)
        }
        if !added.isEmpty { try draft.add(added) }
        draft.multis += copies
        draft.panels[to].slots[slot] = try cloned(original)
        let result = try draft.validated()
        guard BoardStore.fitsStorage(result) else { throw BoardStoreError.tooLarge }
        self = result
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
    mutating func append(_ added: [NewPanel], lists: [MultiAction] = []) throws {
        var draft = self
        draft.multis += lists
        draft.appendPages(added.filter { $0.name == nil }.map { $0.id })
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

    // MARK: - Restore

    var restorePanels: [Panel] { panels }

    /// A graph of possible entrances, without enumerating every path through shared folders.
    var restoreEntrances: [UUID: Set<FolderReference>] { restoreRoutes(locked: true) }

    func restoreRoutes(locked: Bool) -> [UUID: Set<FolderReference>] {
        let destinations = Dictionary(uniqueKeysWithValues: multis.compactMap { list in
            list.folder.map { (list.id, $0) }
        })
        let targets = Dictionary(uniqueKeysWithValues: panels.map { ($0.id, $0) })
        var result: [UUID: Set<FolderReference>] = [:]
        for panel in panels {
            for (index, entry) in panel.slots.prefix(grid.keyCount).enumerated() {
                for hold in [false, true] {
                    let direct = entry?.link(longPress: hold)
                    let viaList = locked ? nil : entry?.multi(longPress: hold).flatMap { destinations[$0] }
                    guard let id = direct ?? viaList, let target = targets[id],
                          !locked || Self.opensWhileLocked(entry, target, longPress: hold, grid: grid) else { continue }
                    result[id, default: []].insert(FolderReference(page: panel.id, index: index, isLong: hold))
                }
            }
        }
        return result
    }

    /// Restore builds a complete graph before validation. Only the new pages may change
    /// on append. In particular, setting their lock flags must not choose a new start.
    func restoring(_ incoming: [Panel], pages order: [UUID], names: [UUID: String],
                   locked: Set<UUID>, start: UUID?, lists: [MultiAction], appending: Bool) throws -> Board {
        var draft = self
        if appending {
            try draft.add(incoming)
            draft.appendPages(order)
            draft.multis += lists
        } else {
            draft.panels = incoming
            draft.multis = lists
            draft.pageSettings?.hasLockedStart = start != nil
            if let start { draft.lockedStart = start }
        }
        guard var settings = draft.pageSettings else { throw BoardError.invalidStructure }
        let restored = Set(order)
        for index in settings.pages.indices where restored.contains(settings.pages[index].id) {
            let id = settings.pages[index].id
            settings.pages[index].name = names[id] ?? ""
            settings.pages[index].locked = locked.contains(id)
        }
        draft.pageSettings = settings
        return try draft.validated()
    }

    // MARK: - Multi-action edits

    /// Adds a multi-action, or replaces the one with the same ID for every key that runs it.
    public mutating func saveMulti(_ list: MultiAction, alsoUpdating source: MultiAction? = nil) throws {
        var draft = self
        // A step transfer is one graph change. Never normalize permissions on a partial move.
        if let source {
            guard source.id != list.id, let index = multis.firstIndex(where: { $0.id == source.id }) else {
                throw BoardError.invalidStructure
            }
            draft.multis[index] = source
        }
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

    /// Checks the whole board and returns it in canonical order with derived visibility. A page that
    /// has lost its last visible key is switched off for the lock screen, along with an active locked
    /// start there. Neither comes back by itself.
    public func validated() throws -> Board {
        var location: String?
        return try validated(location: &location)
    }

    /// If this throws, `location` is the panel, slot or page being checked, by position only.
    func validated(location: inout String?) throws -> Board {
        try checked(hasSettings: true, location: &location)
    }

    /// Boards from before v6 must not have page settings yet, and all others must.
    private func checked(hasSettings: Bool, location: inout String?) throws -> Board {
        location = nil
        guard storedGrid != .mk2, hasSettings || storedGrid == nil, timing.isValid else { throw BoardError.invalidStructure }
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
                  !panel.slots.dropFirst(grid.keyCount).contains(where: { $0?.kind == .back }),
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
                // These permissions came with v6. Older boards get them only from `migratePageSettings`.
                guard hasSettings || !(entry.homeStatusLocked || entry.longHomeStatusLocked) else {
                    throw BoardError.invalidStructure
                }
                entry.tile = try entry.tile.validated()
                try Self.validateActions(of: &entry, in: panel.source)
                guard entry.display?.isValid ?? true, entry.appBackground?.isValid ?? true,
                      entry.battery?.isValid(service: entry.serviceDisplay, hasDisplay: entry.display != nil,
                                             hasAppBackground: entry.appBackground != nil) ?? true else {
                    throw BoardError.invalidStructure
                }
                let wasVisible = entry.visible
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
                        isVisible = try visit(target).hasVisibleKey(in: grid)
                        height = max(height, (heights[target] ?? 0) + 1)
                    }
                    // A folder key can never open a preset folder while locked.
                    if entry.kind == .folder {
                        entry.visible = isVisible && panels[targetPosition].source == nil
                    }
                }
                // An edit inside the folder can hide its key. That must not fail, but ends the permission.
                if !entry.visible {
                    entry.appBackground?.showLocked = false
                    entry.battery?.showLocked = false
                }
                if entry.serviceLocked == true, !entry.visible { entry.serviceLocked = false }
                // A value may be permitted before the folder has visible keys, so only hiding the key ends that.
                if wasVisible, !entry.visible { entry.display?.showLocked = false }
                entry.dropUnusedHomeStatus()
                panel.slots[index] = entry
            }
            // Every folder is at least one level below a page.
            guard height <= (isPage ? Self.maxDepth : Self.maxDepth - 1) else {
                location = "panels[\(source)]"
                throw BoardError.depthLimitExceeded
            }
            heights[id] = height
            if panel.hasVisibleKey(in: grid) { visibleFolders.insert(id) }
            ordered[position] = panel
            return panel
        }

        var lockable: Set<UUID> = []
        for page in pages {
            location = nil
            if try visit(page).slots.prefix(grid.keyCount).contains(where: { $0?.visible == true }) { lockable.insert(page) }
        }
        for panel in panels where heights[panel.id] == nil {
            _ = try visit(panel.id)
        }
        location = nil

        var result = self
        if hasSettings {
            result.pageSettings = try checkedSettings(lockable: lockable, location: &location)
        } else {
            guard pageSettings == nil else { throw BoardError.invalidStructure }
        }
        result.timing = timing
        result.multis = lists
        result.panels = ordered
        result.lockedCache.graph = result.makeLockedGraph()
        return result
    }

    /// Returns the settings in page order. `lockable` holds the pages with visible keys.
    private func checkedSettings(lockable: Set<UUID>, location: inout String?) throws -> PageSettings {
        guard var settings = pageSettings, settings.pages.count == pages.count else {
            throw BoardError.invalidStructure
        }
        let roots = Set(pages)
        var records: [UUID: PageSettings.Page] = [:]
        var names: Set<String> = []
        for (index, stored) in settings.pages.enumerated() {
            location = "pages[\(index)]"
            var page = stored
            page.name = try Self.validPageName(stored.name)
            guard page.name.isEmpty || names.insert(Self.comparable(page.name)).inserted else {
                throw BoardError.duplicatePageName
            }
            guard roots.contains(page.id), records.updateValue(page, forKey: page.id) == nil else {
                throw BoardError.invalidStructure
            }
        }
        location = nil
        // Checked before anything is switched off below, so only an edit can end the start that way.
        guard !settings.hasLockedStart || records[lockedStart]?.locked == true else {
            throw BoardError.invalidStructure
        }
        settings.pages = try pages.map { id in
            guard var page = records[id] else { throw BoardError.invalidStructure }
            if !lockable.contains(id) { page.locked = false }
            return page
        }
        if !lockable.contains(lockedStart) { settings.hasLockedStart = false }
        return settings
    }

    /// Returns an empty name for a blank one.
    private static func validPageName(_ name: String) throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let valid = try validName(name)
        let compact = comparable(valid).filter { !$0.isWhitespace }
        let number = compact.dropFirst(pageWord.count)
        guard !compact.hasPrefix(pageWord) || number.isEmpty || !number.allSatisfy(\.isNumber) else {
            throw BoardError.reservedPageName
        }
        return valid
    }

    static func comparable(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    /// Checks which action may be where, and that no permission exceeds the key's visibility.
    private static func validateActions(of entry: inout Entry, in source: HABinding?) throws {
        if let draft = entry.importDraft {
            guard draft.isValid, entry.importIssue != nil else { throw BoardError.invalidStructure }
        }
        guard entry.kind == .regular else {
            guard entry.action == nil, entry.longAction == nil, !entry.suppressDefaultLong,
                  entry.cancelOverride == nil, entry.importIssue == nil,
                  (entry.child != nil) == (entry.kind == .folder) else { throw BoardError.invalidStructure }
            return
        }
        guard entry.child == nil,
              entry.importIssue == nil || (entry.action == nil && entry.longAction == nil)
        else { throw BoardError.invalidStructure }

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

    // MARK: - Importing boards from before v6

    /// Adds the page settings that boards from before v6 lack; call it after `importLegacyFolders`.
    /// Before v6, every page was open while locked. Only the pages that keys really led to from the
    /// locked start stay open, by the old page order, in which a page without visible keys was a dead
    /// end. A blank locked start leaves every page off. Keys on the routes that stay open keep telling the
    /// Home Assistant states they told before. A board that has settings is only validated.
    mutating func migratePageSettings() throws {
        var location: String?
        try migratePageSettings(location: &location)
    }

    /// Reports `location` like `validated(location:)`.
    mutating func migratePageSettings(location: inout String?) throws {
        guard !hasPageSettings else {
            self = try validated(location: &location)
            return
        }
        var draft = try checked(hasSettings: false, location: &location)
        var walk = Walk(draft, locked: true)
        let reached = walk.roots(from: draft.lockedStart, in: draft.pages)
        let records = draft.pages.map { id in
            PageSettings.Page(id: id, locked: reached.contains(id) && draft.lockableKeyCount(id) > 0)
        }
        let hasStart = draft.lockableKeyCount(draft.lockedStart) > 0
        draft.pageSettings = PageSettings(hasLockedStart: hasStart, pages: records)
        draft = try draft.validated(location: &location)
        draft.grantShownHomeStatus()
        self = try draft.validated(location: &location)
    }

    /// Only where a locked route leads, so a page or folder that opens later tells nothing by itself.
    private mutating func grantShownHomeStatus() {
        let reached = lockedGraph.panels
        for position in panels.indices where reached.contains(panels[position].id) {
            for index in panels[position].slots.indices {
                panels[position].slots[index]?.grantShownHomeStatus()
            }
        }
    }

    /// Checks a board by the rules used before v5, where each folder belonged to one key, then
    /// names those folders and moves the presets of every climate key into a folder of their own.
    /// The result still needs `migratePageSettings()`.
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
        self = try draft.checked(hasSettings: false, location: &location)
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
                      entry.display == nil, entry.serviceDisplay == nil, entry.serviceLocked == nil, entry.battery == nil,
                      entry.showStatus == nil, entry.importIssue == nil, entry.importDraft == nil, entry.tile.subtitle == nil,
                      !entry.homeStatusLocked, !entry.longHomeStatusLocked,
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
    private static func opensWhileLocked(_ entry: Entry?, _ target: Panel, longPress: Bool, grid: DeckGrid) -> Bool {
        guard let entry, entry.visible, entry.link(longPress: longPress) == target.id,
              target.hasVisibleKey(in: grid) else { return false }
        guard let climate = target.source else { return true }
        guard entry.kind == .regular, let binding = entry.ha else { return false }
        return binding.controlLocked && binding.serverID == climate.serverID && binding.entityID == climate.entityID
    }

    private func opensWhileLocked(_ panel: Panel, _ target: Panel) -> Bool {
        panel.slots.prefix(grid.keyCount).contains {
            Self.opensWhileLocked($0, target, longPress: false, grid: grid) || Self.opensWhileLocked($0, target, longPress: true, grid: grid)
        }
    }

    private mutating func appendPages(_ ids: [UUID]) {
        pages += ids
        pageSettings?.pages += ids.map { PageSettings.Page(id: $0) }
    }

    private mutating func updatePage(_ id: UUID, _ change: (inout PageSettings.Page) -> Void) {
        guard var settings = pageSettings,
              let index = settings.pages.firstIndex(where: { $0.id == id }) else { return }
        change(&settings.pages[index])
        pageSettings = settings
    }

    /// Computed anew only for boards that were never validated.
    private var lockedGraph: LockedGraph { lockedCache.graph ?? makeLockedGraph() }

    private func makeLockedGraph() -> LockedGraph {
        guard let start = activeLockedStart else { return LockedGraph() }
        var walk = Walk(self, locked: true)
        var graph = LockedGraph()
        graph.roots = walk.roots(from: start, in: lockedPages)
        graph.panels = Set(walk.steps.keys)
        for panel in panels where graph.panels.contains(panel.id) {
            for case let entry? in panel.slots.prefix(grid.keyCount) {
                for longPress in [false, true] {
                    guard let link = entry.link(longPress: longPress), graph.parents[link] == nil,
                          let target = walk.panels[link],
                          Self.opensWhileLocked(entry, target, longPress: longPress, grid: grid) else { continue }
                    graph.parents[link] = panel.id
                }
            }
        }
        return graph
    }

    private func isRouteOpenWhileLocked(_ route: [UUID]) -> Bool {
        guard let root = route.first, lockedGraph.roots.contains(root) else { return false }
        return zip(route, route.dropFirst()).allSatisfy { source, target in
            guard let source = panel(source), let target = panel(target) else { return false }
            return opensWhileLocked(source, target)
        }
    }

    private func parent(of id: UUID, locked: Bool) -> UUID? {
        locked ? lockedGraph.parents[id] : parent(of: id)
    }

    /// Steps through root pages with wraparound, starting at a root that leads to `id`.
    /// While locked, pages that are not switched on are skipped.
    private func page(from id: UUID, offset: Int, locked: Bool) -> UUID? {
        var root = id
        for _ in 1..<Self.maxDepth {
            guard let parent = parent(of: root, locked: locked) else { break }
            root = parent
        }
        let order = locked ? lockedPages : pages
        guard let index = order.firstIndex(of: root) else { return nil }
        return order[(index + offset + order.count) % order.count]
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
        HABinding(serverID: serverID, entityID: entityID, controlLocked: controlLocked, power: power)
    }
}
