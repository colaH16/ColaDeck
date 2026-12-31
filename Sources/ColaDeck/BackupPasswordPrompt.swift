import SwiftUI

/// One encrypted file that waits for its password. It never changes while the prompt is open.
struct BackupPasswordRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let url: URL
    /// Where a later, separately confirmed restore would go.
    let destination: String
    /// The file is an entry of the backup list, not one opened from a folder.
    let listed: Bool
    /// A lock after this point ends the request.
    let epoch: UUID

    /// Composed, because some volumes return Hangul names as separate letters.
    var name: String { url.lastPathComponent.precomposedStringWithCanonicalMapping }
    var folder: String {
        let path = url.deletingLastPathComponent().path(percentEncoded: false).precomposedStringWithCanonicalMapping
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
    var location: String { Self.location(folder) }

    /// Labels only. Never reads the disk, which could stall on a cloud or network folder.
    static func location(_ folder: String, home: String = NSHomeDirectory()) -> String {
        let places = [(home + "/Library/Mobile Documents/com~apple~CloudDocs", "iCloud Drive"),
                      (home + "/Library/CloudStorage", "클라우드 저장소"),
                      (home, "홈"), ("/Volumes", "볼륨")]
        for (root, label) in places where folder == root || folder.hasPrefix(root + "/") {
            return ([label] + folder.dropFirst(root.count).split(separator: "/").map(String.init)).joined(separator: " › ")
        }
        return (["이 Mac"] + folder.split(separator: "/").map(String.init)).joined(separator: " › ")
    }
}

/// Checks passwords for one file at a time. It can only hand over a decoded file, never apply one.
@MainActor
final class BackupPasswordFlow: ObservableObject {
    @Published private(set) var request: BackupPasswordRequest?
    @Published private(set) var checking = false
    @Published private(set) var problem: String?
    @Published var secret = ""
    /// Results of any other attempt are discarded.
    private var attempt: UUID?
    private var task: Task<Void, Never>?

    var canSubmit: Bool { request != nil && !checking && !secret.isEmpty }

    /// False if a password would not help, or another file is already waiting.
    func ask(_ request: BackupPasswordRequest, after error: any Error) -> Bool {
        guard self.request == nil else { return false }
        let reason: String?
        switch error {
        case BackupProblem.password: reason = nil
        case BackupArchiveError.password: reason = "사용 중인 암호로 열지 못했습니다. 이 파일을 저장할 때의 암호를 입력하세요."
        case BackupArchiveError.keychain: reason = "키체인의 암호를 사용할 수 없습니다. 암호를 직접 입력하세요."
        default: return false
        }
        cancel()
        problem = reason
        self.request = request
        return true
    }

    @discardableResult
    func submit(read: @escaping @MainActor (BackupPasswordRequest, String) async throws -> BackupRead,
                accept: @escaping @MainActor (BackupPasswordRequest, BackupRead, String) -> Void) -> Task<Void, Never>? {
        guard canSubmit, let request else { return nil }
        let id = UUID(), supplied = secret
        attempt = id
        checking = true
        problem = nil
        let started = Task {
            do {
                let file = try await read(request, supplied)
                guard attempt == id else { return }
                cancel()
                accept(request, file, supplied)
            } catch {
                guard attempt == id else { return }
                fail(error)
            }
        }
        task = started
        return started
    }

    /// Forgets the secret and the file. A check that is still running can no longer deliver anything.
    func cancel() {
        attempt = nil
        task?.cancel()
        task = nil
        secret = ""
        checking = false
        problem = nil
        request = nil
    }

    private func fail(_ error: any Error) {
        attempt = nil
        task = nil
        checking = false
        switch error {
        case BackupProblem.locked:
            cancel()
        case BackupArchiveError.password, BackupProblem.password:
            secret = ""
            problem = "암호가 다르거나 파일이 손상되었습니다. 다시 입력하세요."
        default:
            // The password was not judged, so it stays for another attempt.
            problem = "파일을 읽을 수 없습니다. 파일과 다운로드 상태를 확인한 뒤 다시 시도하세요."
        }
    }
}

extension BackupCoordinator {
    /// Like `read`, but a lock at any time since `epoch` discards the result, even if already unlocked again.
    func read(_ url: URL, password: String, epoch: UUID) async throws -> BackupRead {
        guard epoch == lockEpoch, session() == .unlocked else { throw BackupProblem.locked }
        let file = try await read(url, password: password)
        guard epoch == lockEpoch, session() == .unlocked else { throw BackupProblem.locked }
        return file
    }
}

struct BackupPasswordPrompt: View {
    @ObservedObject var flow: BackupPasswordFlow
    let request: BackupPasswordRequest
    let check: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lock.doc.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("암호로 보호된 백업 파일")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(request.listed ? "백업 목록에서 선택한 파일입니다." : "직접 선택한 파일입니다. 이 Mac의 백업 목록에 있는 사본이 아닙니다.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                detail("선택한 파일", request.name, emphasized: true)
                detail("파일 위치", request.location)
                    .lineLimit(6)
                    .truncationMode(.middle)
                    .help(request.folder)
                Divider()
                detail("복원 대상", request.destination)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 7) {
                Text("백업 암호").font(.headline).accessibilityHidden(true)
                SecureField("백업 암호", text: $flow.secret, prompt: Text("파일을 저장할 때의 암호"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($focused)
                    .disabled(flow.checking)
                    .onSubmit(check)
                    .accessibilityLabel("백업 암호")
                    .accessibilityHint("Return 키를 누르면 암호를 확인하고 미리 보기를 엽니다.")
                if let problem = flow.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("암호를 확인하면 미리 보기만 열립니다. 복원은 내용을 비교한 뒤 따로 확인합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if flow.checking {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("암호 확인 중…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("취소") { flow.cancel() }.keyboardShortcut(.cancelAction)
                Button("확인 후 미리 보기", action: check)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.canSubmit)
            }
        }
        .padding(24)
        .frame(width: 500)
        // Also returns the focus after a failed check, once the field is enabled again.
        .task(id: flow.checking) { if !flow.checking { focused = true } }
        .onChange(of: flow.problem, initial: true) {
            if let problem = flow.problem { AccessibilityNotification.Announcement(problem).post() }
        }
    }

    private func detail(_ title: String, _ value: String, emphasized: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(emphasized ? .headline : .body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
