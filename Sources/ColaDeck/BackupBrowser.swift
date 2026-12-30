import DeckCore
import SwiftUI
import UniformTypeIdentifiers

/// The left side selects one immutable snapshot. The right side never edits the live board.
struct BackupBrowser: View {
    @ObservedObject var coordinator: BackupCoordinator
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var otherHistory = false
    @State private var peerEntries: [BackupEntry] = []
    @State private var url: URL?
    @State private var file: BackupRead?
    @State private var password = ""
    @State private var requestPassword = false
    @State private var choice = RestoreOptions()
    @State private var homeSources: [UUID: Set<String>] = [:]
    @State private var source: BoardRepair.Source?
    @State private var full = false
    @State private var acceptImpact = false
    @State private var preview: RestorePreview?
    @State private var warning: String?
    /// The backup cannot replace this layout safely, but its pages can still be added.
    @State private var conflict = false
    @State private var busy = false
    @State private var applying = false
    @State private var confirming = false
    @State private var revision = UUID()
    @State private var inspected = UUID()
    @State private var preferencePlans: [BackupPreferenceRepair] = []
    @State private var chosenSetting: BackupPreferenceRepair?
    private var route: String {
        let target = coordinator.grid.backupName
        guard let file else { return "복원 대상 · " + target }
        return file.payload.board.grid.backupName + " → " + target
    }
    private var repairing: Bool { model.diagnostic != nil }
    private var enabled: Bool {
        if let repair = preview?.repair {
            if repair.isFull && !full { return false }
            if repair.requiresExpandedConsent && !acceptImpact { return false }
        }
        return !busy && inspected == revision && (chosenSetting != nil || preview?.different == true)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(repairing ? "손상된 배치 복구" : "백업에서 복원").font(.title2.bold())
                Text(route).foregroundStyle(.secondary)
                Spacer()
                Button("파일에서 열기…", systemImage: "folder") { open() }.disabled(busy)
            }.padding(18)
            Divider()
            HStack(spacing: 0) {
                history.frame(width: 230)
                Divider()
                Form { content }.formStyle(.grouped)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(busy)
            }
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let warning {
                    Text(warning).foregroundStyle(.orange).font(.callout)
                    if conflict {
                        Button("페이지 추가로 바꾸기") { choice.scope = .selected }.disabled(busy)
                    } else if file != nil, let url {
                        Button("다시 비교") { Task { await load(url, retry: true) } }.disabled(busy)
                    }
                }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                Button(repairing || chosenSetting != nil ? "복구…" : "복원…") { confirming = true }
                    .buttonStyle(.borderedProminent).disabled(!enabled)
            }.padding(16)
        }
        .frame(width: 745, height: 554)
        .interactiveDismissDisabled(applying)
        .onChange(of: choice) { old, new in
            if old.claimPersonal != new.claimPersonal || old.selection != new.selection {
                choice.home = RestoreHomeChoice()
            }
            if old.home != new.home || old.selection != new.selection {
                choice.display = false
                choice.dynamic = false
                choice.execution = false
            }
            invalidate()
        }
        .onChange(of: full) { source = nil; invalidate() }
        .onChange(of: source) { invalidate() }
        .task(id: revision) { await compare() }
        .task {
            await coordinator.refresh()
            if url == nil, let first = coordinator.status?.entries.first { await load(first.url) }
            if let peer = coordinator.peer {
                await peer.refresh()
                peerEntries = peer.status?.entries ?? []
            }
            while !Task.isCancelled {
                if coordinator.session() != .unlocked { password = ""; dismiss(); return }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        .alert(repairing || chosenSetting != nil ? "선택한 내용으로 복구할까요?" : "비교한 내용으로 복원할까요?",
               isPresented: $confirming) {
            Button("취소", role: .cancel) {}
            Button("확인 후 적용", role: .destructive) { apply() }
        } message: {
            if let chosenSetting { Text(route + "\n" + chosenSetting.summary + "\n손상된 설정 원본을 별도로 보관합니다.") }
            else if let preview {
                let lines = [route, preview.summary, preview.outcomeSummary].filter { !$0.isEmpty }
                Text(lines.joined(separator: "\n") + (repairing
                     ? "\n손상 원본을 보관하고 확인한 범위만 복구합니다."
                     : "\n먼저 현재 배치를 보호 사본으로 보관합니다." + preview.confirmationDetails))
            }
        }
    }

    private var history: some View {
        List {
            if let peer = coordinator.peer {
                Picker("백업 목록", selection: $otherHistory) {
                    Text(coordinator.grid.backupName).tag(false)
                    Text(peer.grid.backupName).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented)
                .onChange(of: otherHistory) {
                    url = nil
                    file = nil
                    password = ""
                    requestPassword = false
                    warning = nil
                    chosenSetting = nil
                    invalidate()
                }
            }
            ForEach(otherHistory ? peerEntries : (coordinator.status?.entries ?? [])) { entry in
                Button {
                    Task { await load(entry.url) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.date.formatted(date: .abbreviated, time: .standard)).fontWeight(.medium)
                        Text(entry.kind == .manual ? "수동" : entry.kind == .automatic ? "자동" : "복원 직전")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(url == entry.url ? Color.accentColor.opacity(0.22) : Color.clear)
            }
        }.listStyle(.sidebar).disabled(busy)
    }

    @ViewBuilder private var content: some View {
        if requestPassword, let url {
            Section("암호로 보호된 백업") {
                SecureField("백업 당시 암호", text: $password)
                Button("열기") { Task { await load(url, retry: true) } }.disabled(password.isEmpty)
            }
        } else if let file {
            Section {
                if file.payload.board.grid != coordinator.grid {
                    Text(coordinator.grid == .d200
                         ? "각 페이지와 폴더의 15번은 보관함으로 옮겨집니다. 14번은 넓은 키 하나로 표시됩니다."
                         : "각 페이지와 폴더의 보관함 키가 15번으로 돌아갑니다. 잠금 권한을 확인하세요.")
                }
                LabeledContent("백업 시각", value: file.date.formatted(date: .abbreviated, time: .standard))
                if file.passwordAuthenticated && !repairing {
                    Label("암호로 연 내 백업 · 키 동작과 표시 포함", systemImage: "lock.open")
                    Text("직접 만든 파일만 복원하세요. 암호를 아는 사람도 이 파일을 만들 수 있습니다.").font(.caption)
                } else if !file.trusted && !repairing {
                    Toggle("내 백업으로 복원 · 키 동작과 표시 포함", isOn: $choice.claimPersonal)
                    Text("암호가 없고 내 백업 기록과 일치하지 않습니다. 직접 만든 파일일 때만 켜세요. 끄면 앱·웹·단축키, HA·Discord·OBS, 배터리와 동적 표시 등이 제외됩니다.")
                        .font(.caption).foregroundStyle(.orange)
                } else if !file.trusted {
                    Text("복구용 원본 기록을 확인할 수 없어 잠금 권한과 키 동작을 제한합니다.").foregroundStyle(.orange)
                }
                Text("로그인 정보, macOS 권한과 키체인은 복원하지 않습니다.").font(.caption)
            }
            if repairing { repairChoices(file.payload.board) }
            else if !preferencePlans.isEmpty {
                Section("손상된 설정부터 복구") {
                    ForEach(preferencePlans) { item in
                        Button { chosenSetting = item } label: {
                            Label(item.summary, systemImage: chosenSetting == item ? "checkmark.circle.fill" : "circle")
                        }
                    }
                }
            } else { normalChoices(file) }
            if let preview {
                Section("적용 전 비교") {
                    Text(preview.summary).textSelection(.enabled)
                    if let repair = preview.repair {
                        if repair.requiresExpandedConsent {
                            if repair.isFull && !full {
                                Text("일부만 복구할 수 없습니다. 배치 전체를 교체하려면 위에서 선택하세요.").foregroundStyle(.orange)
                            } else {
                                Toggle("공유 항목과 정상 키에도 미치는 영향을 확인했습니다", isOn: $acceptImpact)
                            }
                        }
                        if let source = repair.source { sourceInfo(source, file.payload.board) }
                    }
                    ForEach(Array(preview.planWarnings.enumerated()), id: \.offset) { Text($0.element).foregroundStyle(.orange) }
                    RestoreOutcomeRows(preview: preview)
                }
                if let plan = preview.plan, file.trusted, choice.home.sources.isEmpty {
                    grants("잠금 중 키 표시", plan.displayChanges, $choice.display)
                    grants("잠금 중 동적 정보", plan.dynamicChanges, $choice.dynamic)
                    grants("잠금 중 동작 실행", plan.executionChanges, $choice.execution)
                }
            }
        } else {
            Section { Text("왼쪽에서 백업을 선택하거나 저장한 백업 파일을 열어 주세요.") }
        }
    }

    @ViewBuilder private func normalChoices(_ file: BackupRead) -> some View {
        let board = file.payload.board
        Section("배치") {
            Picker("적용 방식", selection: $choice.scope) {
                ForEach(RestoreOptions.Scope.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            if choice.scope == .selected {
                ForEach(board.pages, id: \.self) { id in
                    Toggle(board.pageLabel(id), isOn: membership(id, in: $choice.pages))
                }
            }
        }
        if choice.scope != .none && choice.selection?.isEmpty != true &&
            (file.trusted || file.passwordAuthenticated || choice.claimPersonal) {
            if let home = coordinator.home {
                RestoreHomePicker(home: home, sources: homeSources, choice: $choice.home)
            }
            Section("키 동작과 표시") {
                Text("Discord·OBS는 이 Mac의 연결을 사용합니다. 배터리 기기나 앱 위치가 다르면 기존 설정을 확인해 대상을 다시 지정하세요.")
                if !file.trusted || !choice.home.sources.isEmpty {
                    Text("새 잠금 권한은 복원하지 않습니다.").font(.caption)
                }
            }
        }
        Section("일반 설정 · 선택한 항목만 적용") {
            let groups = BackupGeneral.Group.compatible(from: board.grid, to: coordinator.grid)
            Text("체크한 설정은 현재 값을 바꿉니다. 서비스 연결과 누름 표시는 두 모델에 공통이며 시작 설정은 다음 실행 때 적용됩니다.").font(.caption)
            if !groups.contains(.usb) {
                Text("밝기와 USB 설정은 MK.2 백업을 MK.2에 복원할 때만 적용됩니다.").font(.caption)
            }
            ForEach(groups, id: \.self) { group in
                Toggle(isOn: membership(group, in: $choice.groups)) {
                    VStack(alignment: .leading) {
                        Text(group.rawValue)
                        let current = BackupGeneral(coordinator.defaults, grid: coordinator.grid).label(group)
                        let saved = file.payload.settings.label(group)
                        Text(verbatim: "현재 \(current) → 백업 \(saved)")
                            .font(.caption).foregroundStyle(.secondary)
                        if current != saved {
                            Text(choice.groups.contains(group) ? "백업 값을 적용합니다." : "현재 값을 유지합니다.")
                                .font(.caption)
                        }
                    }
                }
            }
            Text("로그인 시 실행 등록은 이 Mac의 시작 설정에서 따로 확인하세요.").font(.caption)
        }
    }

    @ViewBuilder private func grants(_ title: String, _ items: [String], _ binding: Binding<Bool>) -> some View {
        if !items.isEmpty || binding.wrappedValue {
            Section {
                Toggle(title + " 확대 허용", isOn: binding)
                if !items.isEmpty { Text(items.joined(separator: "\n")).font(.caption) }
            }
        }
    }

    @ViewBuilder private func repairChoices(_ board: Board) -> some View {
        Section("복구 범위") {
            Toggle("배치 전체 교체", isOn: $full)
            if !full && (preview?.repair?.requiresSource == true || source != nil) {
                Text("동일한 버튼인지 확인되지 않았습니다. 손상된 위치에 넣을 키를 직접 고르세요.").foregroundStyle(.orange)
                Picker("백업 키", selection: $source) {
                    Text("직접 선택").tag(BoardRepair.Source?.none)
                    ForEach(board.pages + board.folderIDs, id: \.self) { panel in
                        ForEach(Array(board.slots(panel).enumerated()), id: \.offset) { index, key in
                            if let key, key.kind != .back {
                                Text("\(board.pageLabel(panel)) · \(index + 1)번 \(key.tile.title)")
                                    .tag(Optional(BoardRepair.Source(panel: panel, index: index)))
                            }
                        }
                    }
                }
            }
        }
    }

    private func sourceInfo(_ source: BoardRepair.Source, _ board: Board) -> some View {
        let entry = board.slots(source.panel)[source.index]
        func label(_ action: KeyAction?) -> String {
            switch action {
            case .folder(let id): board.pageLabel(id)
            case .multi(let id): board.multi(id)?.name ?? "다중 동작"
            case .local(let action): MultiCommand.title(action, wait: false)
            case .ha(let target): target.entityID
            case .some(let value): model.summary(of: value)
            case .none: "없음"
            }
        }
        return Text("백업 위치 · \(board.pageLabel(source.panel)) \(source.index + 1)번\n기본 입력 · \(label(entry?.action))\n길게 누르기 · \(label(entry?.longAction))")
    }

    private func membership<T: Hashable>(_ id: T, in set: Binding<Set<T>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(id) }, set: { include in
            if include { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
        })
    }

    private func open() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "coladeckbackup") ?? .data]
        if panel.runModal() == .OK, let url = panel.url { Task { await load(url) } }
    }

    private func invalidate() { preview = nil; acceptImpact = false; conflict = false; revision = UUID() }

    private func load(_ url: URL, retry: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if !retry { password = "" }
        self.url = url
        warning = nil
        file = nil
        preferencePlans = []
        chosenSetting = nil
        requestPassword = false
        full = false
        choice = RestoreOptions()
        source = nil
        invalidate()
        do {
            let loaded = try await coordinator.read(url, password: password)
            guard coordinator.session() == .unlocked else { return }
            if !repairing {
                choice = .defaults(for: loaded.payload.board, target: coordinator.grid)
                homeSources = loaded.payload.board.restoreHomeSources
            }
            file = loaded
            invalidate()
        } catch BackupArchiveError.password { requestPassword = true; warning = "백업 암호를 확인하세요." }
        catch BackupArchiveError.keychain { requestPassword = true; warning = "키체인 대신 암호를 직접 입력하세요." }
        catch BackupProblem.password { requestPassword = true }
        catch { warning = "백업을 읽을 수 없습니다. 파일과 다운로드 상태를 확인하세요." }
    }

    private func compare() async {
        guard let file, let url else { return }
        let id = revision
        let before = BackupPayload(board: model.layout, settings: BackupGeneral(coordinator.defaults, grid: coordinator.grid))
        let store = model.store, repair = repairing, options = choice, selected = source, replace = full
        do {
            warning = nil
            preferencePlans = repair ? [] : try BackupPreferenceRepair.plans(
                defaults: coordinator.defaults, from: file.payload.settings,
                sourceGrid: file.payload.board.grid, target: coordinator.grid)
            if !repair && preferencePlans.isEmpty &&
                !BackupPreferenceRepair.damagedGroups(in: coordinator.defaults, grid: coordinator.grid).isEmpty {
                warning = "손상된 기기 설정을 복구하려면 같은 기기 모델의 백업을 선택하세요."
                return
            }
            if !preferencePlans.isEmpty { inspected = id; return }
            let result = try await Task.detached(priority: .userInitiated) {
                var item = try repair
                    ? RestorePreview.damaged(url: url, file: file, before: before, store: store, source: selected, full: replace)
                    : RestorePreview.normal(url: url, file: file, before: before, choice: options)
                item.targets = item.checkTargets()
                return item
            }.value
            guard revision == id, !Task.isCancelled else { return }
            preview = result
            inspected = id
        } catch {
            guard revision == id else { return }
            conflict = error is RestoreConflict && !repair && options.scope == .full
            warning = RestoreOutcome.comparisonFailure(error)
        }
    }

    private func apply() {
        guard enabled else { return }
        busy = true
        applying = true
        Task {
            defer { busy = false; applying = false }
            do {
                if let chosenSetting, let file, let url {
                    try await coordinator.fixSetting(chosenSetting, file: file, url: url, password: password, model: model)
                } else if let preview {
                    try await coordinator.apply(preview, to: model, password: password)
                } else { return }
                dismiss()
            } catch {
                inspected = UUID()
                warning = (error as? BackupProblem)?.errorDescription ?? "복원에 실패했습니다. 원본과 백업을 다시 확인하세요."
            }
        }
    }
}
