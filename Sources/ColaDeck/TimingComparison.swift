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
                place += "(\(origin(of: id, in: board)))"
            }
        }
        return "\(place) · \(index + 1)번"
    }

    /// The whole first route to a folder, since the folders on the way can share names too.
    private static func origin(of id: UUID, in board: Board) -> String {
        var steps: [String] = []
        var panel = id
        while let link = board.references(to: panel).first { // Links never form a cycle.
            panel = link.page
            let place = board.folderName(panel).map { "‘\($0)’" } ?? label(for: panel, in: board)
            steps.insert("\(place) \(link.index + 1)번\(link.isLong ? "(길게)" : "")", at: 0)
        }
        let route = steps.joined(separator: " → ") + "에서 열림"
        guard !board.pages.contains(panel) else { return route }
        let unlinked = board.folderIDs.filter { board.references(to: $0).isEmpty }
        let number = (unlinked.firstIndex(of: panel) ?? 0) + 1
        return steps.isEmpty ? "연결 없음, \(number)" : "연결 없는 폴더 \(number): \(route)"
    }
}

/// Explains what a change of press timing does to each key. It only reads boards.
enum TimingComparison {
    /// Whole centiseconds, so that times compare exactly.
    private struct Timing: Equatable {
        let long: Int
        /// Nil if holding longer never cancels.
        let cancel: Int?
        let actsWhileHeld: Bool

        init(_ timing: PressTiming) {
            long = Int((timing.long * 100).rounded())
            cancel = timing.cancel.isFinite ? Int((timing.cancel * 100).rounded()) : nil
            actsWhileHeld = timing.actsWhileHeld
        }

        var edges: [Int] { cancel.map { [long, $0] } ?? [long] }

        var trigger: String {
            let limit = cancel.map { ", \(seconds($0))부터 취소" } ?? ", 시간 초과 취소 없음"
            if actsWhileHeld { return "\(seconds(long))가 되면 누르고 있어도 바로 실행\(limit)" }
            return "\(range(long, cancel))에서 떼면 실행\(limit)"
        }
    }

    /// What a key does in one state of the output it controls.
    private struct Case {
        var condition: String?
        let short: String
        let long: String

        func outcome(at time: Int, _ timing: Timing) -> String {
            if let cancel = timing.cancel, time >= cancel { return cancelled }
            return time >= timing.long ? long : short
        }
    }

    private struct Behavior {
        let timing: Timing
        let cases: [Case]

        /// Nil for keys without a long press, which have no timing.
        init?(_ entry: Entry?, in board: Board) {
            guard let entry, entry.kind == .regular else { return nil }
            let common = PressTiming.configured(board.timing, override: entry.cancelOverride)
            if let output = entry.integratedOBS {
                timing = Timing(board.usesCommonTiming ? common : .legacyOBS)
                cases = output == .record ? [
                    Case(condition: "꺼져 있을 때", short: "녹화 시작", long: cancelled),
                    Case(condition: "녹화 중", short: "파일 분할", long: "녹화 중지"),
                    Case(condition: "일시정지 중", short: "동작 없음", long: "녹화 중지"),
                ] : [
                    Case(condition: "꺼져 있을 때", short: "버퍼 시작", long: cancelled),
                    Case(condition: "버퍼 실행 중", short: "리플레이 저장", long: "버퍼 중지"),
                ]
            } else if let long = entry.longAction {
                timing = Timing(board.usesCommonTiming ? common : .custom(entry, common: false))
                let short = entry.action.map { "짧게(\(name(of: $0, in: board)))" } ?? "동작 없음"
                cases = [Case(short: short, long: "길게(\(name(of: long, in: board)))")]
            } else {
                return nil
            }
        }

        var actions: [String] { cases.map { "\($0.condition ?? "동작"): \($0.short) / \($0.long)" } }
    }

    private static let cancelled = "취소"

    // MARK: Texts

    /// Compares `board` with `next`, which has the key at `index` on `page` saved and common timing on.
    static func text(board: Board, saving next: Board, at index: Int, on page: UUID) -> String {
        let entry = next.slots(page)[index]
        var saved = ["저장할 키: \(BoardPlace.location(of: index, on: page, in: board)) ‘\(entry?.tile.listName ?? "")’"]
        if let new = Behavior(entry, in: next) {
            saved.append("짧게: \(seconds(new.timing.long)) 미만에서 떼면 실행")
            saved.append("길게: \(new.timing.trigger)")
            saved += new.actions
            saved += overrideNote(entry)
            let previous = board.slots(page)[index]
            if let old = Behavior(previous, in: board) {
                saved.append("이전 길게: \(old.timing.trigger)")
                if old.cases.map(\.condition) == new.cases.map(\.condition) {
                    saved += changes(from: old, to: new)
                } else {
                    saved += old.actions.map { "이전 \($0)" }
                }
            } else if previous != nil {
                saved.append("이전에는 길게 동작이 없었습니다.")
            }
        }
        let affected = affectedKeys(from: board, to: next, except: (page: page, index: index))
        let others = affected.isEmpty ? "함께 바뀌는 다른 키는 없습니다." : list(affected, title: "함께 바뀌는 키")
        return """
        저장하면 이 보드의 모든 키가 공통 누르기 시간을 사용합니다.
        공통 시간: \(summary(next.timing))

        \(saved.joined(separator: "\n  "))

        \(others)
        """
    }

