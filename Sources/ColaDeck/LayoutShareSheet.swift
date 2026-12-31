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
    let settings: BackupGeneral
    let epoch: UUID
    let origin: RestoreDestination?
    @Environment(\.dismiss) private var dismiss
    @State private var contents = Contents()
    @State private var mapping = RestoreHomeChoice()
    @State private var groups = Set<BackupGeneral.Group>()
    @State private var preview: LayoutSharePreview?
    /// The warnings for exactly this mapping. Nil until they were computed.
    @State private var plan: Plan?
    @State private var busy = false
    @State private var problem = ""

    /// What the sender chose to include.
    private struct Contents: Equatable {
        var address = true
        var settings = false
    }

    private struct Plan {
        let mapping: RestoreHomeChoice
        let summary: String
        let warnings: [String]
    }

    private struct PlanRequest: Equatable {
        let mapping: RestoreHomeChoice
        let isReady: Bool
    }

    private var permitted: Bool {
        coordinator.session() == .unlocked && epoch == coordinator.lockEpoch && model.layout == before
            && BackupGeneral(coordinator.defaults, grid: coordinator.grid) == settings
            && model.canAcceptBackup && model.diagnostic == nil && coordinator.available()
    }

    private var ready: Bool {
        preview != nil && (!mode.importing || plan?.mapping == mapping)
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(mode.importing ? "공유받은 페이지 추가" : "공유용 파일 저장").font(.title2.bold())
            if mode.importing {
                Text("확인한 동작을 포함해 기존 페이지 뒤에 추가합니다. 추가할 때 실행되는 동작은 없습니다. Discord·OBS·사용량은 이 Mac에서 연결한 서비스를 사용합니다. 모르는 파일은 취소하세요.")
            } else {
                Text("모든 페이지와 동작, 사용자 이미지를 공유합니다. 아래 이름, 앱·파일 위치, 웹 주소, HA 엔티티 ID와 이미지에 개인정보가 없는지 확인하세요. 이 파일에는 암호가 걸리지 않습니다.")
            }
            Form {
                if !mode.importing { choices }
                if let preview {
                    facts(preview)
                    if mode.importing {
                        if let home = coordinator.home {
                            RestoreHomePicker(home: home, sources: preview.sources, choice: $mapping,
                                              serverNumbers: preview.serverNumbers)
                        }
                        settingChoices(preview)
                    } else if let shared = preview.package.settings {
                        settingLines(shared)
                    }
                    warnings(preview)
                    images(preview)
                    section(mode.importing ? "추가할 내용" : "공개할 내용", preview.lines)
                    if !preview.package.lockDefinitions.isEmpty {
                        Section("원본의 잠금 설정") {
                            Text(mode.importing
                                 ? "참고용입니다. 잠금 권한은 하나도 켜지 않습니다. 필요한 키에서 직접 켜세요."
                                 : "받는 사람에게 참고용으로 보이며 잠금 권한은 전달하지 않습니다.").font(.caption)
                            rows(preview.package.lockDefinitions)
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
                    .buttonStyle(.borderedProminent).disabled(busy || !ready)
            }
        }
        .padding(18).frame(width: 640, height: 600)
        .interactiveDismissDisabled(busy)
        .task(id: contents) { await prepare() }
        .task(id: PlanRequest(mapping: mapping, isReady: preview != nil)) { await compare() }
        .task {
            while !Task.isCancelled {
                if coordinator.session() != .unlocked || epoch != coordinator.lockEpoch { dismiss(); return }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    // MARK: - Sections

    private var choices: some View {
        Section {
            if let origin {
                Toggle(isOn: content(\.address)) { Text(verbatim: "Home Assistant 주소 포함 · \(origin.address)") }
            }
            Toggle("일반 설정 포함", isOn: content(\.settings))
        }
    }

    /// A changed choice needs a new review.
    private func content(_ field: WritableKeyPath<Contents, Bool>) -> Binding<Bool> {
        Binding(get: { contents[keyPath: field] }, set: {
            guard contents[keyPath: field] != $0 else { return }
            preview = nil
            contents[keyPath: field] = $0
        })
    }

    private func facts(_ preview: LayoutSharePreview) -> some View {
        Section {
            if mode.importing, preview.layout.board.grid != before.grid {
                Text(before.grid == .mk2
                     ? "15번 키도 저장한 잠금 권한에 따라 잠금 중에 표시할 수 있게 됩니다. 가져온 뒤 권한을 확인하세요."
                     : "이 프로필은 15번 키를 잠금 중에 표시하지 않습니다. 잠금 해제 중에는 15키 기기에서 그대로 쓸 수 있습니다.")
                    .foregroundStyle(.orange)
            }
            if let address = preview.layout.address {
                let number = preview.layout.addressServer.flatMap { preview.serverNumbers[$0] }
                Text(verbatim: "Home Assistant \(number.map(String.init) ?? "") 주소 · \(address)").textSelection(.enabled)
                if mode.importing { Text("참고용 주소입니다. 이 주소로 연결하거나 로그인 정보를 보내지 않습니다.").font(.caption) }
            }
            Text("계정과 로그인 정보, 토큰, 잠금 권한은 제외됩니다. 홈 폴더 이름은 ‘~’로 바꾸고 이 Mac에 없는 기호 이름은 물음표로 바꿉니다.")
                .font(.caption)
        }
    }

    @ViewBuilder private func settingChoices(_ preview: LayoutSharePreview) -> some View {
        let available = preview.groups(for: before.grid)
        if let shared = preview.package.settings, !available.isEmpty {
            let next = shared.filled(from: settings)
            Section("일반 설정 · 선택한 항목만 적용") {
                ForEach(available, id: \.self) { group in
                    Toggle(isOn: Binding(get: { groups.contains(group) }, set: { include in
                        if include { groups.insert(group) } else { groups.remove(group) }
                    })) {
                        VStack(alignment: .leading) {
                            Text(group.rawValue)
                            Text(verbatim: "현재 \(settings.label(group)) → 공유 \(next.label(group))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if groups.contains(.startup) {
                    Text("시작 시 서비스 연결은 다음 앱 실행 때 이 Mac의 저장된 로그인을 사용합니다.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    private func settingLines(_ shared: SharedLayoutSettings) -> some View {
        let values = shared.filled(from: settings)
        return Section("공개할 일반 설정") {
            ForEach(BackupGeneral.Group.allCases.filter(shared.groups.contains), id: \.self) { group in
                LabeledContent(group.rawValue, value: values.label(group))
            }
        }
    }

    @ViewBuilder private func warnings(_ preview: LayoutSharePreview) -> some View {
        let lines = preview.package.warnings + (plan?.warnings ?? [])
        if !lines.isEmpty || plan != nil {
            Section("확인할 항목") {
                if let plan { Text(verbatim: plan.summary) }
                rows(lines).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private func images(_ preview: LayoutSharePreview) -> some View {
        let icons = preview.package.icons
        if !icons.isEmpty {
            Section("사용자 이미지 \(icons.count)개") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72))]) {
                    ForEach(icons.indices, id: \.self) { index in
                        if let bitmap = icons[index].bitmap {
                            Image(bitmap, scale: 1, label: Text("사용자 이미지 \(index + 1)"))
                                .resizable().scaledToFit().frame(width: 64, height: 64)
                        }
                    }
                }
            }
        }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        Section(title) { rows(lines) }
    }

    private func rows(_ lines: [String]) -> some View {
        ForEach(lines.indices, id: \.self) { index in
            Text(verbatim: lines[index]).textSelection(.enabled)
        }
    }

    // MARK: - Work

    private func prepare() async {
        let selected = contents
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
                result = try await LayoutSharePreview.export(before, destination: selected.address ? origin : nil,
                                                             settings: selected.settings ? settings : nil)
            }
            guard !Task.isCancelled, permitted else { return }
            preview = result
        } catch {
            if !Task.isCancelled { problem = "공유 형식과 배치 내용을 확인하세요. 개인 백업은 백업 목록에서 여세요." }
        }
    }

    /// Plans the same addition that `appendShared` makes, to show what it would change or leave open.
    private func compare() async {
        plan = nil
        guard mode.importing, let preview else { return }
        let mapping = mapping, before = before
        problem = ""
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try preview.append(to: before, home: mapping)
            }.value
            guard !Task.isCancelled else { return }
            plan = Plan(mapping: mapping, summary: result.summary, warnings: result.warnings)
        } catch {
            if !Task.isCancelled { problem = Self.text(error) ?? "현재 배치에 추가할 수 없습니다. 페이지와 폴더 수를 확인하세요." }
        }
    }

    private static func text(_ error: any Error) -> String? {
        (error as? BackupProblem)?.errorDescription ?? (error as? BoardStoreError)?.errorDescription
    }

    private func proceed() {
        guard permitted, ready, let preview else { problem = "배치나 설정이 바뀌었습니다. 창을 닫고 다시 확인하세요."; return }
        busy = true
        Task {
            defer { busy = false }
            do {
                switch mode {
                case .load(let url):
                    try await coordinator.appendShared(preview, url: url, before: before, model: model,
                                                       mapping: mapping, epoch: epoch, groups: groups, settings: settings)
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
                problem = Self.text(error)
                    ?? "처리할 수 없습니다. 저장할 때는 기존 파일과 다른 이름을 사용하세요."
            }
        }
    }
}
