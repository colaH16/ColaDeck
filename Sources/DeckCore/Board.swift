import Foundation

public enum KeyKind: String, CaseIterable, Codable, Equatable, Sendable {
    case regular, folder, next, previous, back
}

public enum BoardError: Error, Equatable, Sendable {
    case unknownPage
    case invalidIndex
    case protectedBackKey
    case folderNotEmpty
    case panelLimitExceeded
    case depthLimitExceeded
    case invalidStructure
}

public struct Entry: Codable, Equatable, Sendable {
    public var tile: Tile
    public var kind: KeyKind
    /// User-controlled for regular keys; derived by `Board` for all other kinds.
    public var visible: Bool
    /// Managed by `Board`; values supplied through edits are ignored.
    public var child: UUID?
    public var action: KeyAction?

    public init(tile: Tile, kind: KeyKind = .regular, visible: Bool = false) {
        self.tile = tile
        self.kind = kind
        self.visible = visible
    }
}

/// A tree of 15-key panels. Call `validated()` after decoding, before any other use.
public struct Board: Codable, Equatable, Sendable {
    private struct Panel: Codable, Equatable, Sendable {
        let id: UUID
        var slots: [Entry?]

        init(id: UUID, slots: [Entry?] = Board.blankSlots) {
            self.id = id
            self.slots = slots
        }
    }

    private static let slotCount = 15
    private static let maxPanels = 64
    private static let maxDepth = 8 // A root page has depth 1.
    private static let blankSlots = [Entry?](repeating: nil, count: slotCount)
    private static let firstPageID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Root pages in navigation order.
    public private(set) var pages: [UUID]
    public private(set) var normalStart: UUID
    public private(set) var lockedStart: UUID
    /// Stored in depth-first order so equal boards have equal representations.
    private var panels: [Panel]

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

    public func contains(_ id: UUID) -> Bool {
        panels.contains { $0.id == id }
    }

    public func parent(of id: UUID) -> UUID? {
        link(to: id)?.parent
    }

    /// Always returns 15 slots; unknown panels, and hidden panels when locked, are blank.
    public func slots(_ id: UUID, locked: Bool = false) -> [Entry?] {
        guard let panel = panels.first(where: { $0.id == id }),
              panel.slots.count == Self.slotCount else { return Self.blankSlots }
        guard locked else { return panel.slots }
        guard pages.contains(id) || link(to: id)?.entry.visible == true else {
            return Self.blankSlots
        }
        return panel.slots.map { entry in entry?.visible == true ? entry : nil }
    }

    public func destination(from id: UUID, index: Int, locked: Bool) -> UUID? {
        let slots = slots(id, locked: locked)
        guard slots.indices.contains(index), let entry = slots[index] else { return nil }
        switch entry.kind {
        case .regular: return nil
        case .folder: return entry.child
        case .back: return parent(of: id)
        case .next: return page(from: id, offset: 1)
        case .previous: return page(from: id, offset: -1)
        }
    }

    // MARK: - Edits

