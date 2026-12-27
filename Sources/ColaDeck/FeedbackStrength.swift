import Foundation

/// How strongly press feedback stands out on the keys. A preference of this Mac, not of the board.
enum FeedbackStrength: String, CaseIterable, Sendable, Codable {
    case subtle, standard, strong

    static let key = "feedbackStrength"
    /// Posted after a different strength was saved.
    static let changed = Notification.Name("ColaDeck.feedbackStrengthChanged")

    @MainActor static var current: FeedbackStrength { load(from: UserDefaults.standard) }

    var title: String {
        switch self {
        case .subtle: "약하게"
        case .standard: "기본"
        case .strong: "강하게"
        }
    }

    /// Missing or unknown values fall back to `.standard`.
    static func load(from defaults: UserDefaults) -> FeedbackStrength {
        defaults.string(forKey: key).flatMap(FeedbackStrength.init(rawValue:)) ?? .standard
    }

    /// Returns whether this was a real change. Only then is anything written and posted.
    @discardableResult
    func save(to defaults: UserDefaults, center: NotificationCenter) -> Bool {
        guard Self.load(from: defaults) != self else { return false }
        defaults.set(rawValue, forKey: Self.key)
        center.post(name: Self.changed, object: nil)
        return true
    }
}
