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
        .onChange(of: messageText) {
            if let messageText { AccessibilityNotification.Announcement(messageText).post() }
        }
    }

    private static let staleText = "배치가 바뀌었습니다. 승인할 동작을 다시 확인하세요."

    private var messageText: String? {
        session.blocker ?? (session.isStale ? Self.staleText : session.notice?.text)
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
            if let review = session.review { totals(review.preview.totals(approved: session.approved)) }
            HStack(spacing: 10) {
                if !session.isChoosing {
                    Button("다른 프로필 선택") { session.chooseAnother() }
                }
                Spacer(minLength: 12)
                if session.isChecking {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("원본과 대상 확인 중…").font(.callout).foregroundStyle(.secondary)
                }
                Button("취소", role: .cancel) {
                    // The sheet disappears later, and nothing may be saved until then.
                    session.close()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if session.review != nil {
                    Button("새 페이지로 가져오기") { session.apply() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("원본을 다시 확인한 뒤 가져옵니다. (⌘↩)")
                        .disabled(!session.canApply)
                }
            }
        }
        .padding(14)
    }

    private func totals(_ totals: ElgatoPreview.Totals) -> some View {
        Text(verbatim: "적용하면 새 페이지 \(totals.pages)개 · 새 폴더 \(totals.folders)개 · "
            + "연결할 키 \(totals.linked)개 · 비활성 키 \(totals.disabled)개")
            .font(.callout.monospacedDigit())
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var message: some View {
        if let blocker = session.blocker {
            label(blocker, "exclamationmark.triangle.fill", .orange)
        } else if session.isStale {
            HStack {
                label(Self.staleText, "exclamationmark.triangle.fill", .orange)
                Button("다시 확인") { session.reviewAgain() }.controlSize(.small)
            }
        } else if let notice = session.notice {
            if notice.kind == .failure {
                label(notice.text, "xmark.octagon.fill", .red)
            } else {
                label(notice.text, "exclamationmark.triangle.fill", .orange)
            }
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
        let rows = preview.rows(in: session.filter)
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 8) {
                summary.padding(.bottom, 8)
                if rows.isEmpty {
                    Text(preview.rows.isEmpty ? "가져올 키가 없습니다." : "이 필터에 해당하는 키가 없습니다.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    ElgatoRow(row: row, isApproved: Binding(
                        get: { session.approved.contains(row.id) },
                        set: { session.setApproved($0, row: row.id) }
                    ))
                    .disabled(session.isChecking)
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
            VStack(alignment: .leading, spacing: 6) {
                Label("가져올 동작을 확인하세요", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                Text("‘확인 필요’ 키는 승인한 경우에만 동작을 연결합니다. 나머지는 원래 자리에 표시만 남깁니다. 가져오는 동안에는 아무 동작도 실행하지 않습니다.")
                Text("끝에 새 페이지를 추가하고 같은 이름의 폴더도 따로 복사합니다. 새 페이지는 잠금 중 페이지 이동에서 제외됩니다. 잠금 중 사용하려면 키의 잠금 중 표시를 허용한 뒤 페이지 관리에서 해당 페이지를 켜세요.")
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            Picker("보기", selection: $session.filter) {
                ForEach(ElgatoPreview.Filter.allCases, id: \.self) { filter in
                    Text(verbatim: "\(filter.title) \(preview.rows(in: filter).count)").tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityHint("목록만 바꿉니다. 승인과 가져올 범위는 그대로입니다.")
            HStack {
                Text("필터는 목록만 바꿉니다. 승인과 가져올 범위는 그대로입니다.")
                Spacer(minLength: 8)
                if !preview.approvable.isEmpty {
                    Text(verbatim: "승인함 \(session.approved.count)/\(preview.approvable.count)").monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct ElgatoRow: View {
    let row: ElgatoPreview.Row
    @Binding var isApproved: Bool

    private var title: String { row.title.isEmpty ? "이름 없는 키" : row.title }
    private var isLinked: Bool { row.status == .ready || (row.canApprove && isApproved) }

    /// Read with the checkbox, so approving never depends on having heard the rest of the row.
    private var approvalHint: String {
        var parts = ["승인하면: \(row.after)"]
        if !row.difference.isEmpty { parts.append("차이: \(row.difference)") }
        if !row.missing.isEmpty { parts.append("누락: \(row.missing)") }
        return parts.joined(separator: " ")
    }

    @ViewBuilder private func line(_ name: String, _ text: String, isWarning: Bool = false) -> some View {
        if !text.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: name)
                    .foregroundStyle(isWarning ? Color.orange : Color.secondary)
                    .frame(width: 64, alignment: .leading)
                Text(verbatim: text).textSelection(.enabled)
            }
            .font(.callout)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(name): \(text)"))
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: row.status.symbol)
                .foregroundStyle(row.status.color)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).fontWeight(.medium)
                Text(verbatim: "\(row.location) · \(row.status.title) · \(isLinked ? "연결" : "비활성")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                line("원본", row.before)
                line(row.canApprove && !isApproved ? "승인하면" : "가져온 뒤", row.after)
                line("차이", row.difference, isWarning: true)
                line("누락", row.missing, isWarning: true)
                if row.canApprove {
                    Toggle(row.appTarget == nil ? "이 동작 승인" : "이 앱과 동작 승인", isOn: $isApproved)
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(Text(verbatim: "\(row.location), \(title) 동작 승인"))
                        .accessibilityHint(Text(verbatim: approvalHint))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(row.location), \(title)"))
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
    }
}

private extension ElgatoPreview.Filter {
    var title: String {
        switch self {
        case .all: "전체"
        case .review: "확인 필요"
        case .changed: "차이·누락"
        case .unsupported: "지원 안 함"
        }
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
