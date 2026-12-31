import DeckCore
import Foundation

extension DeckGrid {
    /// The fixed number of a profile. Never a name chosen by the user.
    var backupSlotName: String { self == .mk2 ? "프로필 1" : "프로필 2" }
}

/// Where a backup came from, as far as this Mac can prove it.
enum BackupSource: Equatable {
    /// The label of a profile whose own catalog lists the backup.
    case profile(String)
    /// Anything else. The slot stored in such a file says nothing about a profile here.
    case file(String)

    var label: String {
        switch self {
        case .profile(let name): "‘\(name)’ 프로필의 백업"
        case .file(let name): "파일 ‘\(name)’"
        }
    }
}

/// What a restore reads and what it changes, in the same words everywhere.
struct BackupRoute: Equatable {
    var source: BackupSource?
    let target: String

    var targetLabel: String { "‘\(target)’ 프로필" }

    var text: String {
        guard let source else { return "복원 대상 · " + targetLabel }
        return source.label + " → " + targetLabel
    }

    var sharedNote: String {
        "\(targetLabel)을 사용하는 모든 기기에 적용됩니다. 기기마다 선택한 프로필은 바뀌지 않습니다."
    }

    /// Nil if the backup has the same kind of storage as the target.
    static func fifteenthKeyNote(from source: DeckGrid, to target: DeckGrid) -> String? {
        guard source != target else { return nil }
        return switch target {
        case .d200: "15번 키도 함께 보관합니다. 키가 14개인 기기와 잠금 화면에는 15번 키가 표시되지 않습니다."
        case .mk2: "15번 키도 함께 복원합니다. 잠금 중에도 표시할 수 있는 키가 되므로 잠금 권한을 확인하세요."
        }
    }

    func question(for preview: RestorePreview?) -> String {
        guard let preview, preview.changesBoard else { return "이 Mac의 설정을 바꿀까요?" }
        return preview.repair == nil ? "\(targetLabel)에 복원할까요?" : "\(targetLabel)을 복구할까요?"
    }

    /// Everything to know before the final confirmation.
    func confirmation(for preview: RestorePreview) -> String {
        var lines = [text, preview.summary, preview.outcomeSummary].filter { !$0.isEmpty }
        if preview.changesBoard { lines.append(sharedNote) }
        lines.append(preview.repair == nil ? "먼저 이 프로필의 현재 배치를 보호 사본으로 보관합니다."
            : "손상 원본을 보관하고 확인한 범위만 복구합니다.")
        if preview.repair == nil, !preview.confirmationDetails.isEmpty {
            lines.append("다음 설정은 프로필과 관계없이 이 Mac에 적용됩니다." + preview.confirmationDetails)
        }
        return lines.joined(separator: "\n")
    }
}

extension RestorePreview {
    /// False if only settings of this Mac change.
    var changesBoard: Bool { repair != nil || before.board != after.board }
}

extension BackupCoordinator {
    /// The current name of a profile. Two profiles with the same name also show their numbers.
    func label(of id: DeckGrid) -> String {
        let name = profileName(id)
        let isShared = DeckGrid.allCases.contains { $0 != id && profileName($0) == name }
        return isShared ? "\(name) (\(id.backupSlotName))" : name
    }

    var profileLabel: String { label(of: grid) }

    /// Before the file is read, only an entry of a catalog names a profile. Afterwards, only a receipt does.
    func source(of url: URL, file: BackupRead?) -> BackupSource {
        if let file {
            if file.trusted { return .profile(label(of: file.payload.board.grid)) }
        } else {
            for owner in [self, peer].compactMap({ $0 })
            where owner.status?.entries.contains(where: { $0.url == url }) == true {
                return .profile(label(of: owner.grid))
            }
        }
        return .file(BackupOrigin.sanitized(url.lastPathComponent))
    }

    func route(from url: URL?, file: BackupRead?) -> BackupRoute {
        BackupRoute(source: url.map { source(of: $0, file: file) }, target: profileLabel)
    }
}
