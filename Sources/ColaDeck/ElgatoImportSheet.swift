import Accessibility
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Imports an Elgato profile as new pages, after a review of every key.
@MainActor
struct ElgatoImportSheet: View {
    @ObservedObject var model: EditorModel
    @StateObject private var session: ElgatoSession
    @Environment(\.dismiss) private var dismiss

    init(model: EditorModel) {
        self.model = model
        _session = StateObject(wrappedValue: ElgatoSession(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Elgato 설정 가져오기")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                .padding(.bottom, 12)
            Divider()
            switch session.phase {
            case .choosing: ElgatoChooser(session: session)
            case .reading(let name): reading(name)
            case .review(let review): ElgatoReview(session: session, review: review)
            }
            Divider()
            footer
        }
        .frame(width: 600, height: height)
        .onAppear { session.loadProfiles() }
        .onDisappear { session.close() }
        .onChange(of: session.isFinished) { if session.isFinished { dismiss() } }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
    }

    /// Keeps the footer on small screens. Everything else scrolls.
    private var height: CGFloat {
        min(640, max(360, (NSScreen.main?.visibleFrame.height ?? 740) - 100))
    }

    private func reading(_ name: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(verbatim: "‘\(name)’ 읽는 중…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            message
            HStack(spacing: 10) {
                if !session.isChoosing {
                    Button("다른 프로필 선택") { session.chooseAnother() }
                }
                Spacer(minLength: 12)
                Button("취소", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if session.review != nil {
                    Button("새 페이지로 가져오기") { session.apply() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!session.canApply)
                }
            }
        }
        .padding(14)
    }

    @ViewBuilder private var message: some View {
        if let blocker = session.blocker {
            label(blocker, "exclamationmark.triangle.fill", .orange)
        } else if session.isStale {
            HStack {
                label("배치가 바뀌었습니다. 승인할 동작을 다시 확인하세요.", "exclamationmark.triangle.fill", .orange)
                Button("다시 확인") { session.reviewAgain() }.controlSize(.small)
            }
        } else if let notice = session.notice {
            label(notice.text, "xmark.octagon.fill", notice.kind == .failure ? .red : .orange)
        }
    }

    private func label(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
            .font(.callout)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Choosing

private struct ElgatoChooser: View {
    @ObservedObject var session: ElgatoSession

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                Text("가져올 프로필을 고르면 먼저 내용을 보여 드립니다. 확인하고 적용하기 전에는 아무것도 저장하거나 실행하지 않습니다.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("이 Mac의 프로필").font(.headline)
                    if session.isListing { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("새로 고침") { session.loadProfiles() }
                        .controlSize(.small)
                        .disabled(session.isListing)
                }
                profiles
                Divider()
                Text("다른 위치에서 선택").font(.headline)
                HStack {
                    Button("내보낸 파일 선택…") { pick(folder: false) }
                        .help("Elgato 앱에서 내보낸 .streamDeckProfile 파일을 선택합니다.")
                    Button("프로필 폴더 선택…") { pick(folder: true) }
                        .help("manifest.json이 들어 있는 프로필 폴더를 선택합니다.")
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var profiles: some View {
        if let failure = session.listFailure {
            Text(verbatim: failure)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if session.profiles.isEmpty {
            Text(session.isListing ? "프로필을 찾는 중…" : "찾은 프로필이 없습니다. 내보낸 파일이나 폴더를 선택하세요.")
                .foregroundStyle(.secondary)
        } else {
            LazyVStack(spacing: 6) {
                ForEach(session.profiles) { profile in
                    Button { session.open(profile.url, name: profile.name) } label: {
                        HStack {
                            Image(systemName: "square.grid.3x3").accessibilityHidden(true)
                            Text(verbatim: profile.name).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func pick(folder: Bool) {
        guard session.isChoosing else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.allowsMultipleSelection = false
        // With the Elgato app installed, profile folders may look like single files.
        panel.treatsFilePackagesAsDirectories = folder
        panel.prompt = "선택"
        panel.message = folder ? "Elgato 프로필 폴더를 선택하세요." : "내보낸 .streamDeckProfile 파일을 선택하세요."
        if !folder { panel.allowedContentTypes = Self.exportTypes }
        guard panel.runModal() == .OK, let url = panel.url, session.isChoosing else { return }
        let name = ElgatoText.name(url.deletingPathExtension().lastPathComponent) ?? "선택한 프로필"
        session.open(url, name: name)
    }

    /// The type declared by the Elgato app, if any, and the one macOS makes up without it.
    private static var exportTypes: [UTType] {
        let name = "streamDeckProfile"
        let declared = UTType.types(tag: name, tagClass: .filenameExtension, conformingTo: nil)
        return Array(Set(declared + [UTType(filenameExtension: name)].compactMap { $0 }))
    }
}

// MARK: - Reviewing

private struct ElgatoReview: View {
    @ObservedObject var session: ElgatoSession
    let review: ElgatoSession.Review

    private var preview: ElgatoPreview { review.preview }

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 8) {
                summary.padding(.bottom, 8)
                if preview.rows.isEmpty {
                    Text("가져올 키가 없습니다.").foregroundStyle(.secondary)
                }
                ForEach(preview.rows) { row in
                    ElgatoRow(row: row, isApproved: Binding(
                        get: { session.approved.contains(row.id) },
                        set: { session.setApproved($0, row: row.id) }
                    ))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: review.name).font(.headline).lineLimit(2)
            Text(verbatim: "새 페이지 \(preview.pageCount)개 · 새 폴더 \(preview.folderCount)개 · 키 \(preview.rows.count)개")
            HStack(spacing: 14) {
                ForEach(ElgatoPreview.Status.allCases, id: \.self) { status in
                    Label { Text(verbatim: "\(status.title) \(preview.count(status))") } icon: {
                        Image(systemName: status.symbol)
                    }
                    .foregroundStyle(status.color)
                }
            }
            .font(.callout)
            VStack(alignment: .leading, spacing: 6) {
                Label("가져올 동작을 확인하세요", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                Text("‘확인 필요’ 키는 승인한 경우에만 동작을 연결합니다. 나머지는 원래 자리에 표시만 남깁니다. 가져오는 동안에는 아무 동작도 실행하지 않습니다.")
                Text("끝에 새 페이지를 추가하고 같은 이름의 폴더도 따로 복사합니다. 잠금 중 기존 이전·다음 키로 새 페이지에 가면 가져온 키가 모두 숨겨집니다. 이때는 잠금을 풀어야 돌아올 수 있습니다.")
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            if !preview.approvable.isEmpty {
                Text(verbatim: "승인함 \(session.approved.count)/\(preview.approvable.count)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ElgatoRow: View {
    let row: ElgatoPreview.Row
    @Binding var isApproved: Bool

    private var title: String { row.title.isEmpty ? "이름 없는 키" : row.title }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: row.status.symbol)
                .foregroundStyle(row.status.color)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).fontWeight(.medium)
                Text(verbatim: "\(row.location) · \(row.status.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !row.detail.isEmpty {
                    Text(verbatim: row.detail).font(.callout)
                }
                if row.canApprove {
                    Toggle("이 동작 승인", isOn: $isApproved)
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(Text(verbatim: "\(row.location), \(title) 동작 승인"))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
    }
}

private extension ElgatoPreview.Status {
    var title: String {
        switch self {
        case .ready: "가져올 수 있음"
        case .review: "확인 필요"
        case .unsupported: "지원 안 함"
        }
    }

    var symbol: String {
        switch self {
        case .ready: "checkmark.circle.fill"
        case .review: "questionmark.circle.fill"
        case .unsupported: "nosign"
        }
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .review: .orange
        case .unsupported: .secondary
        }
    }
}
