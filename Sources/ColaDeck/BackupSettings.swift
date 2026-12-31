import DeckCore
import SwiftUI
import UniformTypeIdentifiers

struct BackupSettings<Facts: View>: View {
    @ObservedObject var coordinator: BackupCoordinator
    @ObservedObject var model: EditorModel
    let session: EditorSession
    let facts: Facts
    @State private var draft = BackupOptions()
    @State private var secret = ""
    @State private var confirmation = ""
    @State private var problem: String?
    @State private var browser = false
    @State private var sharing: ShareRequest?

    private struct ShareRequest: Identifiable {
        let id = UUID()
        let mode: LayoutShareMode
        let before: Board
        let settings: BackupGeneral
        let epoch: UUID
        let origin: RestoreDestination?
    }

    private func startShare(_ mode: LayoutShareMode) {
        guard !blocked, !busy, model.canAcceptBackup, model.diagnostic == nil,
              coordinator.session() == .unlocked else { return }
        let board = model.layout
        let source = coordinator.home?.restoreDestination.flatMap {
            board.restoreHomeSources[$0.id] == nil ? nil : $0
        }
        sharing = ShareRequest(mode: mode, before: board,
                               settings: BackupGeneral(coordinator.defaults, grid: coordinator.grid),
                               epoch: coordinator.lockEpoch, origin: source)
    }

    private var shareSection: some View {
        Section("배치 공유") {
            HStack {
                Button("공유용 파일 저장…") { startShare(.save) }
                Button("공유 파일에서 페이지 추가…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [LayoutShareMode.type]
                    if panel.runModal() == .OK, let url = panel.url { startShare(.load(url)) }
                }
            }
            .disabled(blocked || busy || !model.canAcceptBackup || model.diagnostic != nil)
            Text("다른 사람에게는 개인 백업 대신 공개할 내용을 확인한 공유용 파일을 보내세요. 모든 동작과 사용자 이미지가 들어가며 로그인 정보와 잠금 권한은 포함되지 않습니다.").font(.caption)
        }
    }
    @State private var confirmPlain = false
    @State private var confirmDiscard = false
    @State private var confirmTiming = false
    @State private var unlocked = false

    private var busy: Bool { coordinator.working || coordinator.restoring }
    private var edited: Bool { draft != coordinator.options || !secret.isEmpty }
    private var blocked: Bool { model.needsReview || session.isUnfinished(in: model) }
    private var folderName: String { draft.folder?.path(percentEncoded: false) ?? "선택 안 함" }

