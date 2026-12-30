import AppKit
import DeckCore
import Foundation

/// A summary of one failed board load, kept in memory only. It is built from fixed
/// identifiers and numbers, never from an error description, a path or stored values.
struct BoardDiagnostic: Identifiable, Equatable, Sendable {
    struct AppInfo: Equatable, Sendable {
        var version: String
        var build: String
        var system: String

        static var current: AppInfo {
            let info = Bundle.main.infoDictionary
            let os = ProcessInfo.processInfo.operatingSystemVersion
            return AppInfo(
                version: info?["CFBundleShortVersionString"] as? String ?? "확인 불가",
                build: info?["CFBundleVersion"] as? String ?? "확인 불가",
                system: "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            )
        }
    }

    static let targetVersion = 6

    /// Identifies the attempt inside the UI. It is not part of the summary.
    let id = UUID()
    let date: Date
    let zone: TimeZone
    let app: AppInfo
    let code: String
    let stage: String
    let sourceVersion: Int?
    let location: String?
    /// nil when the failure carried no information about a backup.
    let backupVerified: Bool?

    init(_ error: any Error, date: Date = Date(), zone: TimeZone = .current, app: AppInfo = .current) {
        self.date = date
        self.zone = zone
        self.app = app
        if let failure = error as? BoardMigrationFailure {
            code = Self.identifier(failure.code)
            stage = Self.identifier(failure.stage)
            sourceVersion = Self.version(failure.sourceVersion)
            location = failure.location.flatMap(Self.structural)
            backupVerified = failure.backupVerified
        } else {
            code = Self.genericCode(error)
            stage = "load"
            if case .unsupportedVersion(let value)? = error as? DeckError {
                sourceVersion = Self.version(value)
            } else {
                sourceVersion = nil
            }
            location = nil
            backupVerified = nil
        }
    }

    /// The exact text shown on screen and copied.
    var summary: String {
        let source = sourceVersion.map { "v\($0)" } ?? "확인 불가"
        let backup = switch backupVerified {
        case true?: "확인됨"
        case false?: "확인되지 않음"
        case nil: "확인 정보 없음"
        }
        return [
            "ColaDeck 배치 진단",
            "시각: \(timestamp)",
            "앱: \(app.version) (빌드 \(app.build))",
            "시스템: \(app.system)",
            "배치 버전: 원본 \(source) → 대상 v\(Self.targetVersion)",
            "단계: \(stage)",
            "코드: \(code)",
            "구조 위치: \(location ?? "확인 불가")",
            "원본 보존 여부: 확인 정보 없음",
            "원본 사본: \(backup)",
            "보호 조치: 이 배치의 모든 키 동작과 배치 저장 중지"
        ].joined(separator: "\n")
    }

    private var timestamp: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'xxx"
        return formatter.string(from: date)
    }

    // MARK: Filtering

    private static func genericCode(_ error: any Error) -> String {
        switch error {
        case let error as DeckError:
            switch error {
            case .unsupportedVersion: "unsupportedVersion"
            case .notAFileURL: "invalidLocation"
            default: "invalidContent"
            }
        case is BoardError, is HABindingError: "invalidContent"
        case let error as BoardStoreError:
            switch error {
            case .conflict: "conflict"
            case .unverifiedWrite: "unverified"
            case .notRegularFile: "notRegularFile"
            case .tooLarge: "tooLarge"
            }
        case is DecodingError: "damaged"
        case is POSIXError, is CocoaError: "ioFailed"
        default: "unknown"
        }
    }

    // The core promises fixed identifiers. Check anyway, since this text leaves the app by copy.
    private static func identifier(_ value: String) -> String {
        let safe = value.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."): true
            default: false
            }
        }
        guard safe, (1...48).contains(value.utf8.count), UUID(uuidString: value) == nil else { return "unknown" }
        return value
    }

    private static func version(_ value: Int?) -> Int? {
        value.flatMap { (0...999).contains($0) ? $0 : nil }
    }

    private static let structuralWords: Set<String> = [
        "board", "layout", "page", "pages", "pagesettings", "panel", "panels", "slot", "slots", "entry", "entries",
        "key", "keys", "folder", "multis", "steps", "preset", "presets", "action", "tile", "child", "index", "depth",
        "item", "presetpositions", "normal", "locked"
    ]
    private static let structuralMarks = Set<Character>("[]().,:/#-_> ")

    /// Accepts indices and structural words only, so a key name can never pass through.
    private static func structural(_ value: String) -> String? {
        let words = value.split { !$0.isLetter }.map { $0.lowercased() }
        let numbers = value.split { !$0.isNumber }
        guard value.count <= 64, !numbers.isEmpty,
              value.allSatisfy({ $0.isLetter || $0.isNumber || structuralMarks.contains($0) }),
              words.allSatisfy(structuralWords.contains),
              numbers.allSatisfy({ $0.count <= 3 }) else { return nil }
        return value
    }
}

/// Copies only when the user asks. Tests replace the pasteboard.
@MainActor
struct DiagnosticCopier {
    enum Outcome: Equatable {
        case copied, failed

        var text: String {
            switch self {
            case .copied: "복사했습니다."
            case .failed: "복사하지 못했습니다. 위 내용을 직접 선택한 뒤 ⌘C로 복사하세요."
            }
        }
    }

    let write: (String) -> Bool

    static let system = DiagnosticCopier { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    func copy(_ diagnostic: BoardDiagnostic) -> Outcome {
        write(diagnostic.summary) ? .copied : .failed
    }
}
