import Foundation

/// A transient decoration. Never contributes to the set of actionable keys.
struct NeighborFeedback: Equatable, Sendable {
    enum Phase: Sendable { case warning, cancelled, stopRequested, folderOpened }
    let key: Int
    let phase: Phase

    func positions(session: ConsoleSession, visible: Set<Int>) -> [Int] {
        guard session != .unknown, (0..<15).contains(key) else { return [] }
        return [key - 5, key - 1, key + 1, key + 5].filter {
            (0..<15).contains($0) && ($0 / 5 == key / 5 || $0 % 5 == key % 5)
                && (session == .unlocked || visible.contains($0))
        }
    }
}