    public mutating func addPage() throws -> UUID {
        let id = UUID()
        var draft = self
        draft.pages.append(id)
        draft.panels.append(Panel(id: id))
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

    /// Replaces a slot. New folders get a child panel, and existing folders keep theirs.
    /// A back key's tile may be edited, but its kind may not change.
    public mutating func set(_ entry: Entry?, at index: Int, on page: UUID) throws {
        let position = try position(of: page, containing: [index])
        let old = panels[position].slots[index]
        guard (old?.kind == .back) == (entry?.kind == .back) else {
            throw BoardError.protectedBackKey
        }

        var draft = self
        var new = entry
        new?.child = nil
        if new?.kind == .folder {
            new?.child = old?.child ?? UUID()
        }
        draft.panels[position].slots[index] = new

        if let removed = old?.child, new?.child == nil {
            guard slots(removed).allSatisfy({ $0 == nil || $0?.kind == .back }) else {
                throw BoardError.folderNotEmpty
            }
            draft.panels.removeAll { $0.id == removed }
        } else if old?.child == nil, let added = new?.child {
            var panel = Panel(id: added)
            let tile = Tile(title: "뒤로", symbol: "chevron.left", colorIndex: 0)
            panel.slots[0] = Entry(tile: tile, kind: .back, visible: true)
            draft.panels.append(panel)
        }
        self = try draft.validated()
    }

    /// Moves a key within its page, requiring an empty destination.
    public mutating func move(from source: Int, to destination: Int, on page: UUID) throws {
        let position = try position(of: page, containing: [source, destination])
        guard panels[position].slots[source] != nil else { throw DeckError.emptySource(source) }
        guard panels[position].slots[destination] == nil else { throw DeckError.occupiedDestination(destination) }
        var draft = self
        draft.panels[position].slots.swapAt(source, destination)
        self = try draft.validated()
    }

    // MARK: - Validation

    /// Checks the whole tree and returns it in canonical order with derived visibility.
    public func validated() throws -> Board {
        var location: String?
        return try validated(location: &location)
    }

    /// If this throws, `location` is the panel or slot being checked, by position only.
    func validated(location: inout String?) throws -> Board {
        location = nil
        guard panels.count <= Self.maxPanels else { throw BoardError.panelLimitExceeded }
        guard pages.contains(normalStart), pages.contains(lockedStart) else {
            throw BoardError.invalidStructure
        }
        var remaining: [UUID: Panel] = [:]
        var positions: [UUID: Int] = [:]
        for (index, panel) in panels.enumerated() {
            guard remaining.updateValue(panel, forKey: panel.id) == nil else {
                location = "panels[\(index)]"
                throw BoardError.invalidStructure
            }
            positions[panel.id] = index
        }
        var ordered: [Panel] = []

        /// Returns whether the panel contains a visible regular key at any depth.
        func visit(_ id: UUID, depth: Int) throws -> Bool {
            guard depth <= Self.maxDepth else { throw BoardError.depthLimitExceeded }
            // Each panel can be claimed once, which rejects missing, shared and cyclic links.
            guard var panel = remaining.removeValue(forKey: id),
                  panel.slots.count == Self.slotCount,
                  panel.slots.filter({ $0?.kind == .back }).count == (depth == 1 ? 0 : 1)
            else { throw BoardError.invalidStructure }

            let source = positions[id] ?? 0
            let position = ordered.count
            ordered.append(panel)
            var hasVisibleKey = false
            for index in panel.slots.indices {
                guard var entry = panel.slots[index] else { continue }
                location = "panels[\(source)].slots[\(index)]"
                entry.tile = try entry.tile.validated()
                guard entry.action == nil || entry.kind == .regular else { throw BoardError.invalidStructure }
                if let discord = entry.discord, discord.muteWhileLocked,
                   !discord.permits(locked: true, visible: entry.visible) {
                    throw BoardError.invalidStructure
                }
                try entry.ha?.validate(visible: entry.visible)
                if entry.kind == .folder {
                    guard let child = entry.child else { throw BoardError.invalidStructure }
                    entry.visible = try visit(child, depth: depth + 1)
                    hasVisibleKey = hasVisibleKey || entry.visible
                } else {
                    guard entry.child == nil else { throw BoardError.invalidStructure }
                    if entry.kind == .regular {
                        hasVisibleKey = hasVisibleKey || entry.visible
                    } else {
                        entry.visible = true
                    }
                }
                panel.slots[index] = entry
            }
            ordered[position] = panel
            return hasVisibleKey
        }

        for page in pages {
            location = nil
            _ = try visit(page, depth: 1)
        }
        location = nil
        guard remaining.isEmpty else { throw BoardError.invalidStructure }

        var result = self
        result.panels = ordered
        return result
    }

    // MARK: - Helpers

    private func link(to id: UUID) -> (parent: UUID, entry: Entry)? {
        for panel in panels {
            for case let entry? in panel.slots where entry.child == id {
                return (panel.id, entry)
            }
        }
        return nil
    }

    /// Steps through root pages with wraparound, starting at the root that contains `id`.
    private func page(from id: UUID, offset: Int) -> UUID? {
        var root = id
        for _ in 1..<Self.maxDepth {
            guard let parent = parent(of: root) else { break }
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
}
