import DeckCore
import SwiftUI
import UniformTypeIdentifiers

enum LayoutShareMode: Identifiable {
    case save, load(URL)
    var id: String { importing ? "load" : "save" }
    var importing: Bool { if case .load = self { true } else { false } }
    static var type: UTType { UTType(filenameExtension: LayoutSharePreview.suffix) ?? .data }
}

struct LayoutShareSheet: View {
    @ObservedObject var coordinator: BackupCoordinator
    @ObservedObject var model: EditorModel
    let mode: LayoutShareMode
    let before: Board
    let epoch: UUID
    let origin: RestoreDestination?
    @Environment(\.dismiss) private var dismiss
    @State private var includeAddress = true
    @State private var mapping = RestoreHomeChoice()
    @State private var preview: LayoutSharePreview?
    @State private var busy = false
    @State private var problem = ""

    private var permitted: Bool {
        coordinator.session() == .unlocked && epoch == coordinator.lockEpoch && model.layout == before
            && model.canAcceptBackup && model.diagnostic == nil && coordinator.available()
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(mode.importing ? "공유받은 페이지 추가" : "공유용 파일 저장").font(.title2.bold())
            if mode.importing {
                Text("확인한 동작을 포함해 기존 페이지 뒤에 추가합니다. Discord·OBS는 이 Mac에서 연결한 서비스를 사용합니다. 모르는 파일은 취소하세요.")
            } else {
                Text("모든 페이지를 공유합니다. 아래 이름과 HA 엔티티 ID에 개인정보가 없는지 확인하세요. 이 파일에는 암호가 걸리지 않습니다.")
            }
            Form {
                Section {
                    if !mode.importing, let origin {
                        Toggle(isOn: Binding(get: { includeAddress }, set: {
                            preview = nil
                            includeAddress = $0
                        })) { Text(verbatim: "Home Assistant 주소 포함 · \(origin.address)") }
                        .disabled(busy)
                    }
                    if let preview {
                        if mode.importing, preview.layout.board.grid != before.grid {
                            Text(before.grid == .mk2
                                 ? "D200 보관함에 있는 15번은 MK.2에서 실제로 누를 수 있는 키가 됩니다."
                                 : "MK.2의 15번은 D200의 보관함에 들어가고 14번은 넓은 키 하나가 됩니다.")
                                .foregroundStyle(.orange)
                        }
                        if let address = preview.layout.address {
                            let number = preview.layout.addressServer.flatMap { preview.serverNumbers[$0] }
                            Text(verbatim: "Home Assistant \(number.map(String.init) ?? "") 주소 · \(address)").textSelection(.enabled)
                        }
                        Text("계정과 로그인 정보, 잠금 권한, 일반 설정, 앱·파일·웹 주소, 단축키 값, 사용자 이미지 및 지원하지 않는 다중 동작은 제외됩니다.")
                            .font(.caption)
                    }
                }
                if let preview {
                    if mode.importing, let home = coordinator.home {
                        RestoreHomePicker(home: home, sources: preview.sources, choice: $mapping,
                                          serverNumbers: preview.serverNumbers)
                    }
                    Section(mode.importing ? "추가할 내용" : "공개할 내용") {
                        ForEach(preview.lines.indices, id: \.self) { index in
                            Text(verbatim: preview.lines[index]).textSelection(.enabled)
                        }
                    }
                } else if problem.isEmpty { ProgressView() }
            }
            .disabled(busy)
            .formStyle(.grouped)
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(mode.importing ? "동의하고 페이지 추가" : "확인 후 저장…") { proceed() }
                    .buttonStyle(.borderedProminent).disabled(busy || preview == nil)
            }
        }
        .padding(18).frame(width: 640, height: 540)
        .interactiveDismissDisabled(busy)
        .task(id: includeAddress) { await prepare() }
        .task {
            while !Task.isCancelled {
                if coordinator.session() != .unlocked || epoch != coordinator.lockEpoch { dismiss(); return }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func prepare() async {
        let selected = includeAddress ? origin : nil
        problem = ""
        do {
            guard permitted else { throw BackupProblem.changed }
            let result: LayoutSharePreview
            switch mode {
            case .load(let url):
                result = try await BackupArchive.boundedRead { [before] in
                    try LayoutSharePreview(LayoutSharePreview.read(url), target: before.grid)
                }
            case .save:
                result = try await LayoutSharePreview.export(before, destination: selected)
            }
            guard !Task.isCancelled, permitted else { return }
            preview = result
        } catch {
            if !Task.isCancelled { problem = "공유 형식과 배치 내용을 확인하세요. 개인 백업은 백업 목록에서 여세요." }
        }
    }

    private func proceed() {
        guard permitted, let preview else { problem = "배치가 바뀌었습니다. 창을 닫고 다시 확인하세요."; return }
        busy = true
        Task {
            defer { busy = false }
            do {
                switch mode {
                case .load(let url):
                    try await coordinator.appendShared(preview, url: url, before: before, model: model,
                                                       mapping: mapping, epoch: epoch)
                case .save:
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [LayoutShareMode.type]
                    panel.nameFieldStringValue = "ColaDeck." + LayoutSharePreview.suffix
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    guard permitted, url.pathExtension.lowercased() == LayoutSharePreview.suffix,
                          preview.layout.address == nil || (origin != nil && coordinator.home?.restoreDestination == origin)
                    else { throw BackupProblem.changed }
                    try await Task.detached {
                        try BackupDirectory(url.deletingLastPathComponent()).write(preview.bytes, name: url.lastPathComponent)
                    }.value
                }
                dismiss()
            } catch {
                problem = (error as? BackupProblem)?.errorDescription
                    ?? "처리할 수 없습니다. 저장할 때는 기존 파일과 다른 이름을 사용하세요."
            }
        }
    }
}
