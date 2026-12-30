import DeckCore
import Testing

// AC-069
struct DeckGridTests {
    @Test(arguments: DeckGrid.allCases)
    func everyCellBelongsToOnePhysicalKey(_ grid: DeckGrid) throws {
        let count = grid == .d200 ? 14 : 15
        #expect(grid.rows == 3)
        #expect(grid.columns == 5)
        #expect(grid.keyCount == count)
        for row in 0..<3 {
            let start = row * 5
            #expect(grid.keys(inRow: row) == Array(start..<min(start + 5, count)))
            for column in 0..<5 {
                let key = min(start + column, count - 1)
                #expect(grid.key(atRow: row, column: column) == key)
                let position = try #require(grid.position(of: key))
                #expect(position.row == row)
                #expect(position.column == key % 5)
                #expect(position.span == (grid == .d200 && key == 13 ? 2 : 1))
            }
        }
    }

    @Test(arguments: DeckGrid.allCases)
    func movementStopsAtEdgesAndUsesTheLeftColumnOfTheWideKey(_ grid: DeckGrid) {
        let wide = grid == .d200
        for key in 0..<(wide ? 14 : 15) {
            let end = key % 5 == 4 || (wide && key == 13)
            let below = wide && key == 9 ? 13 : key + 5
            #expect(grid.neighbor(of: key, toward: .left) == (key % 5 == 0 ? nil : key - 1))
            #expect(grid.neighbor(of: key, toward: .right) == (end ? nil : key + 1))
            #expect(grid.neighbor(of: key, toward: .up) == (key < 5 ? nil : key - 5))
            #expect(grid.neighbor(of: key, toward: .down) == (key >= 10 ? nil : below))
        }
    }

    @Test(arguments: DeckGrid.allCases)
    func adjacencyIncludesDiagonalsAndCountsEachPhysicalKeyOnce(_ grid: DeckGrid) {
        // The two bottom-right cells have one owner on D200.
        let cells = Array(0..<14) + [grid == .d200 ? 13 : 14]
        for key in Set(cells) {
            var expected = Set<Int>()
            for origin in cells.indices where cells[origin] == key {
                for index in cells.indices where cells[index] != key {
                    if abs(index / 5 - origin / 5) <= 1 && abs(index % 5 - origin % 5) <= 1 {
                        expected.insert(cells[index])
                    }
                }
            }
            #expect(grid.neighbors(of: key) == expected.sorted())
        }
    }

    @Test(arguments: DeckGrid.allCases)
    func invalidCoordinatesAndKeysNeverWrap(_ grid: DeckGrid) {
        for row in [Int.min, -1, 3, Int.max] {
            #expect(grid.keys(inRow: row).isEmpty)
            #expect(grid.key(atRow: row, column: 0) == nil)
        }
        for column in [Int.min, -1, 5, Int.max] {
            #expect(grid.key(atRow: 1, column: column) == nil)
        }
        for key in [Int.min, -1, grid.keyCount, Int.max] {
            #expect(grid.position(of: key) == nil)
            #expect(grid.neighbors(of: key).isEmpty)
            for direction in DeckGrid.Direction.allCases {
                #expect(grid.neighbor(of: key, toward: direction) == nil)
            }
        }
    }
}
