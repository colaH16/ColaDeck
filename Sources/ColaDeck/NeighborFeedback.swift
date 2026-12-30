import DeckCore

/// A transient decoration. Never contributes to the set of actionable keys.
struct NeighborFeedback: Equatable, Sendable {
    /// `.stopRequested` means that any control request was sent, not only a stop.
    enum Phase: CaseIterable, Sendable { case pressed, warning, cancelled, stopRequested, folderOpened }
    let key: Int
    let phase: Phase

    /// While locked, only visible keys take part, and a hidden origin decorates nothing.
    func positions(session: ConsoleSession, visible: Set<Int>, grid: DeckGrid = .mk2) -> [Int] {
        guard session != .unknown else { return [] }
        if session == .unlocked { return grid.neighbors(of: key) }
        guard visible.contains(key) else { return [] }
        return grid.neighbors(of: key).filter(visible.contains)
    }
}
