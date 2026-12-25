import Foundation

/// A transient decoration. Never contributes to the set of actionable keys.
struct NeighborFeedback: Equatable, Sendable {
    /// `.stopRequested` means that any control request was sent, not only a stop.
    enum Phase: CaseIterable, Sendable { case pressed, warning, cancelled, stopRequested, folderOpened }
    let key: Int
    let phase: Phase

    /// Up to eight surrounding keys, clipped at the 5x3 edges. While locked, only
    /// visible keys take part, and a hidden origin decorates nothing.
    func positions(session: ConsoleSession, visible: Set<Int>) -> [Int] {
        guard session != .unknown, (0..<15).contains(key) else { return [] }
        let locked = session != .unlocked
        if locked && !visible.contains(key) { return [] }
        return (0..<15).filter {
            $0 != key && abs($0 / 5 - key / 5) <= 1 && abs($0 % 5 - key % 5) <= 1
                && (!locked || visible.contains($0))
        }
    }
}
