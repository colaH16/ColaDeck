import Accessibility
import SwiftUI

// MARK: - Session

/// The unsaved input of the sheet. Nothing is saved or sent to the device until it is applied.
@MainActor
final class BrightnessSession: ObservableObject {
    enum CloseChoice {
        case apply, discard, keepEditing
    }

    @Published var draft: BrightnessSettings {
        didSet { if draft != oldValue { notice = nil } }
    }
    @Published private(set) var saved: BrightnessSettings
    @Published private(set) var notice: EditorStatus?
    @Published private(set) var isFinished = false
    @Published var isAskingToClose = false

    private let defaults: UserDefaults
    private let send: @MainActor (BrightnessSettings) -> Bool

    /// `send` passes saved settings on and returns whether a connected device will get them.
    init(defaults: UserDefaults, send: @escaping @MainActor (BrightnessSettings) -> Bool) {
        self.defaults = defaults
        self.send = send
        let current = BrightnessSettings.load(from: defaults)
        draft = current
        saved = current
    }

    var isDirty: Bool { draft != saved }
    var canApply: Bool { isDirty && draft.isValid }

    func apply(closing: Bool = false) {
        isAskingToClose = false
        guard canApply else { return }
        let settings = draft
        guard settings.save(to: defaults) else {
            notice = EditorStatus(kind: .failure, text: "설정을 저장하지 못해 적용하지 않았습니다.")
            return
        }
        saved = settings
        let sent = send(settings)
        // The device cannot confirm its brightness, so never claim that it changed.
        let text = if !settings.enabled {
            "저장했습니다. 밝기 관리는 꺼져 있습니다."
        } else if sent {
            "저장하고 연결된 기기에 밝기 변경을 요청했습니다."
        } else {
            "저장했습니다. 다음에 연결할 때 적용합니다."
        }
        notice = EditorStatus(kind: .success, text: text)
        if closing { isFinished = true }
    }

    func requestClose() {
        if isDirty {
            isAskingToClose = true
        } else {
            isFinished = true
        }
    }

    func close(_ choice: CloseChoice) {
        isAskingToClose = false
        switch choice {
        case .apply:
            apply(closing: true)
        case .discard:
            draft = saved
            isFinished = true
        case .keepEditing:
            break
        }
    }
}

// MARK: - Sheet

@MainActor
struct StreamDeckSettings: View {
    private let status: String
    private let brightnessFailed: Bool
    @StateObject private var session: BrightnessSession
    @Environment(\.dismiss) private var dismiss

    init(status: String, brightnessFailed: Bool = false, defaults: UserDefaults = .standard,
         send: @escaping @MainActor (BrightnessSettings) -> Bool) {
        self.status = status
        self.brightnessFailed = brightnessFailed
        _session = StateObject(wrappedValue: BrightnessSession(defaults: defaults, send: send))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Stream Deck 설정")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                .accessibilityAddTraits(.isHeader)
            Form {
                Section("기기") {
                    LabeledContent("Stream Deck MK.2", value: status)
                    if brightnessFailed { BrightnessWarning() }
                }
                brightnessSection
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .frame(width: 500, height: 560)
        .interactiveDismissDisabled(session.isDirty)
        .confirmationDialog("적용하지 않은 변경이 있습니다", isPresented: $session.isAskingToClose) {
            Button("적용") { session.close(.apply) }
            Button("버리기", role: .destructive) { session.close(.discard) }
            Button("계속 편집", role: .cancel) { session.close(.keepEditing) }
        } message: {
            Text("바꾼 밝기 설정을 적용할까요?")
        }
        .onChange(of: session.isFinished) { if session.isFinished { dismiss() } }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
    }

    private var brightnessSection: some View {
        Section("화면 밝기") {
            Toggle("ColaDeck에서 밝기 관리", isOn: $session.draft.enabled)
            Group {
                PercentControl(title: "일반 밝기", value: $session.draft.normal)
                PercentControl(title: "잠금 밝기", value: $session.draft.locked)
            }
            .disabled(!session.draft.enabled)
            note("Mac을 잠그면 잠금 밝기로, 잠금을 풀면 일반 밝기로 자동으로 바뀝니다. ‘적용’을 누르기 전에는 기기 밝기가 바뀌지 않습니다.")
            note("잠금이 풀린 상태에서 관리를 끄거나 USB를 반납하면 일반 밝기로 되돌립니다. 잠금 중이면 밝기를 올리지 않습니다. ColaDeck을 쓰기 전의 원래 밝기로 돌아간다고 보장할 수는 없습니다.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = session.notice {
                let failed = notice.kind == .failure
                Label(notice.text, systemImage: failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(failed ? Color.red : Color.green)
                    .lineLimit(3)
            } else if session.isDirty {
                Label("적용하지 않은 변경이 있습니다.", systemImage: "pencil.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("닫기") { session.requestClose() }
                .keyboardShortcut(.cancelAction)
            Button("적용") { session.apply() }
                .buttonStyle(.borderedProminent)
                .disabled(!session.canApply)
        }
        .padding(14)
    }
}

/// Separate from the USB status, which it must not replace.
struct BrightnessWarning: View {
    var body: some View {
        Label("기기 밝기를 바꾸지 못했습니다. 실제 밝기가 설정과 다를 수 있습니다.",
              systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .help("다음 밝기 변경이 전송되거나 MK.2를 다시 연결하면 이 경고가 사라집니다.")
    }
}

/// A slider for coarse changes and a stepper for single percents.
private struct PercentControl: View {
    let title: String
    @Binding var value: Int

    var body: some View {
        let range = BrightnessSettings.range
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).accessibilityHidden(true)
                Spacer()
                Text(verbatim: "\(value)%")
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Stepper(title, value: $value, in: range)
                    .labelsHidden()
                    .accessibilityLabel("\(title) 미세 조정")
                    .accessibilityValue("\(value)%")
                    .help("1%씩 조정")
            }
            // Without `step`, which would draw a tick mark for every percent.
            Slider(value: position, in: Double(range.lowerBound)...Double(range.upperBound)) { Text(title) }
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityValue("\(value)%")
        }
    }

    private var position: Binding<Double> {
        Binding(
            get: { Double(value) },
            set: { new in
                let rounded = Int(new.rounded())
                if rounded != value { value = rounded }
            }
        )
    }
}
