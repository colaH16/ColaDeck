import Accessibility
import SwiftUI

// AC-052

/// Tells VoiceOver the result of an action whose only other sign is a text elsewhere in the window.
@MainActor
enum Spoken {
    static func say(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }

    static func status(of model: EditorModel) { say(model.status.text) }
}
