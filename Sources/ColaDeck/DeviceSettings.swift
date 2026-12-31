import DeckCore
import SwiftUI

// MARK: - Which device to show

/// Decides which device the settings open with. Never connects a device or assigns a profile.
enum DeviceSettingsChoice {
    static let key = "settings.device"

    static func remembered(in defaults: UserDefaults = .standard) -> DeckGrid? {
        defaults.string(forKey: key).flatMap(DeckGrid.init)
    }

    /// Only for a choice the user made in the list.
    static func remember(_ kind: DeckGrid, in defaults: UserDefaults = .standard) {
        defaults.set(kind.rawValue, forKey: key)
    }

    /// `assigned` are the devices of the edited profile, connected or not. Read once, when the settings open.
    static func initial(assigned: [DeckGrid], connected: [DeckGrid], last: DeckGrid?) -> DeckGrid {
        let candidates = assigned.isEmpty ? DeckGrid.allCases : assigned
        if candidates.count == 1 { return candidates[0] }
        let inUse = candidates.filter(connected.contains)
        if inUse.count == 1 { return inUse[0] }
        return last.flatMap { candidates.contains($0) ? $0 : nil } ?? candidates[0]
    }

    @MainActor
    static func initial(for profile: ProfileID, device: DeckController) -> DeckGrid {
        var connected: [DeckGrid] = []
        if device.isConnected || device.recovering { connected.append(.mk2) }
        if device.d200Controller.connected { connected.append(.d200) }
        return initial(assigned: device.workspace.assignedKinds(to: profile), connected: connected, last: remembered())
    }
}

/// The devices whose controls the editor header shows for a profile.
struct EditorDeviceControls: Equatable {
    let showsMK2: Bool
    let showsD200: Bool

    init(assigned: [DeckGrid]) {
        showsMK2 = assigned.contains(.mk2)
        showsD200 = assigned.contains(.d200)
    }

    var isEmpty: Bool { !showsMK2 && !showsD200 }

    /// Next to an MK.2, a D200 takes no space until its helper is registered or it is in use.
    func showsD200Row(isInUse: Bool) -> Bool { showsD200 && (!showsMK2 || isInUse) }
}

// MARK: - Status

enum DeviceLinkState: Equatable {
    case disconnected, working, connected

    var title: String {
        switch self {
        case .disconnected: "연결 안 됨"
        case .working: "연결 처리 중"
        case .connected: "연결됨"
        }
    }

    /// The controller counts an MK.2 as connected from the first attempt on. Only its text tells them apart.
    static func mk2(isConnected: Bool, isChanging: Bool, status: String) -> Self {
        if isChanging || (isConnected && status.hasSuffix("연결 중…")) { return .working }
        return isConnected ? .connected : .disconnected
    }

    static func d200(isConnected: Bool, isBusy: Bool) -> Self {
        isBusy ? .working : isConnected ? .connected : .disconnected
    }
}

/// One line of the device list. The profile and the connection are independent of each other.
struct DeviceSettingsRow: Equatable {
    let kind: DeckGrid
    /// Nil if no profile is assigned.
    let profile: String?
    let link: DeviceLinkState

    static func name(_ kind: DeckGrid) -> String {
        switch kind {
        case .mk2: "Stream Deck MK.2"
        case .d200: "D200"
        }
    }

    var text: String {
        "\(Self.name(kind)) · \(profile.map { "프로필: \($0)" } ?? "프로필 지정 안 함") · \(link.title)"
    }

    static func unassignedNote(_ kind: DeckGrid) -> String {
        "\(name(kind))에 지정한 프로필이 없어 연결할 수 없습니다. ‘프로필 관리’에서 먼저 지정하세요."
    }
}

// MARK: - Views

/// Opens the separate window for names and assignments.
struct ProfileManagerButton: View {
    var title = "프로필 관리…"
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) { ProfileManagementWindow.open(with: openWindow) }
            .help("프로필 이름과 각 기기에서 쓸 프로필을 정합니다. 창을 열어도 연결하지 않습니다.")
    }
}

/// All supported devices, whether or not they are attached. Choosing one only changes what is shown below.
@MainActor
struct DeviceSettingsList: View {
    @ObservedObject private var workspace: EditorWorkspace
    @ObservedObject private var device: DeckController
    @ObservedObject private var d200: D200Controller
    /// Observed for their names.
    @ObservedObject private var first: EditorModel
    @ObservedObject private var second: EditorModel
    @Binding private var selection: DeckGrid

    init(device: DeckController, selection: Binding<DeckGrid>) {
        let workspace = device.workspace
        _workspace = ObservedObject(wrappedValue: workspace)
        _device = ObservedObject(wrappedValue: device)
        _d200 = ObservedObject(wrappedValue: device.d200Controller)
        _first = ObservedObject(wrappedValue: workspace.mk2)
        _second = ObservedObject(wrappedValue: workspace.d200)
        _selection = selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Picker("기기", selection: $selection) {
                    ForEach(DeckGrid.allCases, id: \.self) { Text(verbatim: row($0).text).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .accessibilityLabel("설정할 기기")
                .accessibilityIdentifier("settings.deck")
                Spacer(minLength: 12)
                ProfileManagerButton()
                    .fixedSize()
                    .accessibilityIdentifier("settings.profiles")
            }
            if row(selection).profile == nil {
                Label(DeviceSettingsRow.unassignedNote(selection), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ kind: DeckGrid) -> DeviceSettingsRow {
        let link: DeviceLinkState = switch kind {
        case .mk2: .mk2(isConnected: device.isConnected, isChanging: device.stopping || device.recovering,
                        status: device.status)
        case .d200: .d200(isConnected: d200.connected, isBusy: d200.busy)
        }
        let profile = workspace.assignment(on: DeckID(kind: kind)).map { workspace.model($0).profileName }
        return DeviceSettingsRow(kind: kind, profile: profile, link: link)
    }
}
