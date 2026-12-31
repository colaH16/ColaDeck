import DeckCore
import SwiftUI

/// What helps to recognize a saved profile. Never contains titles, page names or actions.
struct ProfileSummary: Equatable {
    struct Contents: Equatable {
        let pages: Int
        let folders: Int
        /// Without the Back keys that every folder has.
        let keys: Int
        let updated: Date?
    }

    let name: String
    /// Nil while the profile is protected, because its board in memory is not the saved one.
    let contents: Contents?

    @MainActor
    init(_ model: EditorModel, updated: Date?) {
        name = model.profileName
        guard !model.isProtected, model.diagnostic == nil else {
            contents = nil
            return
        }
        let board = model.layout
        let keys = (board.pages + board.folderIDs).reduce(0) { count, panel in
            count + board.slots(panel).filter { $0 != nil && $0?.kind != .back }.count
        }
        contents = Contents(pages: board.pages.count, folders: board.folderIDs.count, keys: keys, updated: updated)
    }

    var details: String {
        guard let contents else { return "배치를 확인하지 못해 내용을 표시하지 않습니다. 열면 복구 방법을 볼 수 있습니다." }
        var parts = ["페이지 \(contents.pages)개"]
        if contents.folders > 0 { parts.append("폴더 \(contents.folders)개") }
        parts.append("키 \(contents.keys)개")
        if let updated = contents.updated {
            let style = Date.FormatStyle(date: .long, time: .shortened, locale: Locale(identifier: "ko_KR"))
            parts.append("마지막 수정 \(updated.formatted(style))")
        }
        return parts.joined(separator: " · ")
    }

    /// The date of the first of these files that exists. Reads no contents and follows no link.
    static func modificationDate(of files: [URL]) -> Date? {
        for file in files {
            guard let attributes = try? FileManager.default
                .attributesOfItem(atPath: file.path(percentEncoded: false)) else { continue }
            guard attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            return attributes[.modificationDate] as? Date
        }
        return nil
    }
}

/// Takes the place of the editor until one of several saved profiles is chosen for the first time.
struct FirstProfileChoice: View {
    @ObservedObject var workspace: EditorWorkspace

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text("편집할 프로필을 고르세요")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("저장된 프로필이 여러 개 있습니다. 한 번 고르면 다음부터는 마지막으로 고른 프로필을 엽니다. 고르는 것만으로는 저장된 배치나 기기 연결이 바뀌지 않습니다.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // No default button, so that Return never chooses by accident.
            ForEach(workspace.profiles, id: \.self) { id in
                FirstProfileRow(model: workspace.model(id), updated: workspace.savedDates[id]) { choose(id) }
            }
        }
        .frame(maxWidth: 480)
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .accessibilityIdentifier("editor.firstProfile")
    }

    private func choose(_ id: ProfileID) {
        guard !workspace.select(id) else { return }
        GridVoice.refuse("입력 중인 내용이나 열린 확인을 마친 뒤 프로필을 고르세요.")
    }
}

private struct FirstProfileRow: View {
    @ObservedObject var model: EditorModel
    let updated: Date?
    let onChoose: () -> Void

    var body: some View {
        let summary = ProfileSummary(model, updated: updated)
        Button(action: onChoose) {
            HStack(spacing: 12) {
                Image(systemName: summary.contents == nil ? "exclamationmark.triangle" : "square.stack.3d.up")
                    .font(.title2)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: summary.name).font(.headline)
                    Text(verbatim: summary.details)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("\(summary.name) 열기")
        .accessibilityValue(summary.details)
    }
}
