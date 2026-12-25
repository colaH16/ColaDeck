import DeckCore
import Foundation

/// Names panels and keys the way the editor shows them.
enum BoardPlace {
    static func label(for id: UUID, in board: Board) -> String {
        if let index = board.pages.firstIndex(of: id) { return "페이지 \(index + 1)" }
        return board.folderName(id) ?? "폴더"
    }

    /// Adds where a folder is opened from if its name alone is ambiguous.
    static func location(of index: Int, on id: UUID, in board: Board) -> String {
        var place = label(for: id, in: board)
        if let name = board.folderName(id) {
            place = "폴더 ‘\(name)’"
            if board.folderIDs.filter({ board.folderName($0) == name }).count > 1 {
                let origin = board.references(to: id).first
                    .map { "\(label(for: $0.page, in: board)) \($0.index + 1)번에서 열림" } ?? "연결 없음"
                place += "(\(origin))"
            }
        }
        return "\(place) · \(index + 1)번"
    }
}

/// Explains what switching an existing board to common timing changes for each key.
enum TimingComparison {
    private static let common = PressTiming.common
    private static let obs = PressTiming.legacyOBS
    private static let climate = PressTiming.legacyClimate

    /// `title` belongs to the key about to be saved at `index` on `page`.
    static func text(board: Board, saving title: String, at index: Int, on page: UUID) -> String {
        let window = "\(seconds(common.long)) 이상 \(seconds(common.cancel)) 미만에서 떼면"
        var saved = """
        저장할 키: \(BoardPlace.location(of: index, on: page, in: board)) ‘\(title)’
          짧게: \(seconds(common.long)) 미만에서 떼면 실행
          길게: \(window) 실행, \(seconds(common.cancel)) 이상이면 취소
        """
        if let old = board.slots(page)[index], !changes(for: old).isEmpty {
            saved += "\n  이 키의 기존 길게 동작은 새 길게 동작으로 바뀝니다."
        }

        var affected: [String] = []
        for panel in board.pages + board.folderIDs {
            for (slot, entry) in board.slots(panel).enumerated() {
                guard let entry, panel != page || slot != index else { continue }
                let lines = changes(for: entry)
                guard !lines.isEmpty else { continue }
                let place = BoardPlace.location(of: slot, on: panel, in: board)
                affected.append((["\(place) ‘\(entry.tile.title)’"] + lines.map { "  \($0)" }).joined(separator: "\n"))
            }
        }
        let others = affected.isEmpty ? "함께 바뀌는 다른 키는 없습니다."
            : "함께 바뀌는 키 \(affected.count)개\n\n" + affected.joined(separator: "\n\n")
        return "길게 동작을 추가하면 이 보드의 모든 키가 공통 누르기 시간을 사용합니다.\n\n\(saved)\n\n\(others)"
    }

    /// Empty for keys whose timing stays the same.
    private static func changes(for entry: Entry) -> [String] {
        if let action = entry.integratedOBS {
            let recording = action == .record
            let start = recording ? "녹화 시작" : "버퍼 시작"
            let short = recording ? "파일 분할" : "리플레이 저장"
            let stop = recording ? "녹화 중지" : "버퍼 중지"
            let running = recording ? "녹화 중" : "버퍼 실행 중"
            var lines = [
                "꺼져 있을 때 0.80초: \(start) → 취소",
                "\(running) 0.80초: \(short) → \(stop)",
                "\(running) 2.50초: \(stop) → 취소",
                "중지 구간: \(range(obs)) → \(range(common))",
            ]
            if recording { lines.insert("일시정지 중 0.80초: 동작 없음 → 녹화 중지", at: 2) }
            return lines
        }
        if entry.longAction != nil, entry.ha?.entityID.hasPrefix("climate.") == true {
            return [
                "길게: \(seconds(climate.long)) 누르면 바로 → \(range(common))에서 떼면 실행",
                "\(seconds(climate.long))~\(seconds(common.long))에서 떼면: 길게 동작 → 짧게 동작",
                "\(seconds(common.cancel)) 이상: 길게 동작 → 취소",
            ]
        }
        return []
    }

    private static func range(_ timing: PressTiming) -> String {
        "\(seconds(timing.long)) 이상 \(seconds(timing.cancel)) 미만"
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.2f초", value)
    }
}
