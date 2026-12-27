import DeckCore
import Foundation

/// Hands an already decided local action to the system. Each call sends at most once:
/// nothing here retries, repeats, or falls back to another action.
@MainActor
struct LocalDispatch {
    enum Outcome: Equatable {
        case sent, failed
        /// Not allowed right now, so the system was never asked.
        case ignored
    }

    typealias Send = @MainActor (LocalAction, _ onFailure: @escaping @MainActor () -> Void) -> Bool

    private let send: Send

    /// Tests replace `send`. The real one checks the current session again by itself.
    init(send: @escaping Send = { LocalExecutor().perform($0, onFailure: $1) }) {
        self.send = send
    }

    /// `onFailure` runs later if a sent action could not be opened after all.
    func run(_ action: LocalAction, screen: ConsoleSession,
             onFailure: @escaping @MainActor () -> Void = {}) -> Outcome {
        guard screen == .unlocked, action.isValid else { return .ignored }
        return send(action, onFailure) ? .sent : .failed
    }
}

/// The status text. A late result replaces only the text that its own request left there.
struct StatusLine {
    var text: String {
        didSet { request = nil }
    }
    /// The local request whose message, sent or failed, is shown now.
    private var request: UUID?

    init(_ text: String) { self.text = text }

    mutating func show(_ text: String, for request: UUID) {
        self.text = text
        self.request = request
    }

    mutating func update(_ request: UUID, with text: String) {
        guard self.request == request else { return }
        show(text, for: request)
    }

    /// A redraw of nothing but live values keeps the message of a local request, unless an image failed.
    mutating func showPage(_ text: String, valuesOnly: Bool, imageFailed: Bool) {
        if valuesOnly, !imageFailed, request != nil { return }
        self.text = imageFailed ? text + " · 이미지 오류" : text
    }
}