    /// Explains applying `proposed` to the whole board, including the first switch to common timing.
    static func settingsText(board: Board, proposed: LongPressSettings) -> String {
        var next = board
        next.timing = proposed
        next.usesCommonTiming = true
        var header = [
            "지금: \(board.usesCommonTiming ? summary(board.timing) : "키 종류마다 다른 이전 누르기 시간")",
            "변경: \(summary(proposed))",
        ]
        if !board.usesCommonTiming { header.append("적용하면 이 보드의 모든 키가 공통 누르기 시간을 사용합니다.") }
        header.append("키별 초과 취소 설정과 꺼 둔 길게 동작은 그대로 유지됩니다.")
        let affected = affectedKeys(from: board, to: next)
        let keys = affected.isEmpty ? "누르기 동작이 바뀌는 키는 없습니다." : list(affected, title: "바뀌는 키")
        return "\(header.joined(separator: "\n"))\n\n\(keys)"
    }

    // MARK: Comparison

    /// One block for each key whose timing changes. A shared folder is listed only once.
    private static func affectedKeys(
        from board: Board, to next: Board, except edited: (page: UUID, index: Int)? = nil
    ) -> [String] {
        var blocks: [String] = []
        for panel in board.pages + board.folderIDs {
            let updated = next.slots(panel)
            for (index, entry) in board.slots(panel).enumerated() {
                if let edited, edited.page == panel, edited.index == index { continue }
                guard let entry, let old = Behavior(entry, in: board), let new = Behavior(updated[index], in: next),
                      old.timing != new.timing else { continue }
                let lines = ["\(BoardPlace.location(of: index, on: panel, in: board)) ‘\(entry.tile.listName)’",
                             "이전 길게: \(old.timing.trigger)", "변경 길게: \(new.timing.trigger)"]
                    + overrideNote(entry) + changes(from: old, to: new)
                blocks.append(lines.joined(separator: "\n  "))
            }
        }
        return blocks
    }

    /// The press durations that now lead to another outcome, for behaviors with matching cases.
    private static func changes(from old: Behavior, to new: Behavior) -> [String] {
        let edges = Set([0] + old.timing.edges + new.timing.edges).sorted()
        var lines: [String] = []
        for (before, after) in zip(old.cases, new.cases) {
            var spans: [(start: Int, end: Int?, change: String)] = []
            for (index, start) in edges.enumerated() {
                let end = index + 1 < edges.count ? edges[index + 1] : nil
                let was = before.outcome(at: start, old.timing), becomes = after.outcome(at: start, new.timing)
                guard was != becomes else { continue }
                let change = "\(was) → \(becomes)"
                if let last = spans.last, last.end == start, last.change == change {
                    spans[spans.count - 1].end = end
                } else {
                    spans.append((start: start, end: end, change: change))
                }
            }
            let prefix = after.condition.map { "\($0) · " } ?? ""
            lines += spans.map { span in
                let sample = seconds(example(from: span.start, to: span.end))
                return "\(prefix)\(range(span.start, span.end))(예: \(sample)): \(span.change)"
            }
        }
        return lines
    }

    /// A duration in the range, preferably one that is easy to picture.
    private static func example(from start: Int, to end: Int?) -> Int {
        if let familiar = [80, 250].first(where: { $0 >= start && $0 < end ?? .max }) { return familiar }
        return end.map { (start + $0) / 2 } ?? start + 50
    }

    // MARK: Wording

    private static func list(_ blocks: [String], title: String) -> String {
        "\(title) \(blocks.count)개\n\n" + blocks.joined(separator: "\n\n")
    }

    private static func overrideNote(_ entry: Entry?) -> [String] {
        guard let override = entry?.cancelOverride else { return [] }
        return ["초과 취소: 이 키만 \(override ? "사용" : "사용 안 함")"]
    }

    private static func summary(_ settings: LongPressSettings) -> String {
        let limit = seconds(settings.cancellation)
        return "\(seconds(settings.recognition))부터 길게, "
            + (settings.cancellationEnabled ? "\(limit)부터 취소" : "초과 취소 사용 안 함(따로 켠 키는 \(limit)부터 취소)")
    }

    private static func name(of action: KeyAction, in board: Board) -> String {
        switch action {
        case .ha(let binding): "\(binding.entityID) \(binding.canTogglePower ? "전원 전환" : "상태 표시")"
        case .discord(let binding): "Discord \(binding.action.title)"
        case .obs(let output): output.singleTitle
        case .folder(let id): "‘\(BoardPlace.label(for: id, in: board))’ 폴더 열기"
        case .preset(let preset): "프리셋 ‘\(preset.item.title)’"
        case .previousPage: "이전 페이지"
        case .nextPage: "다음 페이지"
        case .local(let action): action.label
        case .quota(let binding): binding.target.refreshTitle
        case .multi(let id): board.multi(id).map { "다중 동작 · \($0.name)" } ?? "다중 동작"
        }
    }

    private static func range(_ start: Int, _ end: Int?) -> String {
        guard let end else { return "\(seconds(start)) 이상" }
        return start == 0 ? "\(seconds(end)) 미만" : "\(seconds(start)) 이상 \(seconds(end)) 미만"
    }

    private static func seconds(_ centiseconds: Int) -> String {
        String(format: "%.2f초", Double(centiseconds) / 100)
    }
}