    var body: some View {
        Form {
            if unlocked {
                Section {
                    LabeledContent("백업 및 복원할 프로필", value: coordinator.profileLabel)
                    Text("백업 목록과 백업 설정은 프로필마다 따로 보관합니다. 복원하면 이 프로필을 사용하는 모든 기기에 적용됩니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                overview
                if blocked { unsaved }
                shareSection
                preferences
                folder
                if draft.folder != nil || coordinator.options.remember { protection }
                Section {
                    if let problem { Text(problem).foregroundStyle(.orange) }
                    HStack {
                        Button("변경 취소") { reset() }
                        Spacer()
                        Button("백업 설정 적용") {
                            if draft.folder != nil && !draft.encrypted { confirmPlain = true }
                            else { apply() }
                        }
                        .buttonStyle(.borderedProminent)
                    }.disabled(!edited || busy)
                }
            } else {
                Section { Label("잠금을 해제한 뒤 백업을 확인하세요.", systemImage: "lock") }
            }
            facts
        }
        .formStyle(.grouped)
        .alert("암호 없이 지정 폴더에 저장할까요?", isPresented: $confirmPlain) {
            Button("취소", role: .cancel) {}
            Button("암호 없이 저장", role: .destructive) { apply() }
        } message: {
            Text("이 폴더를 읽을 수 있는 사람에게 키 이름, 파일 경로와 웹 주소가 노출될 수 있습니다.")
        }
        .sheet(item: $sharing) { request in
            LayoutShareSheet(coordinator: coordinator, model: model, mode: request.mode, before: request.before,
                             settings: request.settings, epoch: request.epoch, origin: request.origin)
        }
        .sheet(isPresented: $browser) {
            BackupBrowser(coordinator: coordinator, model: model)
        }
        .task {
            reset()
            unlocked = coordinator.session() == .unlocked
            var epoch = coordinator.lockEpoch
            await coordinator.refresh()
            while !Task.isCancelled {
                let active = coordinator.session() == .unlocked
                // The epoch also tells of a lock that ended between two checks.
                if (unlocked && !active) || epoch != coordinator.lockEpoch { reset(); browser = false }
                epoch = coordinator.lockEpoch
                unlocked = active
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private var overview: some View {
        Section(model.diagnostic == nil ? "백업 및 복원" : "손상된 배치 복구") {
            if model.diagnostic != nil {
                Label("키 실행과 일반 저장이 중지되었습니다. 백업을 골라 복구할 범위를 확인하세요.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let status = coordinator.status {
                LabeledContent("이 Mac · \(status.entries.count)개", value: Self.size(status.localBytes))
                LabeledContent("마지막 로컬 사본", value: Self.time(status.newest?.date))
                if coordinator.options.folder != nil {
                    LabeledContent("지정 폴더 · 이 Mac의 기록", value: Self.size(status.folderBytes))
                    LabeledContent("마지막 폴더 저장", value: Self.time(status.lastExport))
                    if let folder = coordinator.options.folder, coordinator.exporting.contains(folder) {
                        Label("지정 폴더에 저장 중 · 연결을 해제해도 시작된 전송은 완료될 수 있습니다.", systemImage: "arrow.up.circle")
                            .font(.caption)
                    }
                    if status.pending > 0 { Text("폴더에 저장 대기 중 · \(status.pending)개") }
                    if status.missed > 0 {
                        Text("보관 기한을 지나 보내지 못한 사본 \(status.missed)개 · \(Self.time(status.firstMissed)) ~ \(Self.time(status.lastMissed))")
                            .foregroundStyle(.orange)
                    }
                }
            }
            if let failure = coordinator.localFailure { Text(failure).foregroundStyle(.orange) }
            if let failure = coordinator.exportFailure { Text(failure).foregroundStyle(.orange) }
            if let message = coordinator.message { Text(message).foregroundStyle(.secondary) }
            HStack {
                Button("지금 백업") {
                    Task { await perform { try await coordinator.manual(model) } }
                }.disabled(model.isProtected)
                Button(model.diagnostic == nil ? "백업 목록 및 복원…" : "백업에서 복구…") { browser = true }
                    .disabled(blocked || (!model.canAcceptBackup && model.diagnostic == nil))
                if coordinator.failed || (coordinator.status?.pending ?? 0) > 0 {
                    Button("다시 시도") { Task { await coordinator.retry(password: secret) } }
                        .disabled(draft != coordinator.options || secret != confirmation)
                }
                if busy { ProgressView().controlSize(.small) }
            }.disabled(busy)
            Text("지금 백업은 ‘\(coordinator.profileLabel)’ 프로필의 저장된 배치와 적용한 설정을 사용합니다. 수동 사본은 자동으로 삭제하지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var unsaved: some View {
        Section("편집 중인 내용") {
            Text("복원 전에 저장하지 않은 입력을 확인하세요. 창을 닫으면 그대로 유지됩니다.")
            HStack {
                Button("모두 저장") { handle(model.saveEverything()) }
                    .disabled(model.saveAllBlock != nil || session.isUnfinished(in: model))
                Button("입력 버리기…", role: .destructive) { confirmDiscard = true }
            }
        }
        .alert("저장하지 않은 입력을 모두 버릴까요?", isPresented: $confirmDiscard) {
            Button("취소", role: .cancel) {}
            Button("버리기", role: .destructive) {
                guard coordinator.session() == .unlocked else { return }
                session.cancelSelection(in: model)
                model.reload()
            }
        } message: { Text("저장된 배치를 다시 읽습니다. 버린 입력과 실행 취소 기록은 복원할 수 없습니다.") }
        .alert("누르기 시간을 변경할까요?", isPresented: $confirmTiming) {
            Button("취소", role: .cancel) { model.cancelTimingChange() }
            Button("변경하고 저장") { handle(model.acceptTiming()) }
        } message: { Text(model.timingComparison ?? "") }
    }

    private var preferences: some View {
        Section("자동 백업") {
            Toggle("저장할 때마다 이 Mac에 백업", isOn: $draft.automatic)
            Text("모두 저장은 한 건으로 남깁니다. 실행 취소는 키별로 할 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            retention(count: $draft.count, days: $draft.days)
        }
    }

    @ViewBuilder private func retention(count: Binding<Int>, days: Binding<Int>) -> some View {
        setting("최근 사본", value: count, unit: "개", range: 1...500)
        setting("날짜별 마지막 사본", value: days, unit: "일", range: 0...365)
    }

    private func setting(_ label: String, value: Binding<Int>, unit: String, range: ClosedRange<Int>) -> some View {
        let amount = "\(value.wrappedValue)\(unit)"
        return LabeledContent(label) {
            HStack(spacing: 6) {
                Text(amount).monospacedDigit().accessibilityHidden(true)
                Stepper(label, value: value, in: range)
                    .labelsHidden()
                    .accessibilityValue(amount)
            }.fixedSize()
        }
    }

    private var folder: some View {
        Section("추가 백업 위치") {
            Text("개인 백업은 다른 사람에게 전달하지 마세요. 암호화해도 저장 폴더 이름에 Mac 이름과 이 프로필의 고정 표시(\(coordinator.grid.backupName))가 들어갑니다. 고정 표시는 연결한 기기와 관계없으며 프로필 이름은 들어가지 않습니다.").font(.caption)
            Text(folderName).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            HStack {
                Button("폴더 선택…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        draft.folder = url.resolvingSymlinksInPath()
                    }
                }
                if draft.folder != nil {
                    Button("연결 해제") { draft.folder = nil }
                }
            }.disabled(busy)
            if draft.folder != nil {
                setting("폴더에 저장할 간격", value: $draft.interval, unit: "분", range: 1...120)
                retention(count: $draft.externalCount, days: $draft.externalDays)
            }
            Text("iCloud Drive나 OneDrive를 사용할 수 있습니다. 자동 백업은 같은 폴더의 icons와 함께 보관하세요. 파일 하나만 옮길 때는 ‘지금 백업’을 사용하세요. 폴더에 기록한 뒤의 업로드 상태는 동기화 앱에서 확인하세요. 위치를 바꾸면 이전 폴더의 대기 사본은 그 위치를 다시 선택할 때 보냅니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var protection: some View {
        Section("지정 폴더의 사본 보호") {
            Toggle("백업 암호 사용 (권장)", isOn: $draft.encrypted)
            if draft.encrypted || coordinator.status?.requiresPassword == true {
                SecureField("백업 암호", text: $secret, prompt: Text("저장된 암호 유지 시 비워 두세요"))
                    .onChange(of: secret) { if secret.isEmpty { confirmation = "" } }
                if !secret.isEmpty { SecureField("암호 확인", text: $confirmation) }
                Toggle("이 Mac의 키체인에 암호 저장", isOn: $draft.remember)
                Text("암호를 잊으면 복원할 수 없습니다. 이전 사본에는 당시 암호가 필요합니다. 기억하지 않으면 잠금 후 다시 입력해야 합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !draft.encrypted {
                Text("키 이름, 파일 경로와 웹 주소가 보호되지 않습니다.").foregroundStyle(.orange)
            }
            if coordinator.options.remember {
                if draft.remember {
                    Button("키체인 암호 삭제 예약") { draft.remember = false; secret = ""; confirmation = "" }
                } else {
                    Text("설정을 적용하면 키체인 암호가 삭제됩니다. 이전 백업의 암호를 따로 보관하세요.").foregroundStyle(.orange)
                }
            }
        }
    }

    private func handle(_ result: SaveAllOutcome) {
        switch result {
        case .needsTiming: confirmTiming = true
        case .failed(let reason): problem = reason
        case .saved: problem = nil
        }
    }

    private func reset() { draft = coordinator.options; secret = ""; confirmation = ""; problem = nil }

    private func apply() {
        if !secret.isEmpty && confirmation != secret { problem = "두 암호가 서로 다릅니다."; return }
        Task {
            await perform {
                try await coordinator.configure(draft, password: secret)
                reset()
            }
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        do { problem = nil; try await action() }
        catch { problem = error.localizedDescription }
    }

    static func time(_ date: Date?) -> String { date?.formatted(date: .abbreviated, time: .shortened) ?? "아직 없음" }
    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
