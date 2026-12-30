/// Zero-based logical keys in row order. The final key fills the rest of the last row.
public enum DeckGrid: String, Codable, CaseIterable, Sendable {
    case mk2, d200

    public enum Direction: CaseIterable, Sendable {
        case left, right, up, down
    }

    public struct Position: Equatable, Sendable {
        public let row: Int
        public let column: Int
        public let span: Int
    }

    public var columns: Int { 5 }
    public var rows: Int { 3 }
    public var keyCount: Int {
        switch self {
        case .mk2: 15
        case .d200: 14
        }
    }

    public func key(atRow row: Int, column: Int) -> Int? {
        guard (0..<rows).contains(row), (0..<columns).contains(column) else { return nil }
        return min(row * columns + column, keyCount - 1)
    }

    public func keys(inRow row: Int) -> [Int] {
        guard (0..<rows).contains(row) else { return [] }
        let first = row * columns
        return Array(first..<min(first + columns, keyCount))
    }

    public func position(of key: Int) -> Position? {
        guard (0..<keyCount).contains(key) else { return nil }
        let column = key % columns
        return Position(row: key / columns, column: column, span: key == keyCount - 1 ? columns - column : 1)
    }

    /// Vertical movement starts at the leftmost column of a wide key.
    public func neighbor(of key: Int, toward direction: Direction) -> Int? {
        guard let p = position(of: key) else { return nil }
        switch direction {
        case .left: return self.key(atRow: p.row, column: p.column - 1)
        case .right: return self.key(atRow: p.row, column: p.column + p.span)
        case .up: return self.key(atRow: p.row - 1, column: p.column)
        case .down: return self.key(atRow: p.row + 1, column: p.column)
        }
    }

    /// Keys touching an edge or corner, once each in row order.
    public func neighbors(of key: Int) -> [Int] {
        guard let p = position(of: key) else { return [] }
        return (0..<keyCount).filter { other in
            guard other != key, let q = position(of: other) else { return false }
            return abs(p.row - q.row) <= 1 && q.column <= p.column + p.span && p.column <= q.column + q.span
        }
    }
}
